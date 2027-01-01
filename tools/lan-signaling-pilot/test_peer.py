import asyncio
import json
import stat
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch
from uuid import uuid4

from aiohttp.test_utils import TestClient, TestServer
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription

import peer


KEY = bytes(range(32))
RELAY_HOST = "joeys-mac-mini.local"
RELAY_PORT = 8765
RELAY_ORIGIN = f"http://{RELAY_HOST}:{RELAY_PORT}"
APP_ORIGIN = "https://vault.example.pages.dev"


def make_config(*, bridge_path: Path | None = None) -> peer.PeerConfig:
    return peer.PeerConfig(
        bind_ip="127.0.0.1",
        relay_host=RELAY_HOST,
        port=RELAY_PORT,
        app_origin=APP_ORIGIN,
        key=KEY,
        bridge_path=bridge_path or peer.ROOT / "bridge.html",
    )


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

    async def make_offer_packet(self, extra_sdp: str = "") -> tuple[RTCPeerConnection, Any, dict[str, str], str]:
        response = await self.client.get("/challenge", headers=self.headers())
        self.assertEqual(response.status, 200)
        challenge = (await response.json())["challenge"]
        browser = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        data_channel = browser.createDataChannel("probe")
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


if __name__ == "__main__":
    unittest.main()
