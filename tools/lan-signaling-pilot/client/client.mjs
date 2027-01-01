const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8", { fatal: true });
const KEY_INFO = Object.freeze({
  offer: "photo-vault-lan-v1 offer",
  answer: "photo-vault-lan-v1 answer"
});
const FIXTURE = textEncoder.encode("synthetic-lan-probe-v1");
const HELPER_PATH = "/relay";
const EVENT_TIMEOUT_MS = 15000;

export function encodeBase64Url(bytes) {
  const input = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let binary = "";
  for (let offset = 0; offset < input.length; offset += 0x8000) {
    binary += String.fromCharCode(...input.subarray(offset, offset + 0x8000));
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

export function decodeBase64Url(value, expectedLength) {
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]+$/.test(value) || value.length % 4 === 1) {
    throw new Error("Invalid base64url value");
  }
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const binary = atob(normalized + "=".repeat((4 - normalized.length % 4) % 4));
  const bytes = Uint8Array.from(binary, character => character.charCodeAt(0));
  if (encodeBase64Url(bytes) !== value || (expectedLength !== undefined && bytes.length !== expectedLength)) {
    throw new Error("Invalid base64url length or encoding");
  }
  return bytes;
}

export function parsePairing(hostValue, portValue, keyValue) {
  const host = String(hostValue ?? "").trim().toLowerCase();
  const portText = String(portValue ?? "").trim();
  if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local$/.test(host)) {
    throw new Error("Enter a one-label .local hostname");
  }
  if (!/^\d{1,5}$/.test(portText)) throw new Error("Enter a valid port");
  const port = Number(portText);
  if (!Number.isInteger(port) || port <= 80 || port > 65535) throw new Error("Enter a port above 80");
  const secret = decodeBase64Url(String(keyValue ?? "").trim(), 32);
  const origin = new URL(`http://${host}:${port}`).origin;
  return { origin, secret };
}

export async function deriveDirectionalKey(secretBytes, type, usages, cryptoApi = globalThis.crypto) {
  if (!(secretBytes instanceof Uint8Array) || secretBytes.byteLength !== 32) {
    throw new Error("Pairing key must contain 32 bytes");
  }
  const info = KEY_INFO[type];
  if (!info || !Array.isArray(usages) || usages.length === 0) throw new Error("Invalid key derivation request");
  const material = await cryptoApi.subtle.importKey("raw", secretBytes, "HKDF", false, ["deriveKey"]);
  return cryptoApi.subtle.deriveKey({
    name: "HKDF",
    hash: "SHA-256",
    salt: new Uint8Array(32),
    info: textEncoder.encode(info)
  }, material, { name: "AES-GCM", length: 256 }, false, usages);
}

export async function derivePilotKeys(secretBytes, cryptoApi = globalThis.crypto) {
  const [offerKey, answerKey] = await Promise.all([
    deriveDirectionalKey(secretBytes, "offer", ["encrypt"], cryptoApi),
    deriveDirectionalKey(secretBytes, "answer", ["decrypt"], cryptoApi)
  ]);
  return { offerKey, answerKey };
}

export async function encryptEnvelope(value, key, type, cryptoApi = globalThis.crypto) {
  const info = KEY_INFO[type];
  if (!info) throw new Error("Invalid envelope type");
  const iv = cryptoApi.getRandomValues(new Uint8Array(12));
  const plaintext = typeof value === "string" ? textEncoder.encode(value) : textEncoder.encode(JSON.stringify(value));
  const ciphertext = new Uint8Array(await cryptoApi.subtle.encrypt({
    name: "AES-GCM",
    iv,
    additionalData: textEncoder.encode(info),
    tagLength: 128
  }, key, plaintext));
  return { iv: encodeBase64Url(iv), ciphertext: encodeBase64Url(ciphertext) };
}

export async function decryptEnvelope(packet, key, type, cryptoApi = globalThis.crypto) {
  const info = KEY_INFO[type];
  if (!info || !packet || typeof packet !== "object" || Array.isArray(packet) ||
      Object.keys(packet).length !== 2 || typeof packet.iv !== "string" || typeof packet.ciphertext !== "string") {
    throw new Error("Invalid encrypted envelope");
  }
  const iv = decodeBase64Url(packet.iv, 12);
  const ciphertext = decodeBase64Url(packet.ciphertext);
  if (ciphertext.byteLength < 16) throw new Error("Invalid encrypted envelope");
  const plaintext = await cryptoApi.subtle.decrypt({
    name: "AES-GCM",
    iv,
    additionalData: textEncoder.encode(info),
    tagLength: 128
  }, key, ciphertext);
  return textDecoder.decode(plaintext);
}

export class PairingStore {
  constructor(indexedDb = globalThis.indexedDB) {
    this.indexedDb = indexedDb;
    this.databasePromise = null;
  }

  open() {
    if (this.databasePromise) return this.databasePromise;
    this.databasePromise = new Promise((resolve, reject) => {
      const request = this.indexedDb.open("home-photo-vault-lan-pilot", 1);
      request.onupgradeneeded = () => {
        const database = request.result;
        if (!database.objectStoreNames.contains("pairing")) database.createObjectStore("pairing");
      };
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error ?? new Error("Pairing storage failed"));
      request.onblocked = () => reject(new Error("Pairing storage is busy"));
    });
    return this.databasePromise;
  }

  async get() {
    const database = await this.open();
    return new Promise((resolve, reject) => {
      const request = database.transaction("pairing", "readonly").objectStore("pairing").get("active");
      request.onsuccess = () => resolve(request.result ?? null);
      request.onerror = () => reject(request.error ?? new Error("Pairing storage failed"));
    });
  }

  async set(value) {
    const database = await this.open();
    return new Promise((resolve, reject) => {
      const transaction = database.transaction("pairing", "readwrite");
      transaction.objectStore("pairing").put(value, "active");
      transaction.oncomplete = () => resolve();
      transaction.onerror = () => reject(transaction.error ?? new Error("Pairing storage failed"));
      transaction.onabort = () => reject(transaction.error ?? new Error("Pairing storage failed"));
    });
  }

  async clear() {
    const database = await this.open();
    return new Promise((resolve, reject) => {
      const transaction = database.transaction("pairing", "readwrite");
      transaction.objectStore("pairing").delete("active");
      transaction.oncomplete = () => resolve();
      transaction.onerror = () => reject(transaction.error ?? new Error("Pairing storage failed"));
      transaction.onabort = () => reject(transaction.error ?? new Error("Pairing storage failed"));
    });
  }
}

function waitFor(target, eventName, accept = () => true, timeoutMs = EVENT_TIMEOUT_MS, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Error("Attempt cancelled"));
      return;
    }
    const timer = setTimeout(() => finish(new Error("Timed out")), timeoutMs);
    signal?.addEventListener("abort", abort, { once: true });
    function finish(error, value) {
      clearTimeout(timer);
      target.removeEventListener(eventName, receive);
      signal?.removeEventListener("abort", abort);
      if (error) reject(error);
      else resolve(value);
    }
    function abort() { finish(new Error("Attempt cancelled")); }
    function receive(event) {
      try {
        if (accept(event)) finish(null, event);
      } catch (error) {
        finish(error);
      }
    }
    target.addEventListener(eventName, receive);
  });
}

function isUuidV4(value) {
  return typeof value === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

function bytesFromMessage(data) {
  if (data instanceof ArrayBuffer) return new Uint8Array(data);
  if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
  return null;
}

export class SignalingPilot {
  constructor({ window, document, navigator, cryptoApi = globalThis.crypto, store, onState = () => {}, disconnectGraceMs = 10000,
    rtcFactory = configuration => new RTCPeerConnection(configuration) }) {
    this.window = window;
    this.document = document;
    this.navigator = navigator;
    this.cryptoApi = cryptoApi;
    this.store = store;
    this.onState = onState;
    this.pairing = null;
    this.peer = null;
    this.channel = null;
    this.activeAttempt = null;
    this.resumeTimer = null;
    this.disconnectTimer = null;
    this.disconnectGraceMs = disconnectGraceMs;
    this.rtcFactory = rtcFactory;
    this.attemptContext = null;
    this.generation = 0;
    this.probePassed = false;
    this.resumeAttemptAvailable = true;
    this.recoveryUsed = false;
    this.suppressForegroundRetry = false;
    this.suspended = false;
    this.wasHidden = document.visibilityState === "hidden";
    this.wasOffline = navigator.onLine === false;
    this.state = "unpaired";
    this.closedByUser = false;
    this.boundVisibility = () => this.handleVisibility();
    this.boundOnline = () => this.handleOnline();
    this.boundOffline = () => this.handleOffline();
    this.boundPageHide = event => {
      if (event.persisted) this.suspend();
      else this.destroy();
    };
    this.boundPageShow = event => {
      if (event.persisted) this.restore();
    };
    document.addEventListener("visibilitychange", this.boundVisibility);
    window.addEventListener("online", this.boundOnline);
    window.addEventListener("offline", this.boundOffline);
    window.addEventListener("pagehide", this.boundPageHide);
    window.addEventListener("pageshow", this.boundPageShow);
  }

  setState(state) {
    this.state = state;
    this.onState(state);
  }

  async initialize() {
    let stored;
    try {
      stored = await this.store.get();
    } catch {
      this.setState("storage-error");
      return;
    }
    if (!stored || !stored.origin || !stored.offerKey || !stored.answerKey) {
      this.setState("unpaired");
      return;
    }
    this.pairing = stored;
    this.setState("paired");
    this.startAutomatic("startup");
  }

  async savePairing(pairing) {
    await this.stopConnection();
    await this.store.set(pairing);
    this.pairing = pairing;
    this.resumeAttemptAvailable = true;
    this.recoveryUsed = false;
    this.suppressForegroundRetry = false;
    this.setState("paired");
    this.startAutomatic("startup");
  }

  async clearPairing() {
    await this.stopConnection();
    this.pairing = null;
    await this.store.clear();
    this.setState("unpaired");
  }

  relayUrl() {
    return new URL(HELPER_PATH, this.pairing.origin).href;
  }

  startAutomatic(reason) {
    if (this.suspended || !this.pairing || this.activeAttempt || this.peer) return this.activeAttempt ?? Promise.resolve();
    if (reason === "resume") {
      if (!this.resumeAttemptAvailable) return Promise.resolve();
      this.resumeAttemptAvailable = false;
    }
    const helper = this.window.open(this.relayUrl(), "home-photo-vault-lan-relay");
    if (!helper) {
      this.setState("needs-click");
      return Promise.resolve();
    }
    this.closedByUser = false;
    return this.beginAttempt(helper, reason);
  }

  startFromClick() {
    if (!this.pairing || this.activeAttempt) return this.activeAttempt ?? Promise.resolve();
    this.resumeAttemptAvailable = true;
    this.recoveryUsed = false;
    this.suppressForegroundRetry = false;
    const helper = this.window.open(this.relayUrl(), "home-photo-vault-lan-relay");
    if (!helper) {
      this.setState("needs-click");
      return Promise.resolve();
    }
    this.closedByUser = false;
    return this.beginAttempt(helper, "manual");
  }

  beginAttempt(helper, reason) {
    if (this.activeAttempt) {
      if (!helper.closed) helper.close();
      return this.activeAttempt;
    }
    const context = { helper, controller: new AbortController(), generation: ++this.generation, closedByUser: false };
    this.attemptContext = context;
    this.probePassed = false;
    this.setState("signaling");
    const attempt = this.performAttempt(context, reason);
    this.activeAttempt = attempt.finally(() => {
      if (this.activeAttempt === wrapped) {
        this.activeAttempt = null;
        if (this.attemptContext === context) this.attemptContext = null;
      }
    });
    const wrapped = this.activeAttempt;
    return wrapped;
  }

  async performAttempt(context, reason) {
    const { helper, controller } = context;
    const signal = controller.signal;
    let peer = null;
    let channel = null;
    const closeCheck = setInterval(() => {
      if (helper.closed) {
        context.closedByUser = true;
        controller.abort();
      }
    }, 200);
    try {
      const readyEvent = await waitFor(this.window, "message", event => {
        if (event.origin !== this.pairing.origin || event.source !== helper) return false;
        return event.data?.kind === "ready" || event.data?.kind === "answer";
      }, EVENT_TIMEOUT_MS, signal);
      if (readyEvent.data?.kind === "answer") {
        if (readyEvent.data.error !== true) throw new Error("Unexpected early relay response");
        throw new Error("Relay rejected signaling");
      }
      const challenge = readyEvent.data.challenge;
      decodeBase64Url(challenge, 32);

      peer = this.rtcFactory({ iceServers: [] });
      this.peer = peer;
      channel = peer.createDataChannel("probe");
      this.channel = channel;
      channel.binaryType = "arraybuffer";
      peer.addEventListener("connectionstatechange", () => this.handlePeerState(peer));

      const session = this.cryptoApi.randomUUID();
      if (!isUuidV4(session)) throw new Error("Invalid session id");
      await peer.setLocalDescription(await peer.createOffer());
      if (peer.iceGatheringState !== "complete") {
        await waitFor(peer, "icegatheringstatechange", () => peer.iceGatheringState === "complete", EVENT_TIMEOUT_MS, signal);
      }
      if (typeof peer.localDescription?.sdp !== "string") throw new Error("Missing local session description");
      const offer = { version: 1, type: "offer", session, challenge, sdp: peer.localDescription.sdp };
      const envelope = await encryptEnvelope(offer, this.pairing.offerKey, "offer", this.cryptoApi);
      const answerPromise = waitFor(this.window, "message", event =>
        event.origin === this.pairing.origin && event.source === helper && event.data?.kind === "answer", EVENT_TIMEOUT_MS, signal);
      helper.postMessage({ kind: "offer", envelope }, this.pairing.origin);
      const answerEvent = await answerPromise;
      // The bridge closes its helper after posting the answer. Stop treating that
      // expected close as user dismissal before decryption can yield to a timer.
      clearInterval(closeCheck);
      const message = answerEvent.data;
      if (Object.prototype.hasOwnProperty.call(message, "error")) {
        if (message.error !== true) throw new Error("Invalid relay response");
        throw new Error("Relay rejected signaling");
      }
      const answerText = await decryptEnvelope(message.envelope, this.pairing.answerKey, "answer", this.cryptoApi);
      const answer = JSON.parse(answerText);
      if (!answer || answer.version !== 1 || answer.type !== "answer" || answer.session !== session ||
          answer.challenge !== challenge || typeof answer.sdp !== "string") {
        throw new Error("Answer did not match this probe");
      }

      if (!helper.closed) helper.close();
      clearInterval(closeCheck);
      await peer.setRemoteDescription({ type: "answer", sdp: answer.sdp });
      this.setState("connecting");
      if (channel.readyState !== "open") {
        await waitFor(channel, "open", () => channel.readyState === "open", EVENT_TIMEOUT_MS, signal);
      }
      this.setState("transferring");
      const received = waitFor(channel, "message", () => true, EVENT_TIMEOUT_MS, signal);
      channel.send(FIXTURE.slice().buffer);
      const response = await received;
      const bytes = bytesFromMessage(response.data);
      if (!bytes || bytes.byteLength !== FIXTURE.byteLength || bytes.some((byte, index) => byte !== FIXTURE[index])) {
        throw new Error("Synthetic response did not match");
      }
      this.probePassed = true;
      this.setState("passed");
      return true;
    } catch {
      if (context.generation !== this.generation) return false;
      if (context.closedByUser) this.suppressForegroundRetry = true;
      if (peer && this.peer === peer) this.disposePeer(peer);
      this.setState("needs-click");
      return false;
    } finally {
      clearInterval(closeCheck);
      if (!helper.closed) helper.close();
      if (peer && this.peer !== peer) peer.close();
      if (channel && this.channel !== channel) channel.close();
    }
  }

  handlePeerState(peer) {
    if (this.peer !== peer) return;
    if (peer.connectionState !== "disconnected") this.clearDisconnectGrace(peer);
    if (peer.connectionState === "connected") {
      this.setState(this.probePassed ? "passed" : "connected");
      return;
    }
    if (peer.connectionState === "disconnected") {
      this.setState("recovering");
      this.startDisconnectGrace(peer);
      return;
    }
    if (peer.connectionState !== "failed" && peer.connectionState !== "closed") return;
    this.handlePeerFailure(peer);
  }

  startDisconnectGrace(peer) {
    if (this.disconnectTimer?.peer === peer) return;
    this.clearDisconnectGrace();
    const timer = setTimeout(() => {
      if (this.disconnectTimer?.peer !== peer) return;
      this.disconnectTimer = null;
      if (this.peer === peer && peer.connectionState === "disconnected") this.handlePeerFailure(peer);
    }, this.disconnectGraceMs);
    this.disconnectTimer = { peer, timer };
  }

  clearDisconnectGrace(peer = null) {
    if (!this.disconnectTimer || (peer && this.disconnectTimer.peer !== peer)) return;
    clearTimeout(this.disconnectTimer.timer);
    this.disconnectTimer = null;
  }

  handlePeerFailure(peer) {
    if (this.peer !== peer) return;
    this.clearDisconnectGrace(peer);
    this.disposePeer(peer);
    if (!this.recoveryUsed) {
      this.recoveryUsed = true;
      const recover = () => {
        if (!this.pairing || this.peer || this.activeAttempt) return;
        this.setState("recovering");
        this.startAutomatic("recovery");
      };
      if (this.activeAttempt) {
        const currentAttempt = this.activeAttempt;
        this.attemptContext?.controller.abort();
        void currentAttempt.finally(recover);
      } else {
        recover();
      }
    } else {
      this.setState("needs-click");
    }
  }

  disposePeer(peer) {
    if (this.peer !== peer) return;
    this.clearDisconnectGrace(peer);
    this.peer = null;
    this.channel = null;
    peer.close();
  }

  handleOffline() {
    this.wasOffline = true;
  }

  handleOnline() {
    if (!this.wasOffline) return;
    this.wasOffline = false;
    this.queueResume("network");
  }

  handleVisibility() {
    if (this.document.visibilityState === "hidden") {
      this.wasHidden = true;
      return;
    }
    if (!this.wasHidden) return;
    this.wasHidden = false;
    if (!this.suppressForegroundRetry) this.queueResume("foreground");
  }

  queueResume(reason) {
    if (this.suspended || !this.pairing || this.peer || this.activeAttempt || this.resumeTimer) return;
    this.resumeTimer = setTimeout(() => {
      this.resumeTimer = null;
      if (reason === "foreground" && this.suppressForegroundRetry) return;
      if (this.pairing && !this.peer && !this.activeAttempt) this.startAutomatic("resume", reason);
    }, 250);
  }

  async stopConnection() {
    if (this.resumeTimer) clearTimeout(this.resumeTimer);
    this.resumeTimer = null;
    this.clearDisconnectGrace();
    this.generation += 1;
    if (this.attemptContext) {
      this.attemptContext.controller.abort();
      if (!this.attemptContext.helper.closed) this.attemptContext.helper.close();
      this.attemptContext = null;
    }
    if (this.peer) this.disposePeer(this.peer);
    this.channel = null;
    this.activeAttempt = null;
  }

  suspend() {
    this.suspended = true;
    void this.stopConnection();
    this.probePassed = false;
    if (this.pairing) this.setState("recovering");
  }

  restore() {
    if (!this.suspended) return;
    this.suspended = false;
    this.wasHidden = this.document.visibilityState === "hidden";
    this.wasOffline = this.navigator.onLine === false;
    this.resumeAttemptAvailable = true;
    this.recoveryUsed = false;
    this.suppressForegroundRetry = false;
    if (this.pairing) this.startAutomatic("startup");
  }

  destroy() {
    this.suspended = true;
    this.document.removeEventListener("visibilitychange", this.boundVisibility);
    this.window.removeEventListener("online", this.boundOnline);
    this.window.removeEventListener("offline", this.boundOffline);
    this.window.removeEventListener("pagehide", this.boundPageHide);
    this.window.removeEventListener("pageshow", this.boundPageShow);
    void this.stopConnection();
  }
}

function stateText(state) {
  return ({
    unpaired: "Pair this browser to begin the synthetic LAN probe.",
    paired: "Pairing saved. Trying the Mac relay once…",
    "storage-error": "Browser storage is unavailable. Pairing was not saved.",
    signaling: "Opening the Mac relay and exchanging encrypted signaling…",
    connecting: "Encrypted answer accepted. Establishing the direct WebRTC channel…",
    connected: "Direct WebRTC channel connected. Waiting for the fixed synthetic probe…",
    transferring: "Sending the fixed synthetic probe over the direct channel…",
    passed: "Passed: encrypted signaling and the 22-byte synthetic probe completed.",
    recovering: "The direct channel is recovering. Waiting for WebRTC to reconnect…",
    "needs-click": "The automatic attempt did not complete. Use the button to open the relay with Safari activation."
  })[state] ?? "Probe state unavailable.";
}

async function boot() {
  const form = document.querySelector("#pairing-form");
  const host = document.querySelector("#relay-host");
  const port = document.querySelector("#relay-port");
  const key = document.querySelector("#shared-key");
  const status = document.querySelector("#status");
  const connect = document.querySelector("#connect");
  const clear = document.querySelector("#clear-pairing");
  const store = new PairingStore();
  const pilot = new SignalingPilot({ window, document, navigator, store, onState: state => {
    status.textContent = stateText(state);
    connect.hidden = state !== "needs-click";
    connect.disabled = state === "signaling" || state === "connecting" || state === "transferring";
    clear.hidden = state === "unpaired" || state === "storage-error";
  }});

  form.addEventListener("submit", async event => {
    event.preventDefault();
    const button = form.querySelector("button[type=submit]");
    button.disabled = true;
    let parsed;
    try {
      if (!globalThis.isSecureContext || !globalThis.crypto?.subtle) throw new Error("Secure browser context required");
    const submittedKey = key.value;
      key.value = "";
      try {
        parsed = parsePairing(host.value, port.value, submittedKey);
      } catch {
        status.textContent = "Check the one-label .local hostname, port above 80, and unpadded 32-byte key.";
        return;
      }
      let keys;
      try {
        keys = await derivePilotKeys(parsed.secret);
      } catch {
        status.textContent = "This browser could not derive the encrypted pairing keys.";
        return;
      }
      try {
        await pilot.savePairing({ origin: parsed.origin, ...keys });
      } catch {
        status.textContent = "Browser storage could not save the pairing.";
      }
    } catch {
      status.textContent = "Pairing was not saved. Check browser security and storage settings.";
    } finally {
      parsed?.secret.fill(0);
      button.disabled = false;
    }
  });
  connect.addEventListener("click", () => {
    // Keep window.open in the synchronous user-activation turn.
    void pilot.startFromClick();
  });
  clear.addEventListener("click", async () => {
    clear.disabled = true;
    try {
      await pilot.clearPairing();
      key.value = "";
    } catch {
      status.textContent = "Pairing could not be cleared from browser storage.";
    } finally {
      clear.disabled = false;
    }
  });
  if (globalThis.isSecureContext && "serviceWorker" in navigator) {
    navigator.serviceWorker.register("./sw.js").catch(() => {});
  }
  await pilot.initialize();
}

if (typeof document !== "undefined" && typeof window !== "undefined") void boot();
