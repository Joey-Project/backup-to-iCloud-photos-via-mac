import assert from "node:assert/strict";
import test from "node:test";
import { webcrypto } from "node:crypto";
import {
  SignalingPilot,
  decodeBase64Url,
  decryptEnvelope,
  deriveDirectionalKey,
  derivePilotKeys,
  encodeBase64Url,
  encryptEnvelope,
  parsePairing
} from "./client/client.mjs";

class EventTargetStub {
  constructor() { this.listeners = new Map(); }
  addEventListener(name, listener) {
    const listeners = this.listeners.get(name) ?? new Set();
    listeners.add(listener);
    this.listeners.set(name, listeners);
  }
  removeEventListener(name, listener) { this.listeners.get(name)?.delete(listener); }
  dispatch(name, event = {}) {
    for (const listener of this.listeners.get(name) ?? []) listener(event);
  }
}

function delay(milliseconds) {
  return new Promise(resolve => setTimeout(resolve, milliseconds));
}

test("pairing accepts only a .local HTTP relay and a canonical 32-byte key", () => {
  const key = encodeBase64Url(Uint8Array.from({ length: 32 }, (_, index) => index));
  assert.deepEqual(parsePairing("mac-name.local", "8443", key), {
    origin: "http://mac-name.local:8443",
    secret: Uint8Array.from({ length: 32 }, (_, index) => index)
  });
  assert.throws(() => parsePairing("mac.subdomain.local", "8443", key));
  assert.throws(() => parsePairing("mac-name.example", "8443", key));
  assert.throws(() => parsePairing("mac-name.local", "0", key));
  assert.throws(() => parsePairing("mac-name.local", "80", key));
  assert.throws(() => parsePairing("mac-name.local", "8443", `${key}=`));
  assert.throws(() => decodeBase64Url(key, 31));
});

test("a cached navigation releases the peer and tries again when the page is restored", async () => {
  const document = new EventTargetStub();
  document.visibilityState = "visible";
  const window = new EventTargetStub();
  let attempts = 0;
  let closed = false;
  window.open = () => { attempts += 1; return null; };
  const keys = await derivePilotKeys(webcrypto.getRandomValues(new Uint8Array(32)), webcrypto);
  const pilot = new SignalingPilot({
    window,
    document,
    navigator: { onLine: true },
    store: { async get() { return { origin: "http://mac-name.local:8443", ...keys }; } },
  });
  await pilot.initialize();
  assert.equal(attempts, 1);

  pilot.peer = { close() { closed = true; } };
  pilot.probePassed = true;
  pilot.setState("passed");
  window.dispatch("pagehide", { persisted: true });
  assert.equal(closed, true);
  assert.equal(pilot.state, "recovering");
  assert.equal(pilot.probePassed, false);
  await pilot.startAutomatic("startup");
  assert.equal(attempts, 1);

  window.dispatch("pageshow", { persisted: true });
  assert.equal(attempts, 2);
  assert.equal(pilot.state, "needs-click");
  window.dispatch("pageshow", { persisted: false });
  assert.equal(attempts, 2);

  window.dispatch("pagehide", { persisted: false });
  window.dispatch("pageshow", { persisted: true });
  assert.equal(attempts, 2, "permanent teardown removes the restore listener");
});

test("HKDF keys are nonextractable and AES-GCM envelopes bind type and exact info", async () => {
  const secret = webcrypto.getRandomValues(new Uint8Array(32));
  const clientKeys = await derivePilotKeys(secret, webcrypto);
  const offerDecryptKey = await deriveDirectionalKey(secret, "offer", ["decrypt"], webcrypto);
  const answerEncryptKey = await deriveDirectionalKey(secret, "answer", ["encrypt"], webcrypto);
  assert.equal(clientKeys.offerKey.extractable, false);
  assert.equal(clientKeys.answerKey.extractable, false);
  assert.deepEqual(clientKeys.offerKey.usages, ["encrypt"]);
  assert.deepEqual(clientKeys.answerKey.usages, ["decrypt"]);

  const offer = { version: 1, type: "offer", session: "00000000-0000-4000-8000-000000000001", challenge: encodeBase64Url(new Uint8Array(32)), sdp: "synthetic sdp" };
  const packet = await encryptEnvelope(offer, clientKeys.offerKey, "offer", webcrypto);
  assert.deepEqual(Object.keys(packet).sort(), ["ciphertext", "iv"]);
  assert.equal(decodeBase64Url(packet.iv).byteLength, 12);
  assert.ok(decodeBase64Url(packet.ciphertext).byteLength >= 16);
  assert.deepEqual(JSON.parse(await decryptEnvelope(packet, offerDecryptKey, "offer", webcrypto)), offer);

  const answer = { version: 1, type: "answer", session: offer.session, challenge: offer.challenge, sdp: "synthetic answer sdp" };
  const answerPacket = await encryptEnvelope(answer, answerEncryptKey, "answer", webcrypto);
  assert.deepEqual(JSON.parse(await decryptEnvelope(answerPacket, clientKeys.answerKey, "answer", webcrypto)), answer);
  await assert.rejects(decryptEnvelope(packet, offerDecryptKey, "answer", webcrypto));

  const tampered = { ...packet, ciphertext: `${packet.ciphertext.slice(0, -1)}${packet.ciphertext.endsWith("A") ? "B" : "A"}` };
  await assert.rejects(decryptEnvelope(tampered, offerDecryptKey, "offer", webcrypto));
});

test("automatic open is attempted once, click fallback opens synchronously, and dismissed helper wake-up does not loop", async () => {
  const document = new EventTargetStub();
  document.visibilityState = "visible";
  const window = new EventTargetStub();
  const helpers = [];
  const opened = [];
  window.open = (url, name) => {
    opened.push({ url, name });
    const helper = { closed: false, close() { this.closed = true; }, postMessage() {} };
    helpers.push(helper);
    return helper;
  };
  const secret = new Uint8Array(32).fill(7);
  const keys = await derivePilotKeys(secret, webcrypto);
  const pilot = new SignalingPilot({
    window,
    document,
    navigator: { onLine: true },
    cryptoApi: webcrypto,
    store: { async get() { return { origin: "http://mac-name.local:8443", ...keys }; } },
    onState() {}
  });

  await pilot.initialize();
  assert.equal(opened.length, 1);
  assert.equal(opened[0].url, "http://mac-name.local:8443/relay");
  assert.equal(pilot.state, "signaling");

  const retry = pilot.startFromClick();
  assert.equal(opened.length, 1, "the active startup attempt is coalesced with the click");
  assert.equal(retry, pilot.activeAttempt);

  helpers[0].closed = true;
  await delay(300);
  document.visibilityState = "hidden";
  document.dispatch("visibilitychange");
  document.visibilityState = "visible";
  document.dispatch("visibilitychange");
  await delay(300);
  assert.equal(opened.length, 1, "returning from a dismissed helper does not open another helper");

  const userRetry = pilot.startFromClick();
  assert.equal(opened.length, 2, "window.open runs before the click handler returns");
  helpers[1].closed = true;
  await userRetry;
  pilot.destroy();
});

test("normal bridge close after answer is not mistaken for user dismissal during delayed decryption", async () => {
  const document = new EventTargetStub();
  document.visibilityState = "visible";
  const window = new EventTargetStub();
  const helper = { closed: false, close() { this.closed = true; }, postMessage() {} };
  const opened = [];
  window.open = (url, name) => {
    opened.push({ url, name });
    return opened.length === 1 ? helper : null;
  };
  const origin = "http://mac-name.local:8443";
  const secret = new Uint8Array(32).fill(9);
  const keys = await derivePilotKeys(secret, webcrypto);
  const offerDecryptKey = await deriveDirectionalKey(secret, "offer", ["decrypt"], webcrypto);
  const answerEncryptKey = await deriveDirectionalKey(secret, "answer", ["encrypt"], webcrypto);

  class ProbeChannel extends EventTargetStub {
    constructor() { super(); this.readyState = "connecting"; this.binaryType = "arraybuffer"; }
    send() {
      queueMicrotask(() => this.dispatch("message", { data: new TextEncoder().encode("wrong").buffer }));
    }
    close() { this.readyState = "closed"; }
  }
  class ProbePeer extends EventTargetStub {
    constructor() { super(); this.iceGatheringState = "complete"; this.connectionState = "new"; }
    createDataChannel() { this.channel = new ProbeChannel(); return this.channel; }
    async createOffer() { return { type: "offer", sdp: "synthetic offer sdp" }; }
    async setLocalDescription(description) { this.localDescription = description; }
    async setRemoteDescription() {
      this.channel.readyState = "open";
      this.connectionState = "connected";
      this.dispatch("connectionstatechange");
    }
    close() { this.connectionState = "closed"; this.channel?.close(); }
  }

  const cryptoApi = {
    getRandomValues: bytes => webcrypto.getRandomValues(bytes),
    randomUUID: () => webcrypto.randomUUID(),
    subtle: {
      encrypt: (...args) => webcrypto.subtle.encrypt(...args),
      async decrypt(...args) {
        await delay(300);
        return webcrypto.subtle.decrypt(...args);
      }
    }
  };
  const pilot = new SignalingPilot({
    window,
    document,
    navigator: { onLine: true },
    cryptoApi,
    store: { async get() { return null; } },
    rtcFactory: () => new ProbePeer(),
    onState() {}
  });
  pilot.pairing = { origin, ...keys };
  helper.postMessage = ({ kind, envelope }, targetOrigin) => {
    assert.equal(kind, "offer");
    assert.equal(targetOrigin, origin);
    void (async () => {
      const offer = JSON.parse(await decryptEnvelope(envelope, offerDecryptKey, "offer", webcrypto));
      const answer = {
        version: 1,
        type: "answer",
        session: offer.session,
        challenge: offer.challenge,
        sdp: "synthetic answer sdp"
      };
      const answerEnvelope = await encryptEnvelope(answer, answerEncryptKey, "answer", webcrypto);
      helper.closed = true;
      window.dispatch("message", { origin, source: helper, data: { kind: "answer", envelope: answerEnvelope } });
    })();
  };

  const attempt = pilot.startFromClick();
  window.dispatch("message", {
    origin,
    source: helper,
    data: { kind: "ready", challenge: encodeBase64Url(new Uint8Array(32).fill(3)) }
  });
  assert.equal(await attempt, false, "the intentionally invalid synthetic echo ends the probe");
  assert.equal(pilot.suppressForegroundRetry, false);
  document.visibilityState = "hidden";
  document.dispatch("visibilitychange");
  document.visibilityState = "visible";
  document.dispatch("visibilitychange");
  await delay(300);
  assert.equal(opened.length, 2, "a normal bridge close did not suppress the eligible foreground retry");
  pilot.destroy();
});

test("disconnect grace cancels on an in-place reconnect and releases a persistently disconnected peer", async () => {
  function makePilot(disconnectGraceMs) {
    const document = new EventTargetStub();
    document.visibilityState = "visible";
    const window = new EventTargetStub();
    const opened = [];
    window.open = (...args) => { opened.push(args); return null; };
    const pilot = new SignalingPilot({
      window,
      document,
      navigator: { onLine: true },
      cryptoApi: webcrypto,
      store: { async get() { return null; } },
      disconnectGraceMs,
      onState() {}
    });
    pilot.pairing = { origin: "http://mac-name.local:8443", offerKey: {}, answerKey: {} };
    return { pilot, opened };
  }
  function fakePeer() {
    return {
      connectionState: "connected",
      closed: false,
      close() { this.closed = true; this.connectionState = "closed"; }
    };
  }

  const transient = makePilot(25);
  const recoveredPeer = fakePeer();
  transient.pilot.peer = recoveredPeer;
  transient.pilot.handlePeerState(recoveredPeer);
  recoveredPeer.connectionState = "disconnected";
  transient.pilot.handlePeerState(recoveredPeer);
  await delay(5);
  recoveredPeer.connectionState = "connected";
  transient.pilot.handlePeerState(recoveredPeer);
  await delay(35);
  assert.equal(transient.opened.length, 0, "transient disconnect keeps the existing peer");
  assert.equal(recoveredPeer.closed, false);
  assert.equal(transient.pilot.state, "connected");

  recoveredPeer.connectionState = "disconnected";
  transient.pilot.handlePeerState(recoveredPeer);
  await transient.pilot.stopConnection();
  await delay(35);
  assert.equal(transient.opened.length, 0, "release cancels the pending recovery timer");
  transient.pilot.destroy();

  const persistent = makePilot(20);
  const stalePeer = fakePeer();
  persistent.pilot.peer = stalePeer;
  stalePeer.connectionState = "disconnected";
  persistent.pilot.handlePeerState(stalePeer);
  await delay(35);
  assert.equal(stalePeer.closed, true, "persistent disconnect releases the stale peer");
  assert.equal(persistent.pilot.peer, null);
  assert.equal(persistent.opened.length, 1, "one bounded recovery attempt was made");
  assert.equal(persistent.pilot.state, "needs-click", "popup blocking leaves the click fallback usable");
  await delay(35);
  assert.equal(persistent.opened.length, 1, "recovery failure does not loop");
  persistent.pilot.destroy();
});

test("an in-place LAN reconnect retains the same open upload channel without re-signaling", async () => {
  const document = new EventTargetStub();
  document.visibilityState = "visible";
  const window = new EventTargetStub();
  let helperAttempts = 0;
  window.open = () => { helperAttempts += 1; return null; };
  const pilot = new SignalingPilot({
    window,
    document,
    navigator: { onLine: true },
    cryptoApi: webcrypto,
    store: { async get() { return null; } },
    probe: false,
    disconnectGraceMs: 30,
    onState() {}
  });
  const channel = { readyState: "open", close() { this.readyState = "closed"; } };
  const peer = { connectionState: "connected", close() { this.connectionState = "closed"; channel.close(); } };
  pilot.channel = channel;
  pilot.peer = peer;
  pilot.handlePeerState(peer);
  peer.connectionState = "disconnected";
  pilot.handlePeerState(peer);
  assert.equal(channel.readyState, "open");
  peer.connectionState = "connected";
  pilot.handlePeerState(peer);
  await delay(40);
  assert.equal(pilot.channel, channel);
  assert.equal(channel.readyState, "open");
  assert.equal(helperAttempts, 0, "same-peer reconnect does not start a second signaling attempt");
  pilot.destroy();
});
