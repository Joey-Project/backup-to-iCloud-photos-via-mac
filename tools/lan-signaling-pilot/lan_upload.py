"""Bounded allowlisted IPC from the WebRTC peer to the loopback Swift receiver."""

from __future__ import annotations

import asyncio
import json
import os
import re
import stat
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from uuid import UUID

import aiohttp


MAX_FRAME_BYTES = 16_384
MAX_CHUNK_BYTES = 4_194_304
MAX_MANIFEST_BYTES = 1_024
MAX_REPLY_BYTES = 16_384
MAX_UPSTREAM_BODY_BYTES = 16_384
REQUEST_TIMEOUT_SECONDS = 15.0
CHANNEL_INACTIVITY_SECONDS = 30.0
MAX_QUEUED_FRAMES = MAX_CHUNK_BYTES // MAX_FRAME_BYTES + 2
REQUEST_ID_RE = re.compile(r"\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z")
UPLOAD_ID_RE = r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"
UPLOAD_STATUS_PATH_RE = re.compile(rf"\A/uploads/({UPLOAD_ID_RE})\Z")
CHUNK_PATH_RE = re.compile(rf"\A/uploads/({UPLOAD_ID_RE})/chunks/(0|[1-9][0-9]{{0,2}})\Z")
COMMIT_PATH_RE = re.compile(rf"\A/uploads/({UPLOAD_ID_RE})/commit\Z")
RECEIVER_TOKEN_RE = re.compile(rb"\A[0-9a-f]{64}\Z")


@dataclass(frozen=True)
class UploadRequest:
    request_id: str
    method: str
    path: str
    size: int
    content_type: str | None


def valid_receiver_token(value: Any) -> bool:
    return isinstance(value, str) and value.isascii() and RECEIVER_TOKEN_RE.fullmatch(value.encode("ascii")) is not None


def read_receiver_token(path: Path) -> str:
    open_flags = os.O_RDONLY | os.O_NONBLOCK
    if hasattr(os, "O_NOFOLLOW"):
        open_flags |= os.O_NOFOLLOW
    descriptor = os.open(path, open_flags)
    try:
        info = os.fstat(descriptor)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_mode & 0o077
            or info.st_size != 64
        ):
            raise ValueError("receiver token file must be owner-only and contain exactly 64 lowercase hex bytes")
        token = os.read(descriptor, 65)
        if len(token) != 64 or RECEIVER_TOKEN_RE.fullmatch(token) is None:
            raise ValueError("receiver token file must be owner-only and contain exactly 64 lowercase hex bytes")
        return token.decode("ascii")
    finally:
        os.close(descriptor)


def _strict_json(raw: bytes) -> Any:
    def unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        result: dict[str, Any] = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("duplicate JSON field")
            result[key] = value
        return result

    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_pairs)


def _valid_uuid_v4(value: Any) -> bool:
    if not isinstance(value, str) or REQUEST_ID_RE.fullmatch(value) is None:
        return False
    try:
        parsed = UUID(value)
    except ValueError:
        return False
    return parsed.version == 4 and str(parsed) == value


def parse_request_header(frame: Any) -> UploadRequest:
    if not isinstance(frame, str):
        raise ValueError("request header must be a JSON text frame")
    raw = frame.encode("utf-8")
    if not raw or len(raw) > MAX_FRAME_BYTES:
        raise ValueError("request header is too large")
    header = _strict_json(raw)
    if not isinstance(header, dict) or set(header) != {"id", "method", "path", "size"}:
        raise ValueError("invalid request header")
    if not _valid_uuid_v4(header["id"]):
        raise ValueError("invalid request id")
    method, path, size = header["method"], header["path"], header["size"]
    if not isinstance(method, str) or not isinstance(path, str) or type(size) is not int:
        raise ValueError("invalid request fields")
    if not path.startswith("/") or "?" in path or "#" in path or "\\" in path or "%" in path:
        raise ValueError("invalid request path")

    content_type: str | None = None
    valid = False
    if method == "GET" and (path == "/session" or UPLOAD_STATUS_PATH_RE.fullmatch(path)):
        valid = size == 0
    elif method == "POST" and path == "/uploads":
        valid = 1 <= size <= MAX_MANIFEST_BYTES
        content_type = "application/json"
    elif method == "POST" and COMMIT_PATH_RE.fullmatch(path):
        valid = size == 0
    elif method == "PUT":
        match = CHUNK_PATH_RE.fullmatch(path)
        valid = bool(match and int(match.group(2)) <= 127 and 1 <= size <= MAX_CHUNK_BYTES)
        content_type = "application/octet-stream"
    if not valid:
        raise ValueError("method, path, or size is not allowlisted")
    return UploadRequest(header["id"], method, path, size, content_type)


def validate_request_body(request: UploadRequest, body: bytes) -> None:
    if len(body) != request.size:
        raise ValueError("request body size mismatch")
    if request.method == "POST" and request.path == "/uploads":
        value = _strict_json(body)
        if not isinstance(value, dict):
            raise ValueError("manifest must be a JSON object")


def _encode_reply(request_id: str, status: int, body: dict[str, Any]) -> str:
    reply = json.dumps(
        {"id": request_id, "status": status, "body": body},
        separators=(",", ":"),
        ensure_ascii=True,
    )
    if len(reply.encode("utf-8")) > MAX_REPLY_BYTES:
        raise ValueError("reply is too large")
    return reply


def _fixed_reply(request_id: str, status: int, error: str) -> str:
    return _encode_reply(request_id, status, {"error": error})


async def forward_request(port: int, token: str, request: UploadRequest, body: bytes) -> str:
    if type(port) is not int or not 1 <= port <= 65_535:
        raise ValueError("receiver port must be explicit")
    if RECEIVER_TOKEN_RE.fullmatch(token.encode("ascii", "strict")) is None:
        raise ValueError("invalid receiver token")
    validate_request_body(request, body)
    url = f"http://127.0.0.1:{port}/api/lan-v1{request.path}"
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json",
        "Accept-Encoding": "identity",
    }
    if request.content_type is not None:
        headers["Content-Type"] = request.content_type
    timeout = aiohttp.ClientTimeout(total=REQUEST_TIMEOUT_SECONDS, connect=3.0, sock_read=10.0)
    try:
        async with aiohttp.ClientSession(
            timeout=timeout,
            trust_env=False,
            auto_decompress=False,
            skip_auto_headers={"User-Agent"},
        ) as client:
            async with client.request(
                request.method,
                url,
                data=body if body else None,
                headers=headers,
                allow_redirects=False,
            ) as response:
                try:
                    raw = await response.content.readexactly(MAX_UPSTREAM_BODY_BYTES + 1)
                except asyncio.IncompleteReadError as incomplete:
                    raw = incomplete.partial
                if len(raw) > MAX_UPSTREAM_BODY_BYTES:
                    return _fixed_reply(request.request_id, 502, "upstream_response_too_large")
                media_type = response.headers.get("Content-Type", "").split(";", 1)[0].strip().lower()
                cache_control = response.headers.get("Cache-Control", "").strip().lower()
                if media_type != "application/json" or cache_control != "no-store":
                    return _fixed_reply(request.request_id, 502, "upstream_response_invalid")
                try:
                    response_body = _strict_json(raw)
                except (UnicodeDecodeError, json.JSONDecodeError, ValueError):
                    return _fixed_reply(request.request_id, 502, "upstream_response_invalid")
                if not isinstance(response_body, dict):
                    return _fixed_reply(request.request_id, 502, "upstream_response_invalid")
                try:
                    return _encode_reply(request.request_id, response.status, response_body)
                except ValueError:
                    return _fixed_reply(request.request_id, 502, "upstream_response_too_large")
    except (aiohttp.ClientError, asyncio.TimeoutError, OSError):
        return _fixed_reply(request.request_id, 503, "upstream_unavailable")


async def serve_upload_channel(channel: Any, port: int, token: str, on_terminal: Any) -> None:
    """Consume one serialized request at a time from an ordered reliable channel."""
    if (
        channel.label != "vault-upload-v1"
        or channel.ordered is not True
        or channel.maxRetransmits is not None
        or channel.maxPacketLifeTime is not None
        or channel.protocol != ""
        or channel.negotiated is not False
    ):
        channel.close()
        await on_terminal()
        return

    queue: asyncio.Queue[Any] = asyncio.Queue(maxsize=MAX_QUEUED_FRAMES)
    awaiting_response = False
    protocol_closed = False

    def fail_channel() -> None:
        nonlocal protocol_closed
        if protocol_closed:
            return
        protocol_closed = True
        channel.close()

    @channel.on("message")
    def on_message(data: Any) -> None:
        if protocol_closed:
            return
        if isinstance(data, str):
            frame_size = len(data.encode("utf-8"))
        elif isinstance(data, bytes):
            frame_size = len(data)
        else:
            fail_channel()
            return
        if not frame_size or frame_size > MAX_FRAME_BYTES:
            fail_channel()
            return
        if awaiting_response or queue.full():
            fail_channel()
            return
        queue.put_nowait(data)

    async def next_frame() -> Any:
        return await asyncio.wait_for(queue.get(), timeout=CHANNEL_INACTIVITY_SECONDS)

    try:
        while not protocol_closed:
            header_frame = await next_frame()
            request = parse_request_header(header_frame)
            body = bytearray()
            while len(body) < request.size:
                frame = await next_frame()
                if not isinstance(frame, bytes) or not frame or len(frame) > MAX_FRAME_BYTES:
                    raise ValueError("invalid binary request frame")
                if len(frame) > request.size - len(body):
                    raise ValueError("binary request exceeds declared size")
                body.extend(frame)
            body_bytes = bytes(body)
            validate_request_body(request, body_bytes)
            if not queue.empty():
                raise ValueError("interleaved request frame")
            awaiting_response = True
            reply = await forward_request(port, token, request, body_bytes)
            if protocol_closed:
                return
            if len(reply.encode("utf-8")) > MAX_REPLY_BYTES:
                raise ValueError("reply size exceeded")
            channel.send(reply)
            awaiting_response = False
    except asyncio.CancelledError:
        raise
    except Exception:
        fail_channel()
        await on_terminal()
