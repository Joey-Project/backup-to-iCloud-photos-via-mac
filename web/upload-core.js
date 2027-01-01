import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { ACCESS_API_PREFIX, validateHttpsOrigin } from "./access-config.js";

export const MAX_FILE_SIZE = 512 * 1024 * 1024;
export const CHUNK_SIZE = 4 * 1024 * 1024;
export const HASH_SLICE_SIZE = 1024 * 1024;
export const OWNER_ID = "local-fixture";

export class UploadClientError extends Error {
  constructor(code, status = null) {
    super(code);
    this.name = "UploadClientError";
    this.code = code;
    this.status = status;
  }
}

export function validateFileSize(size) {
  if (!Number.isSafeInteger(size) || size <= 0) {
    throw new UploadClientError("INVALID_SIZE");
  }
  if (size > MAX_FILE_SIZE) {
    throw new UploadClientError("FILE_TOO_LARGE");
  }
  return size;
}

export async function hashFile(file, onProgress = () => {}) {
  validateFileSize(file?.size);
  if (typeof file.slice !== "function") {
    throw new UploadClientError("SOURCE_UNAVAILABLE");
  }

  const hash = sha256.create();
  for (let offset = 0; offset < file.size; offset += HASH_SLICE_SIZE) {
    const end = Math.min(offset + HASH_SLICE_SIZE, file.size);
    const bytes = new Uint8Array(await file.slice(offset, end).arrayBuffer());
    if (bytes.byteLength !== end - offset) {
      throw new UploadClientError("SOURCE_CHANGED");
    }
    hash.update(bytes);
    onProgress(end, file.size);
  }

  return bytesToHex(hash.digest());
}

export function isUuid(value) {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);
}

export function isDigest(value) {
  return typeof value === "string" && /^[0-9a-f]{64}$/.test(value);
}

export function decodeBase64Url(value) {
  if (typeof value !== "string" || value.length === 0 || !/^[A-Za-z0-9_-]+$/.test(value)) {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  const padding = "=".repeat((4 - (value.length % 4)) % 4);
  let decoded;
  try {
    const binary = atob(value.replace(/-/g, "+").replace(/_/g, "/") + padding);
    decoded = Uint8Array.from(binary, (character) => character.charCodeAt(0));
  } catch {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  if (encodeBase64Url(decoded) !== value) {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  return decoded;
}

export function encodeBase64Url(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

export function isAccessOwnerId(value) {
  return typeof value === "string" && /^access-[a-f0-9]{64}$/.test(value);
}

export function validateSession(session, ownerValidator = (ownerId) => ownerId === OWNER_ID) {
  if (!isRecord(session) || typeof ownerValidator !== "function" || !ownerValidator(session.ownerId)) {
    throw new UploadClientError("INVALID_SESSION");
  }
  const rawPublicKey = decodeBase64Url(session.publicKey);
  if (rawPublicKey.byteLength !== 65 || rawPublicKey[0] !== 4) {
    throw new UploadClientError("INVALID_SESSION");
  }
  return { ownerId: session.ownerId, rawPublicKey };
}

export async function fingerprintPublicKey(rawPublicKey, subtle = globalThis.crypto?.subtle) {
  if (!subtle || !(rawPublicKey instanceof Uint8Array) || rawPublicKey.byteLength !== 65) {
    throw new UploadClientError("CRYPTO_UNAVAILABLE");
  }
  const fingerprint = new Uint8Array(await subtle.digest("SHA-256", rawPublicKey));
  return bytesToHex(fingerprint);
}

export function validateUploadStatus(status, expected) {
  if (!isRecord(status) || !isUuid(status.uploadId) ||
      !isDigest(status.sha256) || !Number.isSafeInteger(status.size) || status.size <= 0 ||
      (expected.uploadId !== undefined && status.uploadId !== expected.uploadId) ||
      status.sha256 !== expected.sha256 || status.size !== expected.size ||
      status.chunkSize !== CHUNK_SIZE || !Number.isSafeInteger(status.chunkSize) ||
      !Array.isArray(status.received) ||
      !["RECEIVING", "DURABLE", "FAILED_INTEGRITY"].includes(status.state)) {
    throw new UploadClientError("INVALID_UPLOAD_STATUS");
  }

  const chunkCount = Math.ceil(status.size / status.chunkSize);
  let previous = -1;
  for (const index of status.received) {
    if (!Number.isSafeInteger(index) || index < 0 || index >= chunkCount || index <= previous) {
      throw new UploadClientError("INVALID_UPLOAD_STATUS");
    }
    previous = index;
  }

  if (status.state !== "DURABLE" && status.receipt !== undefined) {
    throw new UploadClientError("INVALID_UPLOAD_STATUS");
  }
  if (status.receipt !== undefined && !isRecord(status.receipt)) {
    throw new UploadClientError("INVALID_UPLOAD_STATUS");
  }
  return status;
}

export function getNextUploadAction(status, { size, hasSource }) {
  if (status.state === "FAILED_INTEGRITY") return "failed-integrity";
  if (status.state === "DURABLE") return "verify-receipt";
  if (status.received.length === Math.ceil(size / CHUNK_SIZE)) return "commit";
  return hasSource ? "upload-missing" : "reselect-source";
}

export async function verifyReceipt(receipt, expected, publicKey, ownerId, subtle = globalThis.crypto?.subtle) {
  if (!subtle || !isRecord(receipt) || !isRecord(expected)) {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  const payloadBytes = decodeBase64Url(receipt.payload);
  const signature = decodeBase64Url(receipt.signature);
  if (signature.byteLength !== 64) {
    throw new UploadClientError("INVALID_RECEIPT");
  }

  let validSignature = false;
  try {
    validSignature = await subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      publicKey,
      signature,
      payloadBytes,
    );
  } catch {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  if (!validSignature) {
    throw new UploadClientError("INVALID_RECEIPT");
  }

  let payload;
  try {
    payload = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(payloadBytes));
  } catch {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  if (!isRecord(payload) || payload.v !== 1 || payload.ownerId !== ownerId ||
      payload.uploadId !== expected.uploadId || !isUuid(payload.objectId) ||
      payload.sha256 !== expected.sha256 || payload.size !== expected.size ||
      payload.state !== "DURABLE") {
    throw new UploadClientError("INVALID_RECEIPT");
  }
  return payload;
}

export async function requestApiJson(path, token, options = {}) {
  if (typeof path !== "string" || !path.startsWith("/api/local-v1/") || path.startsWith("//")) {
    throw new UploadClientError("INVALID_API_PATH");
  }
  if (typeof token !== "string" || token.length === 0) {
    throw new UploadClientError("MISSING_CREDENTIAL");
  }
  const fetcher = options.fetcher ?? globalThis.fetch;
  if (typeof fetcher !== "function") {
    throw new UploadClientError("NETWORK_UNAVAILABLE");
  }

  const headers = new Headers({
    accept: "application/json",
    authorization: `Bearer ${token}`,
  });
  if (options.contentType) headers.set("content-type", options.contentType);

  let response;
  try {
    response = await fetcher(path, {
      method: options.method ?? "GET",
      headers,
      body: options.body,
      cache: "no-store",
      credentials: "omit",
      mode: "same-origin",
      redirect: "error",
      referrerPolicy: "no-referrer",
    });
  } catch {
    throw new UploadClientError("NETWORK_ERROR");
  }

  return readApiJsonResponse(response);
}

export async function requestAccessApiJson(path, apiOrigin, options = {}) {
  if (typeof path !== "string" || !path.startsWith(ACCESS_API_PREFIX) ||
      path.includes("?") || path.includes("#") || path.includes("\\")) {
    throw new UploadClientError("INVALID_API_PATH");
  }

  let origin;
  let requestUrl;
  try {
    origin = validateHttpsOrigin(apiOrigin);
    requestUrl = new URL(path, origin);
  } catch {
    throw new UploadClientError("INVALID_API_ORIGIN");
  }
  if (requestUrl.origin !== origin || requestUrl.pathname !== path) {
    throw new UploadClientError("INVALID_API_PATH");
  }

  const fetcher = options.fetcher ?? globalThis.fetch;
  if (typeof fetcher !== "function") {
    throw new UploadClientError("NETWORK_UNAVAILABLE");
  }

  const headers = new Headers({
    accept: "application/json",
    "x-vault-pilot": "1",
  });
  if (options.contentType) headers.set("content-type", options.contentType);

  let response;
  try {
    response = await fetcher(requestUrl.href, {
      method: options.method ?? "GET",
      headers,
      body: options.body,
      cache: "no-store",
      credentials: "include",
      mode: "cors",
      redirect: "error",
      referrerPolicy: "no-referrer",
    });
  } catch {
    throw new UploadClientError("NETWORK_ERROR");
  }

  return readApiJsonResponse(response);
}

export async function readApiJsonResponse(response) {
  if (response.status !== 200) {
    throw new UploadClientError("HTTP_STATUS", response.status);
  }
  const cacheControl = response.headers.get("cache-control") ?? "";
  if (!/(?:^|,)\s*no-store(?:\s|,|$)/i.test(cacheControl)) {
    throw new UploadClientError("CACHE_POLICY");
  }
  const contentType = response.headers.get("content-type") ?? "";
  if (!/^application\/json(?:\s*;|$)/i.test(contentType)) {
    throw new UploadClientError("CONTENT_TYPE");
  }
  let body;
  try {
    body = await response.json();
  } catch {
    throw new UploadClientError("INVALID_JSON");
  }
  if (!isRecord(body)) {
    throw new UploadClientError("INVALID_JSON");
  }
  return body;
}

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
