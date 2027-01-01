#!/usr/bin/env python3
"""Synthetic-only LAN WebRTC signaling peer for the photo vault pilot."""

from __future__ import annotations

import argparse
import asyncio
import base64
import ipaddress
import json
import os
import re
import secrets
import stat
import sys
import time
from collections import OrderedDict
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit
from uuid import UUID

from aiohttp import web
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from lan_upload import (
    read_receiver_token,
    serve_upload_channel,
    valid_receiver_token,
    validate_receiver_socket,
)


PROBE = b"synthetic-lan-probe-v1"
OFFER_INFO = b"photo-vault-lan-v1 offer"
ANSWER_INFO = b"photo-vault-lan-v1 answer"
ZERO_SALT = bytes(32)
MAX_HTTP_BODY = 49_152
MAX_CIPHERTEXT_BYTES = 36_000
MAX_SDP_BYTES = 32_768
CHALLENGE_TTL_SECONDS = 60.0
MAX_CHALLENGES = 64
MAX_HTTP_IN_FLIGHT = 16
MAX_ACTIVE_PEERS = 2
PEER_LIFETIME_SECONDS = 30.0
UPLOAD_CHANNEL_OPEN_TIMEOUT_SECONDS = 20.0
BASE64URL_RE = re.compile(r"\A[A-Za-z0-9_-]+\Z")
KEY_FILE_RE = re.compile(r"\A[A-Za-z0-9_-]{43}\Z")
RELAY_HOST_RE = re.compile(r"\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local\Z")
MDNS_LABEL_RE = re.compile(r"\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.local\Z")
CANDIDATE_FOUNDATION_RE = re.compile(r"\A[A-Za-z0-9+/]{1,32}\Z")
ROOT = Path(__file__).resolve().parent
PRIVATE_IPV4_NETWORKS = (
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
)
PRIVATE_IPV6_NETWORKS = (ipaddress.ip_network("fc00::/7"), ipaddress.ip_network("::1/128"))


class RequestError(Exception):
    def __init__(self, status: int, code: str):
        super().__init__(code)
        self.status = status
        self.code = code


@dataclass(frozen=True)
class PeerConfig:
    bind_ip: str
    relay_host: str
    port: int
    app_origin: str
    key: bytes
    bridge_path: Path = ROOT / "bridge.html"
    telemetry: bool = False
    receiver_socket: Path | None = None
    receiver_token: str | None = None


def encode_b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


def decode_b64url(value: Any, *, expected_size: int | None = None, max_size: int | None = None) -> bytes:
    if not isinstance(value, str) or not value or BASE64URL_RE.fullmatch(value) is None:
        raise ValueError("invalid base64url")
    if len(value) % 4 == 1:
        raise ValueError("invalid base64url length")
    try:
        decoded = base64.urlsafe_b64decode(value + "=" * ((-len(value)) % 4))
    except Exception as exc:
        raise ValueError("invalid base64url") from exc
    if encode_b64url(decoded) != value:
        raise ValueError("non-canonical base64url")
    if expected_size is not None and len(decoded) != expected_size:
        raise ValueError("invalid decoded size")
    if max_size is not None and len(decoded) > max_size:
        raise ValueError("decoded value too large")
    return decoded


def derive_key(secret: bytes, info: bytes) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=ZERO_SALT, info=info).derive(secret)


def encrypt_packet(secret: bytes, direction: str, plaintext: bytes) -> dict[str, str]:
    if direction == "offer":
        info = OFFER_INFO
    elif direction == "answer":
        info = ANSWER_INFO
    else:
        raise ValueError("invalid direction")
    iv = secrets.token_bytes(12)
    ciphertext = AESGCM(derive_key(secret, info)).encrypt(iv, plaintext, info)
    return {"iv": encode_b64url(iv), "ciphertext": encode_b64url(ciphertext)}


def decrypt_packet(secret: bytes, direction: str, packet: Any) -> bytes:
    if direction == "offer":
        info = OFFER_INFO
    elif direction == "answer":
        info = ANSWER_INFO
    else:
        raise ValueError("invalid direction")
    if not isinstance(packet, dict) or set(packet) != {"iv", "ciphertext"}:
        raise ValueError("invalid packet")
    iv = decode_b64url(packet["iv"], expected_size=12)
    ciphertext = decode_b64url(packet["ciphertext"], max_size=MAX_CIPHERTEXT_BYTES)
    if len(ciphertext) < 16:
        raise ValueError("ciphertext is missing an authentication tag")
    return AESGCM(derive_key(secret, info)).decrypt(iv, ciphertext, info)


def validate_private_ipv4(value: str) -> str:
    try:
        address = ipaddress.ip_address(value)
    except ValueError as exc:
        raise ValueError("bind address must be an explicit private IPv4 address") from exc
    if not isinstance(address, ipaddress.IPv4Address):
        raise ValueError("bind address must be an explicit private IPv4 address")
    if not (address.is_loopback or any(address in network for network in PRIVATE_IPV4_NETWORKS)):
        raise ValueError("bind address must be an explicit private IPv4 address")
    return str(address)


def validate_relay_host(value: str) -> str:
    if not isinstance(value, str) or RELAY_HOST_RE.fullmatch(value) is None:
        raise ValueError("relay host must be a lowercase single-label Bonjour .local hostname")
    return value


def validate_app_origin(value: str) -> str:
    try:
        parsed = urlsplit(value)
        hostname = parsed.hostname
        port = parsed.port
    except ValueError as exc:
        raise ValueError("app origin must be a canonical HTTPS origin") from exc
    if (
        parsed.scheme != "https"
        or not hostname
        or parsed.username is not None
        or parsed.password is not None
        or parsed.path
        or parsed.query
        or parsed.fragment
        or parsed.netloc != parsed.netloc.lower()
        or "@" in parsed.netloc
        or "\\" in parsed.netloc
        or any(character in parsed.netloc for character in "\"'`<> ")
        or (port is not None and not 1 <= port <= 65535)
    ):
        raise ValueError("app origin must be a canonical HTTPS origin")
    try:
        normalized_host = hostname.encode("idna").decode("ascii")
    except UnicodeError as exc:
        raise ValueError("app origin host is invalid") from exc
    if normalized_host != hostname.lower():
        raise ValueError("app origin host must be ASCII or punycode")
    if ":" in hostname and not parsed.netloc.startswith("["):
        raise ValueError("IPv6 app origin must use brackets")
    return f"https://{parsed.netloc}"


def read_key(path: Path) -> bytes:
    flags = os.O_RDONLY | os.O_NONBLOCK
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    descriptor = os.open(path, flags)
    try:
        file_stat = os.fstat(descriptor)
        if not stat.S_ISREG(file_stat.st_mode):
            raise ValueError("key file must be a regular file")
        if file_stat.st_uid != os.getuid() or file_stat.st_mode & 0o077:
            raise ValueError("key file must be owned by this user with mode 0600")
        if file_stat.st_size not in (43, 44):
            raise ValueError("key file must contain an unpadded base64url 32-byte key")
        raw = os.read(descriptor, 45)
        if len(raw) == 44 and raw.endswith(b"\n"):
            raw = raw[:-1]
        try:
            text = raw.decode("ascii")
        except UnicodeDecodeError as exc:
            raise ValueError("key file is not ASCII") from exc
        if KEY_FILE_RE.fullmatch(text) is None:
            raise ValueError("key file must contain an unpadded base64url 32-byte key")
        return decode_b64url(text, expected_size=32)
    finally:
        os.close(descriptor)


def generate_key_file(path: Path) -> None:
    encoded = encode_b64url(secrets.token_bytes(32)).encode("ascii")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    descriptor = os.open(path, flags, 0o600)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb", closefd=False) as stream:
            stream.write(encoded)
            stream.flush()
            os.fsync(descriptor)
    finally:
        os.close(descriptor)


def strict_json(raw: bytes) -> Any:
    def unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        result: dict[str, Any] = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate JSON key")
            result[key] = value
        return result

    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_pairs)


def validate_challenge(value: Any) -> str:
    decode_b64url(value, expected_size=32)
    return value


def validate_session(value: Any) -> str:
    if not isinstance(value, str):
        raise ValueError("invalid session")
    try:
        parsed = UUID(value)
    except (ValueError, AttributeError) as exc:
        raise ValueError("invalid session") from exc
    if parsed.version != 4 or str(parsed) != value:
        raise ValueError("invalid session")
    return value


def validate_offer_plaintext(raw: bytes) -> dict[str, str | int]:
    if len(raw) > MAX_SDP_BYTES + 2048:
        raise ValueError("offer is too large")
    message = strict_json(raw)
    if not isinstance(message, dict) or set(message) != {"version", "type", "session", "challenge", "sdp"}:
        raise ValueError("invalid offer")
    if type(message["version"]) is not int or message["version"] != 1 or message["type"] != "offer":
        raise ValueError("invalid offer")
    if not isinstance(message["sdp"], str):
        raise ValueError("invalid SDP")
    try:
        sdp_bytes = message["sdp"].encode("ascii")
    except UnicodeEncodeError as exc:
        raise ValueError("SDP must be ASCII") from exc
    if not sdp_bytes or len(sdp_bytes) > MAX_SDP_BYTES or b"\x00" in sdp_bytes:
        raise ValueError("invalid SDP size")
    sanitized_sdp = sanitize_sdp(message["sdp"])
    return {
        "version": 1,
        "type": "offer",
        "session": validate_session(message["session"]),
        "challenge": validate_challenge(message["challenge"]),
        "sdp": sanitized_sdp,
    }


def sanitize_sdp(sdp: str) -> str:
    media_sections = [line for line in sdp.splitlines() if line.startswith("m=")]
    if len(media_sections) != 1:
        raise ValueError("offer must contain exactly one media section")
    fields = media_sections[0].split()
    if (
        len(fields) != 4
        or fields[0] != "m=application"
        or fields[2].upper() != "UDP/DTLS/SCTP"
        or fields[3] != "webrtc-datachannel"
    ):
        raise ValueError("offer must contain only an SCTP data-channel media section")
    return sanitize_sdp_candidates(sdp)


def is_allowed_candidate_address(value: str) -> bool:
    if MDNS_LABEL_RE.fullmatch(value) is not None:
        return True
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return False
    if isinstance(address, ipaddress.IPv4Address):
        return address.is_loopback or any(address in network for network in PRIVATE_IPV4_NETWORKS)
    if isinstance(address, ipaddress.IPv6Address):
        return any(address in network for network in PRIVATE_IPV6_NETWORKS)
    return False


def sanitize_candidate_line(line: str) -> str | None:
    ending = ""
    content = line
    if content.endswith("\r\n"):
        ending, content = "\r\n", content[:-2]
    elif content.endswith(("\r", "\n")):
        ending, content = content[-1], content[:-1]
    prefix = "a=candidate:"
    if not content.startswith(prefix):
        return None
    fields = content[len(prefix) :].split()
    if len(fields) < 8 or CANDIDATE_FOUNDATION_RE.fullmatch(fields[0]) is None:
        return None
    if fields[1] != "1" or fields[2].lower() not in {"udp", "tcp"}:
        return None
    if fields[6].lower() != "typ" or fields[7].lower() != "host":
        return None
    try:
        priority = int(fields[3])
        port = int(fields[5])
    except ValueError:
        return None
    if not 0 <= priority <= 2**31 - 1 or not 1 <= port <= 65535:
        return None
    address = fields[4]
    if not is_allowed_candidate_address(address):
        return None

    transport = fields[2].lower()
    safe_extensions: list[str] = []
    extensions = fields[8:]
    if len(extensions) % 2:
        return None
    seen_extensions: set[str] = set()
    for index in range(0, len(extensions), 2):
        name, value = extensions[index].lower(), extensions[index + 1]
        if name in seen_extensions:
            return None
        seen_extensions.add(name)
        if name in {"generation", "network-id", "network-cost"}:
            if not value.isdecimal():
                return None
            safe_extensions.extend((name, value))
        elif name == "tcptype":
            if transport != "tcp" or value.lower() not in {"active", "passive", "so"}:
                return None
            safe_extensions.extend((name, value.lower()))
        # Unknown extensions, including raddr/rport, are stripped.
    if transport == "tcp" and "tcptype" not in seen_extensions:
        return None
    candidate = " ".join(
        [
            f"a=candidate:{fields[0]}",
            fields[1],
            transport,
            str(priority),
            address,
            str(port),
            "typ",
            "host",
            *safe_extensions,
        ]
    )
    return candidate + ending


def sanitize_sdp_candidates(sdp: str) -> str:
    sanitized: list[str] = []
    for line in sdp.splitlines(keepends=True):
        if line.startswith("a=candidate:"):
            safe_line = sanitize_candidate_line(line)
            if safe_line is not None:
                sanitized.append(safe_line)
            continue
        if line.startswith("a=remote-candidates:"):
            continue
        if line.startswith("c="):
            ending = "\r\n" if line.endswith("\r\n") else line[-1:] if line.endswith(("\r", "\n")) else ""
            sanitized.append(f"c=IN IP4 0.0.0.0{ending}")
            continue
        sanitized.append(line)
    return "".join(sanitized)


class PeerState:
    def __init__(self, config: PeerConfig):
        self.config = config
        self.bind_ip = validate_private_ipv4(config.bind_ip)
        self.port = config.port
        self.relay_host = validate_relay_host(config.relay_host)
        self.expected_host = f"{self.relay_host}:{config.port}"
        self.relay_origin = f"http://{self.expected_host}"
        self.challenges: OrderedDict[str, float] = OrderedDict()
        self.peers: dict[str, RTCPeerConnection | None] = {}
        self.peer_timers: dict[str, asyncio.Task[None]] = {}
        self.upload_tasks: dict[str, asyncio.Task[None]] = {}
        self.peer_tasks: set[asyncio.Task[None]] = set()
        self.http_in_flight = 0

    def telemetry_event(self, event: str) -> None:
        if self.config.telemetry:
            print(f"telemetry event={event}", flush=True)

    def purge_challenges(self, now: float | None = None) -> None:
        current = time.monotonic() if now is None else now
        expired = [token for token, deadline in self.challenges.items() if deadline <= current]
        for token in expired:
            self.challenges.pop(token, None)

    def issue_challenge(self) -> str:
        self.purge_challenges()
        if len(self.challenges) >= MAX_CHALLENGES:
            self.challenges.popitem(last=False)
        token = encode_b64url(secrets.token_bytes(32))
        self.challenges[token] = time.monotonic() + CHALLENGE_TTL_SECONDS
        return token

    def is_challenge_current(self, token: str) -> bool:
        self.purge_challenges()
        return token in self.challenges

    def consume_challenge(self, token: str) -> bool:
        self.purge_challenges()
        return self.challenges.pop(token, None) is not None


PEER_STATE_KEY = web.AppKey("peer_state", PeerState)


def security_headers(response: web.StreamResponse) -> web.StreamResponse:
    response.headers["Cache-Control"] = "no-store"
    response.headers["Pragma"] = "no-cache"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    return response


def json_error(status: int, code: str) -> web.Response:
    return web.json_response({"error": code}, status=status)


@web.middleware
async def request_guard(request: web.Request, handler: Any) -> web.StreamResponse:
    state = request.app[PEER_STATE_KEY]
    hosts = request.headers.getall("Host", [])
    if len(hosts) != 1 or hosts[0] != state.expected_host:
        return security_headers(json_error(403, "invalid_host"))
    forbidden_proxy_headers = {
        "forwarded",
        "x-forwarded-for",
        "x-forwarded-host",
        "x-forwarded-proto",
        "x-forwarded-server",
        "x-real-ip",
        "cf-connecting-ip",
        "cf-ray",
        "cf-visitor",
        "cf-worker",
        "cf-access-authenticated-user-email",
        "cf-access-jwt-assertion",
    }
    if any(header.lower() in forbidden_proxy_headers for header in request.headers):
        return security_headers(json_error(403, "proxy_headers_not_allowed"))
    origins = request.headers.getall("Origin", [])
    if len(origins) > 1:
        return security_headers(json_error(403, "invalid_origin"))
    origin = origins[0] if origins else None
    if origin is not None and origin != state.relay_origin:
        return security_headers(json_error(403, "invalid_origin"))
    if request.method == "POST" and origin != state.relay_origin:
        return security_headers(json_error(403, "invalid_origin"))
    if state.http_in_flight >= MAX_HTTP_IN_FLIGHT:
        return security_headers(json_error(429, "busy"))
    state.http_in_flight += 1
    try:
        response = await handler(request)
    except web.HTTPRequestEntityTooLarge:
        response = json_error(413, "request_too_large")
    except web.HTTPException:
        response = json_error(400, "invalid_request")
    except RequestError as exc:
        response = json_error(exc.status, exc.code)
    except Exception:
        response = json_error(503, "signaling_unavailable")
    finally:
        state.http_in_flight -= 1
    return security_headers(response)


async def relay(request: web.Request) -> web.Response:
    state = request.app[PEER_STATE_KEY]
    try:
        template = state.config.bridge_path.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        raise RequestError(503, "bridge_unavailable") from None
    placeholder = "__APP_ORIGIN__"
    if template.count(placeholder) != 1:
        raise RequestError(503, "bridge_template_invalid")
    body = template.replace(placeholder, state.config.app_origin)
    response = web.Response(text=body, content_type="text/html", charset="utf-8")
    response.headers["Content-Security-Policy"] = (
        "default-src 'none'; script-src 'unsafe-inline'; connect-src 'self'; "
        "style-src 'none'; img-src 'none'; object-src 'none'; base-uri 'none'; "
        "form-action 'none'; frame-ancestors 'none'"
    )
    return response


async def challenge(request: web.Request) -> web.Response:
    state = request.app[PEER_STATE_KEY]
    return web.json_response({"challenge": state.issue_challenge()})


def peer_answer_payload(session: str, challenge_value: str, sdp: str) -> bytes:
    return json.dumps(
        {"version": 1, "type": "answer", "session": session, "challenge": challenge_value, "sdp": sdp},
        separators=(",", ":"),
        ensure_ascii=True,
    ).encode("ascii")


async def close_peer(
    state: PeerState,
    session: str,
    peer: RTCPeerConnection,
    *,
    cancel_timer: bool = True,
) -> None:
    if state.peers.get(session) is not peer:
        return
    state.peers.pop(session, None)
    timer = state.peer_timers.pop(session, None)
    upload_task = state.upload_tasks.pop(session, None)
    current_task = asyncio.current_task()
    if cancel_timer and timer is not None and timer is not current_task and not timer.done():
        timer.cancel()
    if upload_task is not None and upload_task is not current_task and not upload_task.done():
        upload_task.cancel()
    try:
        await peer.close()
    except Exception:
        pass


async def expire_peer(state: PeerState, session: str, peer: RTCPeerConnection) -> None:
    try:
        await asyncio.sleep(PEER_LIFETIME_SECONDS)
        await close_peer(state, session, peer, cancel_timer=False)
    except asyncio.CancelledError:
        raise
    finally:
        if state.peer_timers.get(session) is asyncio.current_task():
            state.peer_timers.pop(session, None)


async def expire_upload_before_open(
    state: PeerState,
    session: str,
    peer: RTCPeerConnection,
    channel_open: asyncio.Event,
) -> None:
    try:
        await asyncio.wait_for(channel_open.wait(), timeout=UPLOAD_CHANNEL_OPEN_TIMEOUT_SECONDS)
    except asyncio.TimeoutError:
        await close_peer(state, session, peer, cancel_timer=False)
    except asyncio.CancelledError:
        raise
    finally:
        if state.peer_timers.get(session) is asyncio.current_task():
            state.peer_timers.pop(session, None)


async def offer(request: web.Request) -> web.Response:
    state = request.app[PEER_STATE_KEY]
    if request.content_type != "application/json":
        raise RequestError(400, "invalid_request")
    try:
        raw_packet = await request.read()
        if len(raw_packet) > MAX_HTTP_BODY:
            raise RequestError(413, "request_too_large")
        packet = strict_json(raw_packet)
        plaintext = decrypt_packet(state.config.key, "offer", packet)
        message = validate_offer_plaintext(plaintext)
    except RequestError:
        raise
    except Exception:
        raise RequestError(400, "invalid_packet") from None

    token = str(message["challenge"])
    if not state.is_challenge_current(token):
        raise RequestError(409, "challenge_expired_or_used")
    # No await occurs from the current-challenge check through this consume.
    # That makes a challenge single-use before WebRTC setup can yield.
    if not state.consume_challenge(token):
        raise RequestError(409, "challenge_expired_or_used")

    session = str(message["session"])
    if len(state.peers) >= MAX_ACTIVE_PEERS:
        state.telemetry_event("offer_capacity_rejected")
        raise RequestError(429, "peer_capacity_reached")
    if session in state.peers:
        raise RequestError(409, "session_already_active")

    peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
    state.peers[session] = peer
    probe_channels = 0
    probe_echoed = False
    upload_mode = state.config.receiver_socket is not None
    upload_channel_open = asyncio.Event() if upload_mode else None
    if upload_mode:
        open_task = asyncio.create_task(
            expire_upload_before_open(state, session, peer, upload_channel_open)
        )
        state.peer_timers[session] = open_task
        state.peer_tasks.add(open_task)
        open_task.add_done_callback(state.peer_tasks.discard)

    @peer.on("datachannel")
    def on_datachannel(channel: Any) -> None:
        nonlocal probe_channels
        probe_channels += 1
        expected_label = "vault-upload-v1" if upload_mode else "probe"
        if probe_channels != 1:
            channel.close()
            return
        if channel.label != expected_label:
            channel.close()
            if upload_mode:
                task = asyncio.create_task(close_peer(state, session, peer))
                state.peer_tasks.add(task)
                task.add_done_callback(state.peer_tasks.discard)
            return

        if upload_mode:
            async def close_upload_session() -> None:
                await close_peer(state, session, peer)

            if (
                channel.ordered is not True
                or channel.maxRetransmits is not None
                or channel.maxPacketLifeTime is not None
                or channel.protocol != ""
                or channel.negotiated is not False
            ):
                channel.close()
                task = asyncio.create_task(close_upload_session())
                state.peer_tasks.add(task)
                task.add_done_callback(state.peer_tasks.discard)
                return

            @channel.on("close")
            async def on_upload_channel_close() -> None:
                await close_upload_session()

            @channel.on("open")
            def on_upload_channel_open() -> None:
                if upload_channel_open is not None:
                    upload_channel_open.set()
            if channel.readyState == "open" and upload_channel_open is not None:
                upload_channel_open.set()

            task = asyncio.create_task(
                serve_upload_channel(
                    channel,
                    state.config.receiver_socket,
                    state.config.receiver_token,
                    close_upload_session,
                )
            )
            state.upload_tasks[session] = task
            state.peer_tasks.add(task)

            def forget_upload_task(finished: asyncio.Task[None]) -> None:
                state.peer_tasks.discard(finished)
                if state.upload_tasks.get(session) is finished:
                    state.upload_tasks.pop(session, None)

            task.add_done_callback(forget_upload_task)
            return

        @channel.on("close")
        async def on_probe_channel_close() -> None:
            await close_peer(state, session, peer)

        @channel.on("message")
        def on_message(data: Any) -> None:
            nonlocal probe_echoed
            if isinstance(data, str):
                try:
                    payload = data.encode("ascii")
                except UnicodeEncodeError:
                    payload = b""
            elif isinstance(data, bytes):
                payload = data
            else:
                payload = b""
            if payload != PROBE or probe_echoed:
                channel.close()
                return
            probe_echoed = True
            channel.send(PROBE)
            state.telemetry_event("probe_echoed")

    @peer.on("connectionstatechange")
    async def on_connection_state_change() -> None:
        if peer.connectionState in {"failed", "closed"}:
            await close_peer(state, session, peer)

    try:
        async with asyncio.timeout(12.0):
            await peer.setRemoteDescription(RTCSessionDescription(sdp=str(message["sdp"]), type="offer"))
            await peer.setLocalDescription(await peer.createAnswer())
        if peer.localDescription is None:
            raise ValueError("missing local SDP")
        answer_sdp = sanitize_sdp(peer.localDescription.sdp)
        answer = peer_answer_payload(session, token, answer_sdp)
        if len(answer) > MAX_SDP_BYTES + 2048:
            raise ValueError("answer SDP is too large")
        encrypted = encrypt_packet(state.config.key, "answer", answer)
        response = web.json_response(encrypted)
        state.telemetry_event("offer_answered")
        if state.peers.get(session) is not peer or peer.connectionState in {"failed", "closed"}:
            raise ValueError("peer closed before answer publication")
        if not upload_mode:
            task = asyncio.create_task(expire_peer(state, session, peer))
            state.peer_tasks.add(task)
            state.peer_timers[session] = task
            task.add_done_callback(state.peer_tasks.discard)
        return response
    except asyncio.CancelledError:
        await close_peer(state, session, peer)
        raise
    except Exception:
        await close_peer(state, session, peer)
        raise RequestError(400, "invalid_offer") from None


async def cleanup_peers(app: web.Application) -> None:
    state = app[PEER_STATE_KEY]
    tasks = tuple(state.peer_tasks)
    for task in tasks:
        task.cancel()
    if tasks:
        await asyncio.gather(*tasks, return_exceptions=True)
    peers = [peer for peer in state.peers.values() if peer is not None]
    upload_tasks = tuple(state.upload_tasks.values())
    state.peers.clear()
    state.peer_timers.clear()
    state.upload_tasks.clear()
    for task in upload_tasks:
        if not task.done():
            task.cancel()
    if upload_tasks:
        await asyncio.gather(*upload_tasks, return_exceptions=True)
    if peers:
        await asyncio.gather(*(peer.close() for peer in peers), return_exceptions=True)


def create_app(config: PeerConfig) -> web.Application:
    bind_ip = validate_private_ipv4(config.bind_ip)
    app_origin = validate_app_origin(config.app_origin)
    if len(config.key) != 32:
        raise ValueError("key must be exactly 32 bytes")
    if not 0 <= config.port <= 65535:
        raise ValueError("port must be between 0 and 65535")
    if (config.receiver_socket is None) != (config.receiver_token is None):
        raise ValueError("receiver upload mode requires both --receiver-socket and --receiver-token-file")
    receiver_socket = (
        validate_receiver_socket(config.receiver_socket, require_socket=False)
        if config.receiver_socket is not None
        else None
    )
    if config.receiver_token is not None and not valid_receiver_token(config.receiver_token):
        raise ValueError("receiver token must be exactly 64 lowercase hex bytes")
    normalized = PeerConfig(
        bind_ip=bind_ip,
        relay_host=validate_relay_host(config.relay_host),
        port=config.port,
        app_origin=app_origin,
        key=config.key,
        bridge_path=config.bridge_path,
        telemetry=config.telemetry,
        receiver_socket=receiver_socket,
        receiver_token=config.receiver_token,
    )
    state = PeerState(normalized)
    app = web.Application(middlewares=[request_guard], client_max_size=MAX_HTTP_BODY)
    app[PEER_STATE_KEY] = state
    app.router.add_get("/relay", relay, allow_head=False)
    app.router.add_get("/challenge", challenge, allow_head=False)
    app.router.add_post("/offer", offer)
    app.on_cleanup.append(cleanup_peers)
    return app


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", help="explicit private IPv4 address or 127.0.0.1")
    parser.add_argument("--relay-host", help="canonical single-label Bonjour hostname ending in .local")
    parser.add_argument("--port", type=int, default=8765, help="listener port (default: 8765; 0 chooses an available port)")
    parser.add_argument("--app-origin", help="exact secure PWA origin, for example https://vault.example.pages.dev")
    parser.add_argument("--key-file", type=Path, help="0600 file containing an unpadded base64url 32-byte secret")
    parser.add_argument("--receiver-socket", type=Path, help="canonical absolute owner-only Unix socket path; enables upload data channel")
    parser.add_argument("--receiver-token-file", type=Path, help="owner-only file containing exactly 64 lowercase hex bytes")
    parser.add_argument("--generate-key", type=Path, help="create a random key file once with mode 0600")
    parser.add_argument("--telemetry", action="store_true", help="emit coarse event names without secrets or SDP")
    parser.add_argument("--quiet", action="store_true", help="suppress startup and telemetry output")
    return parser


async def run(config: PeerConfig, *, quiet: bool = False) -> None:
    app = create_app(config)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    site = web.TCPSite(runner, host=config.bind_ip, port=config.port, shutdown_timeout=2.0)
    try:
        await site.start()
        sockets = site._server.sockets if site._server is not None else []
        actual_port = sockets[0].getsockname()[1] if sockets else config.port
        state = app[PEER_STATE_KEY]
        state.port = actual_port
        state.expected_host = f"{state.relay_host}:{actual_port}"
        state.relay_origin = f"http://{state.expected_host}"
        if not quiet:
            print(f"LAN signaling pilot listening at http://{state.expected_host}/relay", flush=True)
        await asyncio.Event().wait()
    finally:
        await runner.cleanup()


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.generate_key is not None:
        if any(value is not None for value in (args.bind, args.relay_host, args.app_origin, args.key_file,
                                                args.receiver_socket, args.receiver_token_file)) or args.telemetry:
            raise SystemExit("--generate-key cannot be combined with listener options")
        try:
            generate_key_file(args.generate_key)
        except FileExistsError:
            raise SystemExit("key file already exists; refusing to replace it") from None
        if not args.quiet:
            print(f"Created key file {args.generate_key} with mode 0600")
        return 0
    if args.bind is None or args.relay_host is None or args.app_origin is None or args.key_file is None:
        raise SystemExit("--bind, --relay-host, --app-origin, and --key-file are required to start the listener")
    if (args.receiver_socket is None) != (args.receiver_token_file is None):
        raise SystemExit("--receiver-socket and --receiver-token-file must be supplied together")
    try:
        bind_ip = validate_private_ipv4(args.bind)
        relay_host = validate_relay_host(args.relay_host)
        app_origin = validate_app_origin(args.app_origin)
        key = read_key(args.key_file)
        receiver_socket = (
            validate_receiver_socket(args.receiver_socket, require_socket=False)
            if args.receiver_socket is not None
            else None
        )
        receiver_token = (
            read_receiver_token(args.receiver_token_file) if args.receiver_token_file is not None else None
        )
    except (OSError, ValueError) as exc:
        raise SystemExit(str(exc)) from None
    config = PeerConfig(
        bind_ip=bind_ip,
        relay_host=relay_host,
        port=args.port,
        app_origin=app_origin,
        key=key,
        telemetry=args.telemetry and not args.quiet,
        receiver_socket=receiver_socket,
        receiver_token=receiver_token,
    )
    try:
        asyncio.run(run(config, quiet=args.quiet))
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
