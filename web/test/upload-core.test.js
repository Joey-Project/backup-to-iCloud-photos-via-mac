import assert from "node:assert/strict";
import { createHash, webcrypto } from "node:crypto";
import test from "node:test";

import {
  CHUNK_SIZE,
  HASH_SLICE_SIZE,
  MAX_FILE_SIZE,
  UploadClientError,
  encodeBase64Url,
  fingerprintPublicKey,
  getNextUploadAction,
  hashFile,
  requestApiJson,
  validateFileSize,
  validateSession,
  validateUploadStatus,
  verifyReceipt,
} from "../upload-core.js";

const subtle = webcrypto.subtle;
const uploadId = "cf27ef5d-54fb-4c48-9444-bef2269cd938";
const objectId = "ec3d75f7-4d30-4dc1-8ab0-98d73c48a773";

test("file limits reject empty, unsafe, and over-limit sizes", () => {
  assert.throws(() => validateFileSize(0), { code: "INVALID_SIZE" });
  assert.throws(() => validateFileSize(Number.MAX_SAFE_INTEGER + 1), { code: "INVALID_SIZE" });
  assert.throws(() => validateFileSize(MAX_FILE_SIZE + 1), { code: "FILE_TOO_LARGE" });
  assert.equal(validateFileSize(MAX_FILE_SIZE), MAX_FILE_SIZE);
});

test("SHA-256 reads a synthetic source in bounded slices", async () => {
  const bytes = new Uint8Array(HASH_SLICE_SIZE + 123);
  for (let index = 0; index < bytes.length; index += 1) bytes[index] = index % 251;
  const readLengths = [];
  const source = {
    size: bytes.length,
    slice(start, end) {
      readLengths.push(end - start);
      return new Blob([bytes.subarray(start, end)]);
    },
  };
  const progress = [];
  const digest = await hashFile(source, (read, total) => progress.push([read, total]));
  const expected = createHash("sha256").update(bytes).digest("hex");

  assert.equal(digest, expected);
  assert.equal(readLengths.length, 2);
  assert.ok(readLengths.every((length) => length <= HASH_SLICE_SIZE));
  assert.deepEqual(progress.at(-1), [bytes.length, bytes.length]);
});

test("a 2xx response other than the exact expected 200 cannot advance the API", async () => {
  for (const status of [201, 204, 206]) {
    await assert.rejects(
      requestApiJson("/api/local-v1/session", "synthetic-token", {
        fetcher: async () => new Response(status === 204 ? null : "{}", {
          status,
          headers: { "content-type": "application/json", "cache-control": "no-store" },
        }),
      }),
      (error) => error instanceof UploadClientError && error.code === "HTTP_STATUS" && error.status === status,
    );
  }
});

test("API JSON requires a no-store response and an object body", async () => {
  const noStoreMissing = () => new Response(JSON.stringify({ ownerId: "local-fixture" }), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
  await assert.rejects(
    requestApiJson("/api/local-v1/session", "synthetic-token", { fetcher: async () => noStoreMissing() }),
    { code: "CACHE_POLICY" },
  );

  const arrayBody = () => new Response("[]", {
    status: 200,
    headers: { "content-type": "application/json", "cache-control": "no-store" },
  });
  await assert.rejects(
    requestApiJson("/api/local-v1/session", "synthetic-token", { fetcher: async () => arrayBody() }),
    { code: "INVALID_JSON" },
  );
});

test("API requests stay on the same origin and bypass browser caches", async () => {
  let capturedPath;
  let capturedInit;
  const response = new Response(JSON.stringify({ ownerId: "local-fixture" }), {
    status: 200,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "private, no-store" },
  });
  const body = await requestApiJson("/api/local-v1/session", "synthetic-token", {
    fetcher: async (path, init) => {
      capturedPath = path;
      capturedInit = init;
      return response;
    },
  });

  assert.deepEqual(body, { ownerId: "local-fixture" });
  assert.equal(capturedPath, "/api/local-v1/session");
  assert.equal(capturedInit.cache, "no-store");
  assert.equal(capturedInit.credentials, "omit");
  assert.equal(capturedInit.mode, "same-origin");
  assert.equal(capturedInit.redirect, "error");
  assert.equal(capturedInit.referrerPolicy, "no-referrer");
  assert.equal(capturedInit.headers.get("authorization"), "Bearer synthetic-token");
  assert.equal(capturedInit.headers.get("x-vault-pilot"), null);
});

test("API paths outside the versioned local route are rejected before fetch", async () => {
  let called = false;
  await assert.rejects(
    requestApiJson("https://example.invalid/api/local-v1/session", "synthetic-token", {
      fetcher: async () => {
        called = true;
        return new Response("{}", { status: 200 });
      },
    }),
    { code: "INVALID_API_PATH" },
  );
  assert.equal(called, false);
});

test("session public key is P-256 X9.63 and its operator pin is the raw-key fingerprint", async () => {
  const keyPair = await subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const rawPublicKey = new Uint8Array(await subtle.exportKey("raw", keyPair.publicKey));
  const session = validateSession({ ownerId: "local-fixture", publicKey: encodeBase64Url(rawPublicKey) });
  const fingerprint = await fingerprintPublicKey(session.rawPublicKey, subtle);
  const expected = createHash("sha256").update(rawPublicKey).digest("hex");
  assert.equal(fingerprint, expected);
});

test("upload status validates manifest, exact chunk size, and sorted unique indexes", () => {
  const expected = { sha256: "a".repeat(64), size: CHUNK_SIZE + 1 };
  const valid = {
    uploadId,
    sha256: expected.sha256,
    size: expected.size,
    chunkSize: CHUNK_SIZE,
    received: [0],
    state: "RECEIVING",
  };
  assert.equal(validateUploadStatus(valid, expected), valid);
  assert.throws(() => validateUploadStatus({ ...valid, sha256: "b".repeat(64) }, expected), {
    code: "INVALID_UPLOAD_STATUS",
  });
  assert.throws(() => validateUploadStatus({ ...valid, chunkSize: 1024 }, expected), {
    code: "INVALID_UPLOAD_STATUS",
  });
  assert.throws(() => validateUploadStatus({ ...valid, received: [1, 0] }, expected), {
    code: "INVALID_UPLOAD_STATUS",
  });
  assert.throws(() => validateUploadStatus({ ...valid, received: [0, 0] }, expected), {
    code: "INVALID_UPLOAD_STATUS",
  });
  assert.throws(() => validateUploadStatus(valid, { ...expected, uploadId: objectId }), {
    code: "INVALID_UPLOAD_STATUS",
  });
});

test("complete RECEIVING status commits even when the source must be reselected", () => {
  const size = CHUNK_SIZE + 1;
  const base = {
    uploadId,
    sha256: "c".repeat(64),
    size,
    chunkSize: CHUNK_SIZE,
    state: "RECEIVING",
  };
  assert.equal(getNextUploadAction({ ...base, received: [0, 1] }, { size, hasSource: false }), "commit");
  assert.equal(getNextUploadAction({ ...base, received: [0] }, { size, hasSource: false }), "reselect-source");
  assert.equal(getNextUploadAction({ ...base, received: [0] }, { size, hasSource: true }), "upload-missing");
  assert.equal(getNextUploadAction({ ...base, state: "DURABLE", received: [0, 1] }, { size, hasSource: false }), "verify-receipt");
});

test("receipt signature is verified before its manifest fields are accepted", async () => {
  const keyPair = await subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const payload = {
    v: 1,
    ownerId: "local-fixture",
    uploadId,
    objectId,
    sha256: "d".repeat(64),
    size: CHUNK_SIZE + 5,
    state: "DURABLE",
  };
  const payloadBytes = new TextEncoder().encode(JSON.stringify(payload));
  const signature = new Uint8Array(await subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    keyPair.privateKey,
    payloadBytes,
  ));
  const receipt = { payload: encodeBase64Url(payloadBytes), signature: encodeBase64Url(signature) };
  const expected = { uploadId, sha256: payload.sha256, size: payload.size };

  await assert.doesNotReject(verifyReceipt(receipt, expected, keyPair.publicKey, "local-fixture", subtle));
  await assert.rejects(
    verifyReceipt(receipt, { ...expected, size: expected.size + 1 }, keyPair.publicKey, "local-fixture", subtle),
    { code: "INVALID_RECEIPT" },
  );
  const tampered = { ...receipt, payload: encodeBase64Url(new TextEncoder().encode(JSON.stringify({ ...payload, size: 1 }))) };
  await assert.rejects(
    verifyReceipt(tampered, expected, keyPair.publicKey, "local-fixture", subtle),
    { code: "INVALID_RECEIPT" },
  );
});
