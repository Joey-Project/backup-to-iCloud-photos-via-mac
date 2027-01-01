import asyncio
import json
import os
import stat
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch
from uuid import uuid4

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription

import lan_upload
import peer


KEY = bytes(range(32))
RELAY_HOST = "joeys-mac-mini.local"
RELAY_PORT = 8765
RELAY_ORIGIN = f"http://{RELAY_HOST}:{RELAY_PORT}"
APP_ORIGIN = "https://vault.example.pages.dev"
RECEIVER_TOKEN = "a" * 64


def make_config(
    *,
    bridge_path: Path | None = None,
    receiver_socket: Path | None = None,
    receiver_token: str | None = None,
) -> peer.PeerConfig:
    return peer.PeerConfig(
        bind_ip="127.0.0.1",
        relay_host=RELAY_HOST,
        port=RELAY_PORT,
        app_origin=APP_ORIGIN,
        key=KEY,
        bridge_path=bridge_path or peer.ROOT / "bridge.html",
        receiver_socket=receiver_socket,
        receiver_token=receiver_token,
    )


async def start_unix_site(app: web.Application, socket_path: Path) -> web.AppRunner:
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    site = web.UnixSite(runner, str(socket_path))
    await site.start()
    os.chmod(socket_path, 0o600)
    return runner


class PeerUnitTests(unittest.TestCase):
    def test_direction_keys_and_authenticated_packets(self) -> None:
        offer = peer.encrypt_packet(KEY, "offer", b"synthetic offer payload")
        answer = peer.encrypt_packet(KEY, "answer", b"synthetic answer payload")
        self.assertNotEqual(peer.derive_key(KEY, peer.OFFER_INFO), peer.derive_key(KEY, peer.ANSWER_INFO))
        self.assertEqual(peer.decrypt_packet(KEY, "offer", offer), b"synthetic offer payload")
        self.assertEqual(peer.decrypt_packet(KEY, "answer", answer), b"synthetic answer payload")
        with self.assertRaises(Exception):
            peer.decrypt_packet(KEY, "answer", offer)

    def test_origin_host_and_key_validation(self) -> None:
        self.assertEqual(peer.validate_private_ipv4("127.0.0.1"), "127.0.0.1")
        self.assertEqual(peer.validate_relay_host(RELAY_HOST), RELAY_HOST)
        self.assertEqual(peer.validate_app_origin(APP_ORIGIN), APP_ORIGIN)
        for address in ("0.0.0.0", "192.0.2.4", "::1", "example.com"):
            with self.subTest(address=address), self.assertRaises(ValueError):
                peer.validate_private_ipv4(address)
        for host in ("example.com", "JOEYS-MAC-MINI.local", "one.two.local", "joeys.local:8765"):
            with self.subTest(host=host), self.assertRaises(ValueError):
                peer.validate_relay_host(host)
        for origin in ("http://vault.example", "https://vault.example/path", "https://user@vault.example", "https://bad\\host"):
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                peer.validate_app_origin(origin)

    def test_sdp_candidate_policy(self) -> None:
        datachannel_sdp = "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\n"
        for candidate in (
            "a=candidate:1 1 udp 1 192.168.4.5 12345 typ host\n",
            "a=candidate:1 1 udp 1 fd00::1234 12345 typ host\n",
            "a=candidate:1 1 udp 1 F00BA4.local 12345 typ host\n",
        ):
            with self.subTest(candidate=candidate):
                self.assertIn(candidate, peer.sanitize_sdp(datachannel_sdp + candidate))

        mixed = datachannel_sdp + "".join(
            (
                "a=candidate:ok4 1 udp 10 192.168.4.5 12345 typ host generation 0 network-id 1\n",
                "a=candidate:ok6 1 udp 10 fd00::1234 12346 typ host\n",
                "a=candidate:okmdns 1 udp 10 F00BA4.local 12347 typ host\n",
                "a=candidate:public4 1 udp 10 8.8.8.8 53 typ host\n",
                "a=candidate:public6 1 udp 10 2001:4860::8888 53 typ host\n",
                "a=candidate:linklocal6 1 udp 10 fe80::1 53 typ host\n",
                "a=candidate:srflx 1 udp 10 192.168.4.6 12348 typ srflx raddr 8.8.8.8 rport 53\n",
                "a=candidate:relay 1 udp 10 192.168.4.7 12349 typ relay\n",
                "a=remote-candidates:1 8.8.8.8 53\n",
            )
        )
        sanitized = peer.sanitize_sdp("c=IN IP4 8.8.8.8\n" + mixed)
        for allowed in ("192.168.4.5", "fd00::1234", "F00BA4.local"):
            self.assertIn(allowed, sanitized)
        for denied in ("8.8.8.8", "2001:4860::8888", "fe80::1", "raddr", "remote-candidates"):
            self.assertNotIn(denied, sanitized)
        self.assertIn("c=IN IP4 0.0.0.0", sanitized)
        self.assertEqual(peer.sanitize_sdp(datachannel_sdp), datachannel_sdp)

        for media_lines in (
            "m=audio 9 UDP/TLS/RTP/SAVPF 111\n",
            "m=video 9 UDP/TLS/RTP/SAVPF 96\n",
            "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\nm=audio 9 UDP/TLS/RTP/SAVPF 111\n",
        ):
            with self.subTest(media_lines=media_lines), self.assertRaises(ValueError):
                peer.sanitize_sdp(media_lines)

    def test_key_file_is_private_and_never_replaced(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            key_path = Path(directory) / "lan.key"
            peer.generate_key_file(key_path)
            self.assertEqual(stat.S_IMODE(key_path.stat().st_mode), 0o600)
            self.assertEqual(len(peer.read_key(key_path)), 32)
            with self.assertRaises(FileExistsError):
                peer.generate_key_file(key_path)

    def test_challenges_expire_and_remain_bounded(self) -> None:
        state = peer.PeerState(make_config())
        challenge = state.issue_challenge()
        state.challenges[challenge] = time.monotonic() - 1
        self.assertFalse(state.is_challenge_current(challenge))
        for _ in range(peer.MAX_CHALLENGES + 1):
            state.issue_challenge()
        self.assertEqual(len(state.challenges), peer.MAX_CHALLENGES)

    def test_receiver_token_file_and_request_allowlist(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            token_path = Path(directory) / "receiver.token"
            token_path.write_bytes(RECEIVER_TOKEN.encode("ascii"))
            token_path.chmod(0o600)
            self.assertEqual(lan_upload.read_receiver_token(token_path), RECEIVER_TOKEN)
            token_path.write_bytes((RECEIVER_TOKEN + "\n").encode("ascii"))
            with self.assertRaises(ValueError):
                lan_upload.read_receiver_token(token_path)
            token_path.write_bytes(RECEIVER_TOKEN.encode("ascii"))
            token_path.chmod(0o644)
            with self.assertRaises(ValueError):
                lan_upload.read_receiver_token(token_path)

            fifo_path = Path(directory) / "receiver.fifo"
            os.mkfifo(fifo_path)
            with self.assertRaises(ValueError):
                lan_upload.read_receiver_token(fifo_path)

        request_id = str(uuid4())
        header = {"id": request_id, "method": "GET", "path": "/session", "size": 0}
        self.assertEqual(lan_upload.parse_request_header(json.dumps(header)).path, "/session")
        invalid_headers = (
            {**header, "path": "/session?x=1"},
            {**header, "path": "/uploads/00000000-0000-4000-8000-000000000001/commit", "method": "GET"},
            {**header, "method": "POST", "path": "/uploads", "size": 0},
            {**header, "method": "PUT", "path": "/uploads/00000000-0000-4000-8000-000000000001/chunks/00", "size": 1},
            {**header, "method": "PUT", "path": "/uploads/00000000-0000-4000-8000-000000000001/chunks/128", "size": 1},
            {**header, "size": True},
        )
        for invalid in invalid_headers:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                lan_upload.parse_request_header(json.dumps(invalid))

        manifest = b'{"requestId":"00000000-0000-4000-8000-000000000001","sha256":"' + b"a" * 64 + b'","size":1}'
        manifest_request = lan_upload.parse_request_header(
            json.dumps({"id": request_id, "method": "POST", "path": "/uploads", "size": len(manifest)})
        )
        lan_upload.validate_request_body(manifest_request, manifest)
        with self.assertRaises(ValueError):
            lan_upload.validate_request_body(manifest_request, b"[]")

    def test_upload_mode_requires_paired_socket_and_token_and_rejects_unsafe_paths(self) -> None:
        with self.assertRaises(ValueError):
            peer.create_app(make_config(receiver_socket=Path("/private/tmp/missing/receiver.sock")))
        with tempfile.TemporaryDirectory(prefix="lan-socket-test-", dir="/private/tmp") as directory:
            parent = Path(directory).resolve()
            socket_path = parent / "receiver.sock"
            self.assertEqual(lan_upload.validate_receiver_socket(socket_path, require_socket=False), socket_path)
            with self.assertRaises(FileNotFoundError):
                lan_upload.validate_receiver_socket(socket_path, require_socket=True)

            regular_path = parent / "regular"
            regular_path.write_bytes(b"not a socket")
            with self.assertRaises(ValueError):
                lan_upload.validate_receiver_socket(regular_path, require_socket=False)

            symlink_path = parent / "symlink"
            symlink_path.symlink_to(regular_path)
            with self.assertRaises(ValueError):
                lan_upload.validate_receiver_socket(symlink_path, require_socket=False)

            unsafe_parent = parent / "public"
            unsafe_parent.mkdir(mode=0o755)
            unsafe_path = unsafe_parent / "receiver.sock"
            with self.assertRaises(ValueError):
                lan_upload.validate_receiver_socket(unsafe_path, require_socket=False)

            with self.assertRaises(ValueError):
                peer.create_app(make_config(receiver_socket=socket_path))
            app = peer.create_app(make_config(receiver_socket=socket_path, receiver_token=RECEIVER_TOKEN))
            self.assertEqual(app[peer.PEER_STATE_KEY].config.receiver_socket, socket_path)


class PeerHTTPTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.client = TestClient(TestServer(peer.create_app(make_config())))
        await self.client.start_server()

    async def asyncTearDown(self) -> None:
        await self.client.close()

    def headers(self, *, origin: str | None = None, host: str = f"{RELAY_HOST}:{RELAY_PORT}") -> dict[str, str]:
        headers = {"Host": host}
        if origin is not None:
            headers["Origin"] = origin
        return headers

    async def test_exact_host_origin_and_bridge_headers(self) -> None:
        bad_host = await self.client.get("/challenge", headers=self.headers(host="127.0.0.1:8765"))
        self.assertEqual(bad_host.status, 403)
        bad_origin = await self.client.get("/challenge", headers=self.headers(origin="https://attacker.example"))
        self.assertEqual(bad_origin.status, 403)
        bridge = await self.client.get("/relay", headers=self.headers())
        self.assertEqual(bridge.status, 200)
        body = await bridge.text()
        self.assertIn(f"const appOrigin = '{APP_ORIGIN}'", body)
        self.assertNotIn("__APP_ORIGIN__", body)
        self.assertIn("connect-src 'self'", bridge.headers["Content-Security-Policy"])
        self.assertIn("frame-ancestors 'none'", bridge.headers["Content-Security-Policy"])
        self.assertEqual(bridge.headers["Cache-Control"], "no-store")

    async def make_offer_packet(
        self,
        extra_sdp: str = "",
        *,
        channel_label: str = "probe",
        client: TestClient | None = None,
    ) -> tuple[RTCPeerConnection, Any, dict[str, str], str]:
        relay_client = client or self.client
        response = await relay_client.get("/challenge", headers=self.headers())
        self.assertEqual(response.status, 200)
        challenge = (await response.json())["challenge"]
        browser = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        data_channel = browser.createDataChannel(channel_label, ordered=True)
        local_offer = await browser.createOffer()
        await browser.setLocalDescription(local_offer)
        message = {
            "version": 1,
            "type": "offer",
            "session": str(uuid4()),
            "challenge": challenge,
            "sdp": browser.localDescription.sdp + extra_sdp,
        }
        packet = peer.encrypt_packet(KEY, "offer", json.dumps(message, separators=(",", ":")).encode())
        return browser, data_channel, packet, message["session"]

    async def test_offer_answer_probe_and_replay_rejection(self) -> None:
        extra_candidates = (
            "a=candidate:public6 1 udp 10 2001:4860::8888 60001 typ host\r\n"
            "a=candidate:linklocal6 1 udp 10 fe80::1 60002 typ host\r\n"
            "a=remote-candidates:1 8.8.8.8 53\r\n"
        )
        browser, data_channel, packet, _ = await self.make_offer_packet(extra_candidates)
        captured_sdp: list[str] = []
        base_peer_class = peer.RTCPeerConnection

        class CapturingPeerConnection(base_peer_class):
            async def setRemoteDescription(self, description: Any) -> None:
                captured_sdp.append(description.sdp)
                await super().setRemoteDescription(description)

        echo = asyncio.get_running_loop().create_future()
        opened = asyncio.get_running_loop().create_future()
        data_channel.on("open", lambda: opened.set_result(None) if not opened.done() else None)
        data_channel.on("message", lambda value: echo.set_result(value) if not echo.done() else None)
        next_browser: RTCPeerConnection | None = None
        try:
            damaged = dict(packet)
            last = damaged["ciphertext"][-1]
            damaged["ciphertext"] = damaged["ciphertext"][:-1] + ("A" if last != "A" else "B")
            unauthenticated = await self.client.post(
                "/offer",
                json=damaged,
                headers=self.headers(origin=RELAY_ORIGIN),
            )
            self.assertEqual(unauthenticated.status, 400)

            with patch.object(peer, "RTCPeerConnection", CapturingPeerConnection):
                response = await self.client.post(
                    "/offer",
                    json=packet,
                    headers=self.headers(origin=RELAY_ORIGIN),
                )
            self.assertEqual(response.status, 200, await response.text())
            self.assertEqual(len(captured_sdp), 1)
            self.assertNotIn("2001:4860::8888", captured_sdp[0])
            self.assertNotIn("fe80::1", captured_sdp[0])
            self.assertNotIn("remote-candidates", captured_sdp[0])
            encrypted_answer = await response.json()
            answer_message = json.loads(peer.decrypt_packet(KEY, "answer", encrypted_answer))
            self.assertEqual(answer_message["type"], "answer")
            await browser.setRemoteDescription(RTCSessionDescription(sdp=answer_message["sdp"], type="answer"))
            await asyncio.wait_for(opened, timeout=10)
            data_channel.send(peer.PROBE)
            self.assertEqual(await asyncio.wait_for(echo, timeout=10), peer.PROBE)

            replay = await self.client.post("/offer", json=packet, headers=self.headers(origin=RELAY_ORIGIN))
            self.assertEqual(replay.status, 409)

            closed = asyncio.get_running_loop().create_future()
            data_channel.on("close", lambda: closed.set_result(None) if not closed.done() else None)
            data_channel.send(b"not-the-synthetic-probe")
            await asyncio.wait_for(closed, timeout=5)

            next_browser, next_channel, next_packet, _ = await self.make_offer_packet()
            next_opened = asyncio.get_running_loop().create_future()
            next_channel.on("open", lambda: next_opened.set_result(None) if not next_opened.done() else None)
            next_response = await self.client.post(
                "/offer",
                json=next_packet,
                headers=self.headers(origin=RELAY_ORIGIN),
            )
            self.assertEqual(next_response.status, 200, await next_response.text())
            next_answer = json.loads(peer.decrypt_packet(KEY, "answer", await next_response.json()))
            await next_browser.setRemoteDescription(RTCSessionDescription(sdp=next_answer["sdp"], type="answer"))
            await asyncio.wait_for(next_opened, timeout=10)
            await next_browser.close()

            state = self.client.server.app[peer.PEER_STATE_KEY]
            for _ in range(100):
                if not state.peers:
                    break
                await asyncio.sleep(0.01)
            self.assertFalse(state.peers, "closed loopback peer retained an active slot")

            third_browser, _, third_packet, _ = await self.make_offer_packet()
            try:
                third_response = await self.client.post(
                    "/offer",
                    json=third_packet,
                    headers=self.headers(origin=RELAY_ORIGIN),
                )
                self.assertEqual(third_response.status, 200, await third_response.text())
            finally:
                await third_browser.close()

            await self.client.close()
            self.client = TestClient(TestServer(peer.create_app(make_config())))
            await self.client.start_server()
            after_restart = await self.client.post(
                "/offer",
                json=packet,
                headers=self.headers(origin=RELAY_ORIGIN),
            )
            self.assertEqual(after_restart.status, 409)
        finally:
            await browser.close()
            if next_browser is not None:
                await next_browser.close()

    async def test_post_requires_exact_origin(self) -> None:
        response = await self.client.post("/offer", json={}, headers=self.headers(origin="https://attacker.example"))
        self.assertEqual(response.status, 403)

    async def test_upload_channel_forwards_serialized_requests_to_loopback_only(self) -> None:
        calls: list[dict[str, Any]] = []

        async def upstream(request: web.Request) -> web.Response:
            body = await request.read()
            calls.append(
                {
                    "method": request.method,
                    "path": request.path,
                    "host": request.headers.get("Host"),
                    "origin": request.headers.get("Origin"),
                    "authorization": request.headers.get("Authorization"),
                    "content_type": request.headers.get("Content-Type"),
                    "body": body,
                }
            )
            status = 201 if request.method == "POST" else 202 if request.method == "PUT" else 200
            return web.json_response(
                {"path": request.path, "method": request.method, "bytes": len(body)},
                status=status,
                headers={"Cache-Control": "no-store"},
            )

        upstream_app = web.Application()
        upstream_app.router.add_route("*", "/api/lan-v1/{tail:.*}", upstream)
        socket_directory = tempfile.TemporaryDirectory(prefix="lan-upload-receiver-", dir="/private/tmp")
        socket_path = Path(socket_directory.name).resolve() / "receiver.sock"
        upstream_runner = await start_unix_site(upstream_app, socket_path)
        relay_client = TestClient(
            TestServer(
                peer.create_app(
                    make_config(receiver_socket=socket_path, receiver_token=RECEIVER_TOKEN)
                )
            )
        )
        await relay_client.start_server()
        browser: RTCPeerConnection | None = None
        probe_timeout_patch = patch.object(peer, "PEER_LIFETIME_SECONDS", 0.05)
        probe_timeout_patch.start()
        try:
            browser, channel, packet, session = await self.make_offer_packet(
                channel_label="vault-upload-v1",
                client=relay_client,
            )
            opened = asyncio.get_running_loop().create_future()
            replies: asyncio.Queue[str] = asyncio.Queue()
            channel.on("open", lambda: opened.set_result(None) if not opened.done() else None)
            channel.on("message", lambda value: replies.put_nowait(value) if isinstance(value, str) else None)
            response = await relay_client.post(
                "/offer",
                json=packet,
                headers=self.headers(origin=RELAY_ORIGIN),
            )
            self.assertEqual(response.status, 200, await response.text())
            answer = json.loads(peer.decrypt_packet(KEY, "answer", await response.json()))
            await browser.setRemoteDescription(RTCSessionDescription(sdp=answer["sdp"], type="answer"))
            await asyncio.wait_for(opened, timeout=10)
            await asyncio.sleep(0.1)
            relay_state = relay_client.server.app[peer.PEER_STATE_KEY]
            self.assertIn(session, relay_state.peers)
            self.assertNotIn(session, relay_state.peer_timers)

            async def request(method: str, path: str, body: bytes = b"") -> dict[str, Any]:
                request_id = str(uuid4())
                header = json.dumps(
                    {"id": request_id, "method": method, "path": path, "size": len(body)},
                    separators=(",", ":"),
                )
                channel.send(header)
                for offset in range(0, len(body), lan_upload.MAX_FRAME_BYTES):
                    channel.send(body[offset : offset + lan_upload.MAX_FRAME_BYTES])
                reply = json.loads(await asyncio.wait_for(replies.get(), timeout=10))
                self.assertEqual(reply["id"], request_id)
                return reply

            session_reply = await request("GET", "/session")
            self.assertEqual(session_reply["status"], 200)
            self.assertEqual(session_reply["body"], {"path": "/api/lan-v1/session", "method": "GET", "bytes": 0})

            manifest = b'{"requestId":"00000000-0000-4000-8000-000000000001","sha256":"' + b"a" * 64 + b'","size":20000}'
            upload_reply = await request("POST", "/uploads", manifest)
            self.assertEqual(upload_reply["status"], 201)
            self.assertEqual(upload_reply["body"]["bytes"], len(manifest))

            chunk = bytes(index % 251 for index in range(20_000))
            upload_id = "00000000-0000-4000-8000-000000000001"
            chunk_reply = await request("PUT", f"/uploads/{upload_id}/chunks/0", chunk)
            self.assertEqual(chunk_reply["status"], 202)
            self.assertEqual(chunk_reply["body"]["bytes"], len(chunk))

            self.assertEqual(len(calls), 3)
            for call in calls:
                self.assertEqual(call["host"], "localhost")
                self.assertIsNone(call["origin"])
                self.assertEqual(call["authorization"], f"Bearer {RECEIVER_TOKEN}")
            self.assertEqual(calls[0]["content_type"], None)
            self.assertEqual(calls[1]["content_type"], "application/json")
            self.assertEqual(calls[1]["body"], manifest)
            self.assertEqual(calls[2]["content_type"], "application/octet-stream")
            self.assertEqual(calls[2]["body"], chunk)
        finally:
            probe_timeout_patch.stop()
            if browser is not None:
                await browser.close()
            await relay_client.close()
            await upstream_runner.cleanup()
            socket_path.unlink(missing_ok=True)
            socket_directory.cleanup()

    async def test_upload_peer_without_an_open_channel_expires_at_open_deadline(self) -> None:
        upstream_app = web.Application()

        async def session(_: web.Request) -> web.Response:
            return web.json_response({"ownerId": "fixture"}, headers={"Cache-Control": "no-store"})

        upstream_app.router.add_get("/api/lan-v1/session", session)
        socket_directory = tempfile.TemporaryDirectory(prefix="lan-upload-deadline-", dir="/private/tmp")
        socket_path = Path(socket_directory.name).resolve() / "receiver.sock"
        upstream_runner = await start_unix_site(upstream_app, socket_path)
        upload_app = peer.create_app(
            make_config(receiver_socket=socket_path, receiver_token=RECEIVER_TOKEN)
        )
        relay_client = TestClient(TestServer(upload_app))
        await relay_client.start_server()
        browser: RTCPeerConnection | None = None
        try:
            with patch.object(peer, "UPLOAD_CHANNEL_OPEN_TIMEOUT_SECONDS", 0.2):
                browser, _, packet, _ = await self.make_offer_packet(
                    channel_label="vault-upload-v1",
                    client=relay_client,
                )
                response = await relay_client.post(
                    "/offer",
                    json=packet,
                    headers=self.headers(origin=RELAY_ORIGIN),
                )
                self.assertEqual(response.status, 200, await response.text())
                state = upload_app[peer.PEER_STATE_KEY]
                for _ in range(100):
                    if not state.peers and not state.peer_timers:
                        break
                    await asyncio.sleep(0.01)
                self.assertFalse(state.peers, "upload peer without an open channel was not expired")
                self.assertFalse(state.peer_timers, "upload open-deadline timer was not cleaned up")
        finally:
            if browser is not None:
                await browser.close()
            await relay_client.close()
            await upstream_runner.cleanup()
            socket_path.unlink(missing_ok=True)
            socket_directory.cleanup()

    async def test_missing_and_replaced_receiver_socket_fail_closed_without_tcp(self) -> None:
        socket_directory = tempfile.TemporaryDirectory(prefix="lan-upload-socket-", dir="/private/tmp")
        socket_path = Path(socket_directory.name).resolve() / "receiver.sock"
        tcp_connections = 0

        async def tcp_client(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
            nonlocal tcp_connections
            tcp_connections += 1
            writer.close()
            await writer.wait_closed()

        tcp_server = await asyncio.start_server(tcp_client, host="127.0.0.1", port=0)
        upstream_runner: web.AppRunner | None = None
        try:
            peer.create_app(make_config(receiver_socket=socket_path, receiver_token=RECEIVER_TOKEN))
            request = lan_upload.parse_request_header(
                json.dumps({"id": str(uuid4()), "method": "GET", "path": "/session", "size": 0})
            )
            missing_reply = json.loads(
                await lan_upload.forward_request(socket_path, RECEIVER_TOKEN, request, b"")
            )
            self.assertEqual(missing_reply["status"], 503)

            upstream_app = web.Application()

            async def session(_: web.Request) -> web.Response:
                return web.json_response({"ownerId": "fixture"}, headers={"Cache-Control": "no-store"})

            upstream_app.router.add_get("/api/lan-v1/session", session)
            upstream_runner = await start_unix_site(upstream_app, socket_path)
            returned_reply = json.loads(
                await lan_upload.forward_request(socket_path, RECEIVER_TOKEN, request, b"")
            )
            self.assertEqual(returned_reply["status"], 200)
            self.assertEqual(returned_reply["body"], {"ownerId": "fixture"})

            await upstream_runner.cleanup()
            upstream_runner = None
            socket_path.unlink(missing_ok=True)
            socket_path.write_bytes(b"replaced socket")
            replaced_reply = json.loads(
                await lan_upload.forward_request(socket_path, RECEIVER_TOKEN, request, b"")
            )
            self.assertEqual(replaced_reply["status"], 503)
            await asyncio.sleep(0)
            self.assertEqual(tcp_connections, 0)
        finally:
            if upstream_runner is not None:
                await upstream_runner.cleanup()
            tcp_server.close()
            await tcp_server.wait_closed()
            socket_path.unlink(missing_ok=True)
            socket_directory.cleanup()


if __name__ == "__main__":
    unittest.main()
