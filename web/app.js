import {
  CHUNK_SIZE,
  MAX_FILE_SIZE,
  UploadClientError,
  encodeBase64Url,
  fingerprintPublicKey,
  getNextUploadAction,
  hashFile,
  isAccessOwnerId,
  isDigest,
  isUuid,
  requestAccessApiJson,
  readApiJsonResponse,
  requestApiJson,
  validateFileSize,
  validateSession,
  validateUploadStatus,
  verifyReceipt,
} from "./upload-core.js";
import pilotFixtureDataUrl from "../test/fixtures/photo-import-probe.png?inline";
import {
  accessApiPathFromLocalPath,
  accessLoginUrl,
  accessQueueDatabaseName,
  getTransportMode,
  isAllowedTaskForTransport,
  isPilotFixtureManifest,
  PILOT_FIXTURE_SHA256,
  PILOT_FIXTURE_SIZE,
} from "./access-config.js";
import { LanApiTransport, PairingStore, SignalingPilot, derivePilotKeys, parsePairing } from "../tools/lan-signaling-pilot/client/client.mjs";

const pairingForm = document.querySelector("#pairing-form");
const tokenInput = document.querySelector("#mock-token");
const tokenLabel = document.querySelector("#local-token-label");
const pinInput = document.querySelector("#key-pin");
const connectButton = document.querySelector("#connect");
const accessLoginLink = document.querySelector("#access-login");
const pairingHelp = document.querySelector("#pairing-help");
const connectionStatus = document.querySelector("#connection-status");
const filePicker = document.querySelector("#file-picker");
const directoryPicker = document.querySelector("#directory-picker");
const scanDirectoryButton = document.querySelector("#scan-directory");
const localSelectionActions = document.querySelector("#local-selection-actions");
const directoryHelp = document.querySelector("#directory-help");
const pilotFixtureButton = document.querySelector("#pilot-fixture-upload");
const selectionTitle = document.querySelector("#selection-title");
const selectionHelp = document.querySelector("#selection-help");
const selectionStatus = document.querySelector("#selection-status");
const queueElement = document.querySelector("#upload-queue");
const queueCount = document.querySelector("#queue-count");
const emptyQueue = document.querySelector("#empty-queue");
const offlineStatus = document.querySelector("#offline-status");
const lanHost = document.querySelector("#lan-host");
const lanPort = document.querySelector("#lan-port");
const lanKey = document.querySelector("#lan-key");
const lanConnect = document.querySelector("#lan-connect");
const lanRetry = document.querySelector("#lan-retry");

const accessConfiguration = __VAULT_ACCESS_CONFIG__;
const transportMode = getTransportMode(accessConfiguration, window.location.origin, __VAULT_TRANSPORT_MODE__);
const tasks = [];
const filesByTask = new Map();
let taskStore = null;
let authToken = null;
let sessionContext = null;
let pilotFixtureBlob = null;
let queueRunning = false;
let queueRequested = false;
let requestedReselectTaskId = null;
let nextTaskNumber = 1;
let lanPilot = null;
let lanSessionCheck = null;
let lanSessionGeneration = 0;
const lanApi = new LanApiTransport();

const STATES = new Set([
  "selected",
  "waiting-credentials",
  "needs-file",
  "ready",
  "uploading",
  "pending-receipt",
  "verified",
  "failed-integrity",
  "error",
]);

class TaskStore {
  static open(databaseName = "home-photo-vault-upload-queue") {
    if (!globalThis.indexedDB) {
      return Promise.reject(new Error("IndexedDB is unavailable."));
    }
    return new Promise((resolve, reject) => {
      const request = indexedDB.open(databaseName, 1);
      request.onupgradeneeded = () => {
        if (!request.result.objectStoreNames.contains("tasks")) {
          request.result.createObjectStore("tasks", { keyPath: "taskId" });
        }
      };
      request.onsuccess = () => resolve(new TaskStore(request.result));
      request.onerror = () => reject(request.error ?? new Error("Could not open the task queue."));
      request.onblocked = () => reject(new Error("The task queue is blocked by another app tab."));
    });
  }

  constructor(database) {
    this.database = database;
  }

  list() {
    return new Promise((resolve, reject) => {
      const transaction = this.database.transaction("tasks", "readonly");
      const request = transaction.objectStore("tasks").getAll();
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error ?? new Error("Could not read the task queue."));
    });
  }

  save(task) {
    return new Promise((resolve, reject) => {
      const transaction = this.database.transaction("tasks", "readwrite");
      transaction.objectStore("tasks").put(persistableTask(task));
      transaction.oncomplete = () => resolve();
      transaction.onerror = () => reject(transaction.error ?? new Error("Could not save the task queue."));
      transaction.onabort = () => reject(transaction.error ?? new Error("Could not save the task queue."));
    });
  }
}

function persistableTask(task) {
  return {
    taskId: task.taskId,
    requestId: task.requestId,
    uploadId: task.uploadId,
    sha256: task.sha256,
    size: task.size,
    receiverScope: task.receiverScope ?? null,
    chunkSize: task.chunkSize,
    received: [...task.received],
    state: task.state,
    createdAt: task.createdAt,
    updatedAt: task.updatedAt,
  };
}

function isStoredTask(value) {
  return value !== null && typeof value === "object" &&
    isUuid(value.taskId) && isUuid(value.requestId) &&
    (value.uploadId === null || isUuid(value.uploadId)) &&
    isDigest(value.sha256) && Number.isSafeInteger(value.size) &&
    value.size > 0 && value.size <= MAX_FILE_SIZE && value.chunkSize === CHUNK_SIZE &&
    (value.receiverScope == null || (typeof value.receiverScope === "string" && value.receiverScope.length <= 256)) &&
    Array.isArray(value.received) && STATES.has(value.state) &&
    Number.isSafeInteger(value.createdAt) && Number.isSafeInteger(value.updatedAt);
}

async function initialize() {
  configureTransportUi();
  if (transportMode === "lan") initializeLanPilot();
  if (transportMode === "unavailable") {
    renderQueue();
    initializeOfflineShell();
    return;
  }

  try {
    const databaseName = transportMode === "access"
      ? accessQueueDatabaseName(accessConfiguration.apiOrigin)
      : transportMode === "lan" ? "home-photo-vault-upload-queue-lan"
      : "home-photo-vault-upload-queue";
    taskStore = await TaskStore.open(databaseName);
    const savedTasks = await taskStore.list();
    for (const savedTask of savedTasks) {
      if (!isStoredTask(savedTask)) continue;
      if (transportMode === "access" && !isPilotFixtureManifest(savedTask.sha256, savedTask.size)) continue;
      const task = { ...savedTask, received: [...savedTask.received] };
      task.recheckRequired = task.state === "verified";
      if (task.recheckRequired) task.state = "waiting-credentials";
      tasks.push(task);
    }
    tasks.sort((left, right) => left.createdAt - right.createdAt);
    nextTaskNumber = tasks.length + 1;
    renderQueue();
  } catch {
    setConnectionStatus(
      "error",
      "The local task queue is unavailable. Uploads are paused so resume metadata can be saved safely.",
    );
    pairingForm.querySelectorAll("input, button").forEach((element) => {
      element.disabled = true;
    });
    filePicker.disabled = true;
    directoryPicker.disabled = true;
    scanDirectoryButton.disabled = true;
    pilotFixtureButton.disabled = true;
    selectionStatus.textContent = "The local task queue is unavailable; no files can be queued.";
  }

  pilotFixtureButton.disabled = transportMode !== "access" || !taskStore;
  initializeOfflineShell();
  configureDirectoryPicker();
  if (isConnected()) void drainQueue();
}

function initializeLanPilot() {
  const store = new PairingStore(globalThis.indexedDB, "home-photo-vault-lan-upload-pairing");
  lanPilot = new SignalingPilot({
    window, document, navigator, store, probe: false, onChannel: channel => {
      lanApi.attach(channel);
      void checkLanSession();
    },
    onState: state => {
      if (lanPilot?.pairing) {
        const relay = new URL(lanPilot.pairing.origin);
        lanHost.value = relay.hostname;
        lanPort.value = relay.port;
        pinInput.value = lanPilot.pairing.pin ?? "";
      }
      const messages = {
        unpaired: "Enter the Mac pairing details and signing-key pin.",
        paired: "Pairing saved. Opening the Mac relay…",
        signaling: "Opening the Mac relay and exchanging encrypted signaling…",
        connecting: "Encrypted answer accepted. Establishing the direct upload channel…",
        connected: "Direct encrypted LAN upload channel connected.",
        recovering: "LAN channel is recovering. Waiting to reconnect…",
        "needs-click": "Automatic connection did not complete. Tap Connect to Mac once.",
        "storage-error": "Browser storage is unavailable. Pairing was not saved."
      };
      if (state !== "connected") {
        lanSessionGeneration += 1;
        if (state !== "recovering" || lanApi.channel?.readyState !== "open") sessionContext = null;
        setConnectionStatus(state === "needs-click" ? "error" : "connecting", messages[state] ?? "LAN connection unavailable.");
      } else if (lanApi.channel?.readyState === "open") {
        if (sessionContext?.channel === lanApi.channel && sessionContext.pairing === lanPilot?.pairing) {
          setConnectionStatus("connected", "Connected over the direct LAN channel. The receiver signing key matches the operator pin.");
          void drainQueue();
        } else {
          void checkLanSession();
        }
      }
      lanRetry.hidden = state !== "needs-click";
      lanRetry.disabled = state !== "needs-click";
    },
  });
  void lanPilot.initialize();
}

async function checkLanSession() {
  const channel = lanApi.channel;
  const pairing = lanPilot?.pairing;
  const generation = lanSessionGeneration;
  if (!channel || !pairing?.pin) return;
  if (sessionContext?.channel === channel && sessionContext.pairing === pairing && channel.readyState === "open") return;
  if (lanSessionCheck?.channel === channel && lanSessionCheck.pairing === pairing && lanSessionCheck.generation === generation) return lanSessionCheck.promise;
  const promise = validateLanSession(channel, pairing, generation);
  lanSessionCheck = { channel, pairing, generation, promise };
  try {
    await promise;
  } finally {
    if (lanSessionCheck?.promise === promise) lanSessionCheck = null;
  }
}

async function validateLanSession(channel, pairing, generation) {
  try {
    const session = validateSession(await readApiJsonResponse(await lanApi.request("GET", "/session", null, channel)), ownerId =>
      typeof ownerId === "string" && /^lan-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(ownerId));
    if (channel !== lanApi.channel || channel?.readyState !== "open" || pairing !== lanPilot.pairing || generation !== lanSessionGeneration) return;
    const fingerprint = await fingerprintPublicKey(session.rawPublicKey);
    const expectedPin = pairing.pin;
    if (channel !== lanApi.channel || channel?.readyState !== "open" || pairing !== lanPilot.pairing || generation !== lanSessionGeneration) return;
    if (!/^[a-f0-9]{64}$/.test(expectedPin) || fingerprint !== expectedPin) {
      sessionContext = null;
      setConnectionStatus("error", fingerprint === expectedPin
        ? "Enter the signing-key pin before connecting."
        : `Key pin mismatch. The receiver reports SHA-256 fingerprint ${fingerprint}. Check it with the Mac operator.`, fingerprint);
      return;
    }
    const signingKey = await crypto.subtle.importKey("raw", session.rawPublicKey, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    if (channel !== lanApi.channel || channel?.readyState !== "open" || pairing !== lanPilot.pairing || generation !== lanSessionGeneration) return;
    sessionContext = { ownerId: session.ownerId, signingKey, scope: `${pairing.origin}|${expectedPin}`, channel, pairing };
    setConnectionStatus("connected", "Connected over the direct LAN channel. The receiver signing key matches the operator pin.", fingerprint);
    renderQueue();
    await drainQueue();
  } catch (error) {
    if (channel !== lanApi.channel || pairing !== lanPilot?.pairing || generation !== lanSessionGeneration) return;
    sessionContext = null;
    setConnectionStatus("error", friendlyError(error));
    renderQueue();
  }
}

function configureTransportUi() {
  const accessMode = transportMode === "access";
  const localMode = transportMode === "local";
  const lanMode = transportMode === "lan";
  tokenLabel.hidden = accessMode || !localMode;
  tokenInput.hidden = accessMode || !localMode;
  tokenInput.disabled = !localMode;
  tokenInput.required = localMode;
  for (const element of [lanHost, lanPort, lanKey, document.querySelector("#lan-host-label"), document.querySelector("#lan-port-label"), document.querySelector("#lan-key-label")]) {
    element.hidden = !lanMode;
    element.disabled = !lanMode;
  }
  lanConnect.hidden = !lanMode;
  lanConnect.disabled = !lanMode;
  connectButton.hidden = lanMode;
  lanRetry.hidden = true;
  accessLoginLink.hidden = !accessMode;
  if (accessMode) {
    accessLoginLink.href = accessLoginUrl(accessConfiguration.apiOrigin);
    pairingHelp.textContent = "Sign in through the Mac receiver, then enter the operator-provided SHA-256 fingerprint for its signing key. The session cookie and pin are not saved by this app.";
    tokenLabel.remove();
    tokenInput.remove();
    localSelectionActions.remove();
    directoryHelp.remove();
    selectionTitle.textContent = "Send the synthetic pilot fixture";
    selectionHelp.textContent = "Access mode can only send the bundled 475-byte synthetic photo probe. Personal file and folder selection are unavailable in this build.";
    pilotFixtureButton.hidden = false;
    pilotFixtureButton.disabled = true;
  } else if (localMode) {
    pairingHelp.textContent = "Enter the temporary local token and the operator-provided SHA-256 fingerprint for the Mac signing key. Neither value is saved.";
    localSelectionActions.hidden = false;
    directoryHelp.hidden = false;
    selectionTitle.textContent = "Choose files or scan a folder";
    selectionHelp.textContent = "Files are read in bounded slices. After a reload, select the same files again to resume; the app checks each full digest and size before sending missing chunks.";
    pilotFixtureButton.hidden = true;
    pilotFixtureButton.disabled = true;
  } else if (lanMode) {
    tokenLabel.hidden = true;
    tokenInput.hidden = true;
    tokenInput.required = false;
    localSelectionActions.hidden = false;
    directoryHelp.hidden = false;
    pairingHelp.textContent = "Enter the Mac .local hostname, receiver port, pairing key, and pinned signing-key fingerprint. The pairing secret and pin stay in this browser.";
    selectionTitle.textContent = "Choose files or scan a folder";
    selectionHelp.textContent = "Selected originals move over the direct encrypted LAN data channel. If this page reloads, reselect the same file to resume.";
    pilotFixtureButton.hidden = true;
    pilotFixtureButton.disabled = true;
  } else {
    pairingHelp.textContent = "This app is available at the configured Access web origin or on canonical http://127.0.0.1 for local use.";
    localSelectionActions.hidden = true;
    directoryHelp.hidden = true;
    pilotFixtureButton.hidden = true;
    pilotFixtureButton.disabled = true;
    pairingForm.querySelectorAll("input, button").forEach((element) => {
      element.disabled = true;
    });
    setConnectionStatus("error", "This build cannot connect from this origin. Open the configured Access web origin or use http://127.0.0.1 for local development.");
  }
}

function configureDirectoryPicker() {
  if (transportMode !== "local" && transportMode !== "lan") {
    scanDirectoryButton.disabled = true;
    return;
  }
  const supported = "webkitdirectory" in directoryPicker;
  scanDirectoryButton.disabled = !supported || !taskStore;
  if (!supported) {
    scanDirectoryButton.textContent = "Folder scan unavailable";
  }
}

function initializeOfflineShell() {
  if (!offlineStatus) return;
  if (!window.isSecureContext) {
    offlineStatus.textContent = "Serve over HTTPS or localhost to enable offline support.";
    return;
  }
  if (!("serviceWorker" in navigator)) {
    offlineStatus.textContent = "Offline support is unavailable in this browser.";
    return;
  }

  navigator.serviceWorker
    .register(new URL(`${import.meta.env.BASE_URL}service-worker.js`, document.baseURI), {
      scope: import.meta.env.BASE_URL,
    })
    .then(() => {
      offlineStatus.textContent = "The app shell can be reopened offline after its first visit.";
    })
    .catch(() => {
      offlineStatus.textContent = "Offline support could not be initialized.";
    });
}

function setConnectionStatus(state, message, expectedPin = null) {
  connectionStatus.dataset.connectionState = state;
  if (expectedPin) {
    connectionStatus.dataset.expectedPin = expectedPin;
  } else {
    delete connectionStatus.dataset.expectedPin;
  }
  connectionStatus.textContent = message;
  connectionStatus.classList.toggle("status-error", state === "error");
  connectionStatus.classList.toggle("status-success", state === "connected");
}

function friendlyError(error) {
  if (error instanceof UploadClientError) {
    if (transportMode === "access" && (error.status === 401 || error.code === "NETWORK_ERROR")) {
      return "The Access session expired or the browser could not reach the receiver. Use Sign in to receiver, then reconnect.";
    }
    if (error.status === 401) return "The token was rejected. Enter the current local token and reconnect.";
    if (error.status === 403) return "The receiver rejected this browser origin.";
    if (error.status === 404) return "The receiver could not find this upload task.";
    if (error.status === 409) return "The receiver reports a conflict or missing chunk. This task remains unverified.";
    if (error.status === 413) return "The receiver rejected this file size.";
    if (error.status === 422) return "The receiver rejected the file digest or content.";
    if (error.status === 507) return "The receiver has insufficient storage space. This task remains unverified.";
    if (error.status !== null) return `The receiver returned HTTP ${error.status}. This task remains unverified.`;
    if (["CACHE_POLICY", "CONTENT_TYPE", "INVALID_JSON", "INVALID_UPLOAD_STATUS", "INVALID_RECEIPT"].includes(error.code)) {
      return "The receiver response did not match the upload contract. This task remains unverified.";
    }
    if (error.code === "SOURCE_CHANGED" || error.code === "SOURCE_UNAVAILABLE") {
      return "The selected source could not be read consistently. Select the same file again to resume.";
    }
    return "The request did not complete. This task remains unverified and can be resumed after reconnecting.";
  }
  return "The upload could not be completed. This task remains unverified.";
}

pairingForm.addEventListener("submit", async (event) => {
  event.preventDefault();
  if (transportMode === "lan") {
    const secretText = lanKey.value;
    lanKey.value = "";
    lanConnect.disabled = true;
    let pairingSecret = null;
    try {
      if (!globalThis.isSecureContext || !globalThis.crypto?.subtle) throw new Error("Secure browser context required");
      const parsed = parsePairing(lanHost.value, lanPort.value, secretText);
      pairingSecret = parsed.secret;
      const pin = pinInput.value.trim().toLowerCase();
      if (!/^[a-f0-9]{64}$/.test(pin)) throw new Error("Enter a valid signing-key pin");
      const keys = await derivePilotKeys(parsed.secret);
      await lanPilot.savePairing({ origin: parsed.origin, pin, ...keys });
      setConnectionStatus("connecting", "Pairing saved. Connecting to the Mac relay…");
    } catch {
      setConnectionStatus("error", "Check the .local hostname, port above 80, 32-byte pairing key, and 64-character signing-key pin.");
    } finally {
      pairingSecret?.fill(0);
      lanConnect.disabled = false;
    }
    return;
  }
  const accessMode = transportMode === "access";
  const token = accessMode ? null : tokenInput.value.trim();
  const pin = pinInput.value.trim().toLowerCase();
  tokenInput.value = "";
  authToken = null;
  sessionContext = null;
  if (!/^[a-f0-9]{64}$/.test(pin)) {
    setConnectionStatus("error", "Enter a 64-character hexadecimal SHA-256 fingerprint.");
    return;
  }
  if (!accessMode && token.length === 0) {
    setConnectionStatus("error", "Enter the temporary local token.");
    return;
  }

  connectButton.disabled = true;
  setConnectionStatus("connecting", accessMode
    ? "Checking the receiver Access session and signing-key fingerprint."
    : "Checking the local receiver and signing-key fingerprint.");
  renderQueue();
  try {
    const sessionResponse = await apiJson("/api/local-v1/session", token);
    const session = validateSession(sessionResponse, accessMode ? isAccessOwnerId : undefined);
    const fingerprint = await fingerprintPublicKey(session.rawPublicKey);
    if (fingerprint !== pin) {
      setConnectionStatus(
        "error",
        `Key pin mismatch. The receiver reports SHA-256 fingerprint ${fingerprint}. Check it with the Mac operator.`,
        fingerprint,
      );
      return;
    }
    const signingKey = await crypto.subtle.importKey(
      "raw",
      session.rawPublicKey,
      { name: "ECDSA", namedCurve: "P-256" },
      false,
      ["verify"],
    );
    authToken = token;
    sessionContext = { ownerId: session.ownerId, signingKey };
    setConnectionStatus("connected", accessMode
      ? "Connected through Cloudflare Access. The receiver signing key matches the operator pin."
      : "Connected. The receiver signing key matches the operator pin.", fingerprint);
    renderQueue();
    await drainQueue();
  } catch (error) {
    authToken = null;
    sessionContext = null;
    setConnectionStatus("error", friendlyError(error));
    renderQueue();
  } finally {
    connectButton.disabled = false;
  }
});

lanRetry.addEventListener("click", () => {
  if (transportMode === "lan") void lanPilot?.startFromClick();
});

pilotFixtureButton.addEventListener("click", () => {
  void handlePilotFixture();
});

async function handlePilotFixture() {
  if (transportMode !== "access" || !taskStore) return;
  pilotFixtureButton.disabled = true;
  selectionStatus.textContent = "Checking the bundled synthetic pilot fixture before queueing it.";
  try {
    const fixture = await getPilotFixtureBlob();
    let task = tasks.find((candidate) =>
      isPilotFixtureManifest(candidate.sha256, candidate.size) &&
      !["verified", "failed-integrity"].includes(candidate.state));
    if (!task) {
      task = createTask(PILOT_FIXTURE_SHA256, PILOT_FIXTURE_SIZE);
      tasks.push(task);
      await taskStore.save(task);
    }
    task.displayName = "Cloudflare Access pilot fixture";
    task.recheckRequired = false;
    task.progress = receivedProgress(task);
    filesByTask.set(task.taskId, fixture);
    await saveTaskState(task, isConnected() ? "ready" : "waiting-credentials");
    selectionStatus.textContent = "Synthetic pilot fixture queued. Only the bundled 475-byte probe can be sent in Access mode.";
    if (isConnected()) await drainQueue();
  } catch (error) {
    selectionStatus.textContent = friendlyError(error);
  } finally {
    pilotFixtureButton.disabled = false;
  }
}

async function getPilotFixtureBlob() {
  if (pilotFixtureBlob) return pilotFixtureBlob;
  const prefix = "data:image/png;base64,";
  if (typeof pilotFixtureDataUrl !== "string" || !pilotFixtureDataUrl.startsWith(prefix)) {
    throw new UploadClientError("PILOT_FIXTURE_INVALID");
  }
  let binary;
  try {
    binary = atob(pilotFixtureDataUrl.slice(prefix.length));
  } catch {
    throw new UploadClientError("PILOT_FIXTURE_INVALID");
  }
  const bytes = Uint8Array.from(binary, (character) => character.charCodeAt(0));
  const fixture = new Blob([bytes], { type: "image/png" });
  if (fixture.size !== PILOT_FIXTURE_SIZE || await hashFile(fixture) !== PILOT_FIXTURE_SHA256) {
    throw new UploadClientError("PILOT_FIXTURE_INVALID");
  }
  pilotFixtureBlob = fixture;
  return fixture;
}

filePicker.addEventListener("change", () => {
  const files = Array.from(filePicker.files ?? []);
  const taskId = requestedReselectTaskId;
  requestedReselectTaskId = null;
  filePicker.value = "";
  void handleSelectedFiles(files, taskId);
});

directoryPicker.addEventListener("change", () => {
  const files = Array.from(directoryPicker.files ?? []);
  directoryPicker.value = "";
  void handleSelectedFiles(files, null);
});

scanDirectoryButton.addEventListener("click", () => {
  if (!scanDirectoryButton.disabled) directoryPicker.click();
});

queueElement.addEventListener("click", async (event) => {
  const copyButton = event.target.closest("[data-copy-upload-id]");
  if (copyButton) {
    const uploadId = copyButton.dataset.copyUploadId;
    try {
      await navigator.clipboard.writeText(uploadId);
      copyButton.textContent = "Copied";
    } catch {
      copyButton.textContent = "Select the ID above to copy it";
    }
    return;
  }

  const reselectButton = event.target.closest("[data-reselect-task]");
  if (reselectButton) {
    requestedReselectTaskId = reselectButton.dataset.reselectTask;
    filePicker.click();
  }
});

async function handleSelectedFiles(files, requestedTaskId) {
  if (transportMode !== "local" && transportMode !== "lan") {
    selectionStatus.textContent = "File selection is unavailable in this transport mode.";
    return;
  }
  const receiverScope = lanExpectedScope();
  if (transportMode === "lan" && !receiverScope) {
    selectionStatus.textContent = "Pair the Mac before selecting files.";
    return;
  }
  if (!taskStore) return;
  if (files.length === 0) {
    selectionStatus.textContent = "No files selected.";
    return;
  }

  const assignedTasks = new Set();
  let accepted = 0;
  let rejected = 0;
  for (let index = 0; index < files.length; index += 1) {
    const file = files[index];
    try {
      validateFileSize(file.size);
    } catch (error) {
      rejected += 1;
      selectionStatus.textContent = error.code === "FILE_TOO_LARGE"
        ? "A file is larger than 512 MiB and was skipped."
        : "A zero-byte or invalid-size file was skipped.";
      continue;
    }

    selectionStatus.textContent = `Checking file ${index + 1} of ${files.length} in bounded slices.`;
    let digest;
    try {
      digest = await hashFile(file, (read, total) => {
        selectionStatus.textContent = `Checking file ${index + 1} of ${files.length}: ${Math.floor((read / total) * 100)}%`;
      });
    } catch (error) {
      rejected += 1;
      selectionStatus.textContent = friendlyError(error);
      continue;
    }

    let task = null;
    if (requestedTaskId) {
      const requestedTask = tasks.find((candidate) => candidate.taskId === requestedTaskId);
      if (requestedTask && requestedTask.sha256 === digest && requestedTask.size === file.size &&
          !["verified", "failed-integrity"].includes(requestedTask.state)) {
        task = requestedTask;
      } else {
        rejected += 1;
        selectionStatus.textContent = "This file did not match the selected task. No chunks were sent; the task is unchanged.";
        requestedTaskId = null;
        continue;
      }
      requestedTaskId = null;
    } else {
      task = tasks.find((candidate) =>
        candidate.sha256 === digest && candidate.size === file.size &&
        (transportMode !== "lan" || candidate.receiverScope === receiverScope) &&
        !assignedTasks.has(candidate.taskId) && !candidate.recheckRequired &&
        !["verified", "failed-integrity"].includes(candidate.state) &&
        !filesByTask.has(candidate.taskId));
    }

    if (!task) {
      task = createTask(digest, file.size, receiverScope);
      tasks.push(task);
      await taskStore.save(task);
      accepted += 1;
    }
    assignedTasks.add(task.taskId);
    filesByTask.set(task.taskId, file);
    task.displayName = file.name;
    task.recheckRequired = false;
    task.progress = receivedProgress(task);
    await saveTaskState(task, isConnected() ? "ready" : "waiting-credentials");
  }

  if (files.length === 1 && rejected > 0 && accepted === 0) {
    renderQueue();
    return;
  }
  selectionStatus.textContent = rejected > 0
    ? `${accepted} new task${accepted === 1 ? "" : "s"} queued; ${rejected} file${rejected === 1 ? "" : "s"} skipped. Matching unfinished tasks were reselected.`
    : `${accepted} new task${accepted === 1 ? "" : "s"} queued. Matching unfinished tasks were reselected.`;
  renderQueue();
  if (isConnected()) await drainQueue();
}

function createTask(sha256, size, receiverScope = null) {
  const now = Date.now();
  const requestId = crypto.randomUUID();
  return {
    taskId: requestId,
    requestId,
    uploadId: null,
    sha256,
    size,
    receiverScope,
    chunkSize: CHUNK_SIZE,
    received: [],
    state: "selected",
    createdAt: now,
    updatedAt: now,
    progress: 0,
    displayName: `Selected item ${nextTaskNumber++}`,
    recheckRequired: false,
  };
}

function lanExpectedScope() {
  const pairing = lanPilot?.pairing;
  return pairing && /^[a-f0-9]{64}$/.test(pairing.pin) ? `${pairing.origin}|${pairing.pin}` : null;
}

async function saveTaskState(task, state) {
  const previousState = task.state;
  task.state = state;
  task.updatedAt = Date.now();
  try {
    await taskStore.save(task);
  } catch (error) {
    task.state = previousState;
    throw error;
  }
  renderQueue();
}

function receivedProgress(task) {
  const chunkCount = Math.ceil(task.size / task.chunkSize);
  return chunkCount === 0 ? 0 : Math.floor((task.received.length / chunkCount) * 100);
}

async function drainQueue() {
  if (!isConnected() || !taskStore) return;
  queueRequested = true;
  if (queueRunning) return;
  queueRunning = true;
  try {
    while (queueRequested) {
      queueRequested = false;
      for (const task of tasks) {
        if (!isConnected()) break;
        if (transportMode === "lan" && task.receiverScope !== sessionContext.scope) continue;
        if (task.state === "failed-integrity" || (task.state === "verified" && !task.recheckRequired)) continue;
        if (!task.recheckRequired && !task.uploadId && !filesByTask.has(task.taskId)) {
          await processTask(task, null);
        } else if (task.recheckRequired || task.uploadId || filesByTask.has(task.taskId)) {
          await processTask(task, filesByTask.get(task.taskId) ?? null);
        }
      }
    }
  } finally {
    queueRunning = false;
  }
}

async function processTask(task, file) {
  const session = sessionContext;
  if (!isConnected() || !isCurrentSession(session)) return;
  try {
    assertCurrentSession(session);
    assertTaskAllowedForTransport(task, file);
    const status = await getOrCreateUpload(task, session);
    assertCurrentSession(session);
    task.recheckRequired = false;
    await applyUploadStatus(task, status, file, session);
  } catch (error) {
    if (!isCurrentSession(session)) return;
    if (error instanceof UploadClientError && (error.status === 401 ||
        (transportMode === "access" && error.code === "NETWORK_ERROR"))) {
      authToken = null;
      sessionContext = null;
      setConnectionStatus("error", friendlyError(error));
    }
    task.recheckRequired = false;
    await saveTaskState(task, "error").catch(() => renderQueue());
    const row = queueElement.querySelector(`[data-task-id="${CSS.escape(task.taskId)}"]`);
    if (row) {
      const detail = row.querySelector("[data-task-message]");
      if (detail) detail.textContent = friendlyError(error);
    }
  }
}

function isCurrentSession(session) {
  if (!session || sessionContext !== session) return false;
  return transportMode !== "lan" || (session.channel === lanApi.channel &&
    session.channel?.readyState === "open" && session.pairing === lanPilot?.pairing);
}

function assertCurrentSession(session) {
  if (!isCurrentSession(session)) throw new Error("Receiver session changed; upload paused.");
}

async function getOrCreateUpload(task, session) {
  assertCurrentSession(session);
  assertTaskAllowedForTransport(task);
  const expected = { sha256: task.sha256, size: task.size };
  if (!task.uploadId) {
    const status = validateUploadStatus(await apiJson("/api/local-v1/uploads", authToken, {
      method: "POST",
      contentType: "application/json",
      body: JSON.stringify({ requestId: task.requestId, sha256: task.sha256, size: task.size }),
    }, session), expected);
    assertCurrentSession(session);
    task.uploadId = status.uploadId;
    task.chunkSize = status.chunkSize;
    task.received = [...status.received];
    await taskStore.save(task);
    assertCurrentSession(session);
    renderQueue();
    return status;
  }
  const status = await apiJson(`/api/local-v1/uploads/${task.uploadId}`, authToken, {}, session);
  assertCurrentSession(session);
  return validateUploadStatus(status, { ...expected, uploadId: task.uploadId });
}

async function applyUploadStatus(task, status, file, session) {
  assertCurrentSession(session);
  assertTaskAllowedForTransport(task, file);
  if (status.uploadId !== task.uploadId) {
    throw new UploadClientError("INVALID_UPLOAD_STATUS");
  }
  task.received = [...status.received];
  task.progress = receivedProgress(task);
  const action = getNextUploadAction(status, { size: task.size, hasSource: Boolean(file) });
  if (action === "failed-integrity") {
    filesByTask.delete(task.taskId);
    await saveTaskState(task, "failed-integrity");
    assertCurrentSession(session);
    return;
  }
  if (action === "verify-receipt") {
    await finishDurableTask(task, status, true, session);
    return;
  }
  if (action === "commit") {
    await commitUpload(task, session);
    return;
  }
  if (action === "reselect-source") {
    await saveTaskState(task, "needs-file");
    assertCurrentSession(session);
    return;
  }

  await saveTaskState(task, "uploading");
  assertCurrentSession(session);
  const chunkCount = Math.ceil(task.size / CHUNK_SIZE);
  const received = new Set(status.received);
  for (let index = 0; index < chunkCount; index += 1) {
    if (received.has(index)) continue;
    assertCurrentSession(session);
    assertTaskAllowedForTransport(task, file);
    const start = index * CHUNK_SIZE;
    const end = Math.min(start + CHUNK_SIZE, task.size);
    const chunk = file.slice(start, end);
    if (chunk.size !== end - start) {
      throw new UploadClientError("SOURCE_CHANGED");
    }
    const ack = await apiJson(`/api/local-v1/uploads/${task.uploadId}/chunks/${index}`, authToken, {
      method: "PUT",
      contentType: "application/octet-stream",
      body: chunk,
    }, session);
    assertCurrentSession(session);
    if (!Number.isSafeInteger(ack.index) || ack.index !== index) {
      throw new UploadClientError("INVALID_CHUNK_ACK");
    }
    received.add(index);
    task.received = [...received].sort((left, right) => left - right);
    task.progress = Math.floor((task.received.length / chunkCount) * 100);
    task.state = "uploading";
    task.updatedAt = Date.now();
    await taskStore.save(task);
    assertCurrentSession(session);
    renderQueue();
  }

  const current = validateUploadStatus(
    await apiJson(`/api/local-v1/uploads/${task.uploadId}`, authToken, {}, session),
    { uploadId: task.uploadId, sha256: task.sha256, size: task.size },
  );
  assertCurrentSession(session);
  task.received = [...current.received];
  task.progress = receivedProgress(task);
  const nextAction = getNextUploadAction(current, {
    size: task.size,
    hasSource: filesByTask.has(task.taskId),
  });
  if (nextAction === "failed-integrity") {
    filesByTask.delete(task.taskId);
    await saveTaskState(task, "failed-integrity");
    assertCurrentSession(session);
    return;
  }
  if (nextAction === "verify-receipt") {
    await finishDurableTask(task, current, true, session);
    return;
  }
  if (nextAction === "commit") {
    await commitUpload(task, session);
    return;
  }
  await saveTaskState(task, "ready");
  assertCurrentSession(session);
}

async function commitUpload(task, session) {
  assertCurrentSession(session);
  const status = validateUploadStatus(
    await apiJson(`/api/local-v1/uploads/${task.uploadId}/commit`, authToken, { method: "POST" }, session),
    { uploadId: task.uploadId, sha256: task.sha256, size: task.size },
  );
  assertCurrentSession(session);
  if (status.state === "FAILED_INTEGRITY") {
    filesByTask.delete(task.taskId);
    await saveTaskState(task, "failed-integrity");
    assertCurrentSession(session);
    return;
  }
  if (status.state === "DURABLE") {
    await finishDurableTask(task, status, false, session);
    return;
  }
  task.received = [...status.received];
  task.progress = receivedProgress(task);
  const chunkCount = Math.ceil(task.size / CHUNK_SIZE);
  const nextState = status.received.length === chunkCount
    ? "pending-receipt"
    : filesByTask.has(task.taskId) ? "ready" : "needs-file";
  await saveTaskState(task, nextState);
  assertCurrentSession(session);
}

async function finishDurableTask(task, status, retryWithoutReceipt = true, session = sessionContext) {
  assertCurrentSession(session);
  if (status.uploadId !== task.uploadId) {
    throw new UploadClientError("INVALID_UPLOAD_STATUS");
  }
  if (!status.receipt) {
    await saveTaskState(task, "pending-receipt");
    assertCurrentSession(session);
    if (retryWithoutReceipt) await commitUpload(task, session);
    return;
  }
  await verifyReceipt(status.receipt, {
    uploadId: task.uploadId,
    sha256: task.sha256,
    size: task.size,
  }, session.signingKey, session.ownerId);
  assertCurrentSession(session);
  task.received = [...status.received];
  task.progress = 100;
  task.recheckRequired = false;
  await saveTaskState(task, "verified");
  assertCurrentSession(session);
  filesByTask.delete(task.taskId);
}

async function apiJson(path, token = authToken, options = {}, session = null) {
  if (transportMode === "access") {
    return requestAccessApiJson(
      accessApiPathFromLocalPath(path),
      accessConfiguration.apiOrigin,
      options,
    );
  }
  if (transportMode === "lan") {
    const relativePath = path.replace(/^\/api\/local-v1/, "").replace(/[0-9a-f-]{36}/gi, value => value.toLowerCase());
    const receiver = session ?? sessionContext;
    assertCurrentSession(receiver);
    return readApiJsonResponse(await lanApi.request(
      options.method ?? "GET", relativePath, options.body ?? null, receiver.channel,
    ));
  }
  return requestApiJson(path, token, options);
}

function assertTaskAllowedForTransport(task, file = null) {
  if (!isAllowedTaskForTransport(transportMode, task.sha256, task.size, file, pilotFixtureBlob)) {
    throw new UploadClientError(transportMode === "access" ? "PILOT_ONLY" : "TRANSPORT_UNAVAILABLE");
  }
}

function isConnected() {
  return Boolean(sessionContext) && (transportMode === "access" || transportMode === "lan" || Boolean(authToken));
}

function renderQueue() {
  queueElement.replaceChildren();
  queueCount.textContent = `${tasks.length} task${tasks.length === 1 ? "" : "s"}`;
  emptyQueue.hidden = tasks.length > 0;

  for (const task of tasks) {
    const row = document.createElement("li");
    const visibleState = visibleTaskState(task);
    row.className = "task-row";
    row.dataset.taskId = task.taskId;
    row.dataset.uploadState = visibleState;
    if (task.uploadId) row.dataset.uploadId = task.uploadId;
    row.setAttribute("aria-label", `${task.displayName ?? "Selected media"}, ${stateLabel(visibleState)}`);

    const top = document.createElement("div");
    top.className = "task-topline";
    const identity = document.createElement("div");
    identity.className = "task-identity";
    const name = document.createElement("strong");
    name.className = "task-name";
    name.textContent = task.displayName ?? "Saved upload task";
    const size = document.createElement("span");
    size.className = "task-size";
    size.textContent = formatSize(task.size);
    identity.append(name, size);
    const state = document.createElement("span");
    state.className = "task-state";
    state.textContent = stateLabel(visibleState);
    top.append(identity, state);
    row.append(top);

    const progress = document.createElement("progress");
    progress.className = "task-progress";
    progress.max = 100;
    progress.value = visibleState === "verified" ? 100 : Math.max(0, Math.min(100, task.progress ?? 0));
    progress.setAttribute("aria-label", `${stateLabel(visibleState)} progress`);
    row.append(progress);

    const message = document.createElement("p");
    message.className = "task-message";
    message.dataset.taskMessage = "";
    message.textContent = taskMessage(visibleState, task);
    row.append(message);

    if (task.uploadId) {
      const details = document.createElement("details");
      details.className = "task-record";
      const summary = document.createElement("summary");
      summary.textContent = "Upload record";
      const recordLine = document.createElement("div");
      recordLine.className = "record-line";
      const id = document.createElement("code");
      id.textContent = task.uploadId;
      const copy = document.createElement("button");
      copy.type = "button";
      copy.className = "text-button";
      copy.dataset.copyUploadId = task.uploadId;
      copy.textContent = "Copy ID";
      recordLine.append(id, copy);
      details.append(summary, recordLine);
      row.append(details);
    }

    if (transportMode === "local" && (visibleState === "needs-file" || visibleState === "error")) {
      const reselect = document.createElement("button");
      reselect.type = "button";
      reselect.className = "text-button reselect-button";
      reselect.dataset.reselectTask = task.taskId;
      reselect.textContent = "Reselect source";
      row.append(reselect);
    }
    queueElement.append(row);
  }
}

function visibleTaskState(task) {
  if (transportMode === "lan" && sessionContext && task.receiverScope !== sessionContext.scope &&
      !["verified", "failed-integrity"].includes(task.state)) return "waiting-credentials";
  if (task.recheckRequired || !isConnected()) {
    if (task.state === "failed-integrity") return task.state;
    if (task.state === "verified") return "waiting-credentials";
    return "waiting-credentials";
  }
  return task.state;
}

function stateLabel(state) {
  const labels = {
    selected: "Queued",
    "waiting-credentials": "Waiting for credentials",
    "needs-file": "Source needs re-selection",
    ready: "Ready to resume",
    uploading: "Uploading",
    "pending-receipt": "Waiting for durable receipt",
    verified: "Durable receipt verified",
    "failed-integrity": "Integrity check failed",
    error: "Unverified; action needed",
  };
  return labels[state] ?? "Unverified";
}

function taskMessage(state, task) {
  if (state === "verified") return "The pinned receiver receipt verifies this durable upload. Photos import and iCloud sync are separate.";
  if (state === "waiting-credentials") return task.uploadId
    ? "Connect to check the receiver status. Reselect the original if chunks are still missing."
    : "Connect to create or resume this upload. The selected source is kept in memory only.";
  if (state === "needs-file") return "Select the same source again. Its full digest and size must match before missing chunks are sent.";
  if (state === "uploading") return "Sending missing 4 MiB chunks. Progress is based on receiver-acknowledged chunks.";
  if (state === "pending-receipt") return "All acknowledged chunks are present, but a verified durable receipt is still pending. Reconnect to retry.";
  if (state === "failed-integrity") return "This upload failed receiver integrity verification. Select the source again to create a new task.";
  if (state === "ready") return "The source matches this task and can resume its missing chunks.";
  if (state === "error") return "This task is unverified. Reconnect or select the matching source to resume.";
  return "Waiting to connect to the local receiver.";
}

function formatSize(size) {
  if (size < 1024 * 1024) return `${Math.max(1, Math.round(size / 1024))} KB`;
  return `${(size / (1024 * 1024)).toFixed(size < 10 * 1024 * 1024 ? 1 : 0)} MB`;
}

initialize();
