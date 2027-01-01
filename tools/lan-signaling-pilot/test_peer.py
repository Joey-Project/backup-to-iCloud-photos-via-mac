import asyncio
import json
import stat
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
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
        peer.validate_sdp(datachannel_sdp + "a=candidate:1 1 udp 1 192.168.4.5 12345 typ host\n")
        peer.validate_sdp(datachannel_sdp + "a=candidate:1 1 udp 1 fd00::1234 12345 typ host\n")
        peer.validate_sdp(datachannel_sdp + "a=candidate:1 1 udp 1 F00BA4.local 12345 typ host\n")
        peer.validate_sdp(datachannel_sdp)
        for candidate in (
            "a=candidate:1 1 udp 1 8.8.8.8 53 typ host\n",
            "a=candidate:1 1 udp 1 192.168.4.5 12345 typ srflx\n",
            "a=candidate:1 1 udp 1 remote.example 12345 typ host\n",
            "a=candidate:1 1 udp 1 10.0.0.1 12345 typ relay\n",
        ):
            with self.subTest(candidate=candidate), self.assertRaises(ValueError):
                peer.validate_sdp(datachannel_sdp + candidate)
        for media_lines in (
            "m=audio 9 UDP/TLS/RTP/SAVPF 111\n",
            "m=video 9 UDP/TLS/RTP/SAVPF 96\n",
            "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\nm=audio 9 UDP/TLS/RTP/SAVPF 111\n",
        ):
            with self.subTest(media_lines=media_lines), self.assertRaises(ValueError):
                peer.validate_sdp(media_lines)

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

    async def make_offer_packet(self) -> tuple[RTCPeerConnection, Any, dict[str, str], str]:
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
            "sdp": browser.localDescription.sdp,
        }
        packet = peer.encrypt_packet(KEY, "offer", json.dumps(message, separators=(",", ":")).encode())
        return browser, data_channel, packet, message["session"]

    async def test_offer_answer_probe_and_replay_rejection(self) -> None:
        browser, data_channel, packet, _ = await self.make_offer_packet()
        echo = asyncio.get_running_loop().create_future()
        opened = asyncio.get_running_loop().create_future()
        data_channel.on("open", lambda: opened.set_result(None) if not opened.done() else None)
        data_channel.on("message", lambda value: echo.set_result(value) if not echo.done() else None)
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

            response = await self.client.post(
                "/offer",
                json=packet,
                headers=self.headers(origin=RELAY_ORIGIN),
            )
            self.assertEqual(response.status, 200, await response.text())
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

    async def test_post_requires_exact_origin(self) -> None:
        response = await self.client.post("/offer", json={}, headers=self.headers(origin="https://attacker.example"))
        self.assertEqual(response.status, 403)


if __name__ == "__main__":
    unittest.main()
