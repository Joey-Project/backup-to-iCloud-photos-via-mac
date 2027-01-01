import assert from "node:assert/strict";
import { createHash, webcrypto } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  accessApiPathFromLocalPath,
  accessLoginUrl,
  accessQueueDatabaseName,
  getTransportMode,
  isAllowedTaskForTransport,
  isPilotFixtureManifest,
  parseAccessConfiguration,
  PILOT_FIXTURE_SHA256,
  PILOT_FIXTURE_SIZE,
  validateHttpsOrigin,
} from "../access-config.js";
import {
  encodeBase64Url,
  isAccessOwnerId,
  requestAccessApiJson,
  validateSession,
  verifyReceipt,
} from "../upload-core.js";

const apiOrigin = "https://api.example.test:9443";
const webOrigin = "https://photos.example.test:9443";
const uploadId = "cf27ef5d-54fb-4c48-9444-bef2269cd938";
const objectId = "ec3d75f7-4d30-4dc1-8ab0-98d73c48a773";

test("Access configuration is absent together or two distinct exact HTTPS origins", () => {
  assert.equal(parseAccessConfiguration(undefined, undefined), null);
  assert.deepEqual(parseAccessConfiguration(apiOrigin, webOrigin), { apiOrigin, webOrigin });
  assert.equal(validateHttpsOrigin("https://photos.example.test"), "https://photos.example.test");
  assert.throws(() => parseAccessConfiguration(apiOrigin, undefined), /configured together/);
  assert.throws(() => parseAccessConfiguration("https://api.example.test/path", webOrigin), /exact HTTPS origin/);
  assert.throws(() => parseAccessConfiguration("http://api.example.test", webOrigin), /exact HTTPS origin/);
  assert.throws(() => parseAccessConfiguration("https://api.example.test:443", webOrigin), /exact HTTPS origin/);
  assert.throws(() => parseAccessConfiguration(apiOrigin, apiOrigin), /must be distinct/);
  assert.throws(() => validateHttpsOrigin("https://user:pass@api.example.test"), /exact HTTPS origin/);
});

test("Access is enabled only at its configured frontend origin and local mode only at 127.0.0.1", () => {
  const configuration = parseAccessConfiguration(apiOrigin, webOrigin);
  assert.equal(getTransportMode(configuration, webOrigin), "access");
  assert.equal(getTransportMode(configuration, "https://preview-123.pages.dev"), "unavailable");
  assert.equal(getTransportMode(configuration, "https://photos.example.test"), "unavailable");
  assert.equal(getTransportMode(null, "http://127.0.0.1:5173"), "local");
  assert.equal(getTransportMode(null, "http://localhost:5173"), "unavailable");
  assert.equal(getTransportMode(null, "https://127.0.0.1"), "unavailable");
  assert.equal(getTransportMode(configuration, "https://preview.example.test", "lan"), "lan");
});

test("Access routes, login URL, and queue namespace are origin-scoped", () => {
  assert.equal(
    accessApiPathFromLocalPath("/api/local-v1/uploads/123/chunks/0"),
    "/api/access-v1/uploads/123/chunks/0",
  );
  assert.throws(() => accessApiPathFromLocalPath("https://api.example.test/api/local-v1/session"));
  assert.equal(accessLoginUrl(apiOrigin), `${apiOrigin}/access/login`);
  assert.notEqual(accessQueueDatabaseName(apiOrigin), accessQueueDatabaseName("https://api.other.test"));
  assert.match(accessQueueDatabaseName(apiOrigin), /api\.example\.test%3A9443/);
});

test("Access task gate accepts only the known manifest and bundled source object", () => {
  const bundledFixture = new Blob(["verified synthetic fixture"]);
  assert.equal(isAllowedTaskForTransport("local", "a".repeat(64), 1, new Blob(["local"])), true);
  assert.equal(isAllowedTaskForTransport("access", PILOT_FIXTURE_SHA256, PILOT_FIXTURE_SIZE), true);
  assert.equal(isAllowedTaskForTransport("access", PILOT_FIXTURE_SHA256, PILOT_FIXTURE_SIZE, bundledFixture, bundledFixture), true);
  assert.equal(isAllowedTaskForTransport("access", PILOT_FIXTURE_SHA256, PILOT_FIXTURE_SIZE, new Blob(["other"]), bundledFixture), false);
  assert.equal(isAllowedTaskForTransport("access", "a".repeat(64), 1), false);
  assert.equal(isAllowedTaskForTransport("unavailable", PILOT_FIXTURE_SHA256, PILOT_FIXTURE_SIZE), false);
});

test("Access requests use only the cookie pilot contract and bundled fixture body", async () => {
  const fixtureBytes = readFileSync(new URL("../../test/fixtures/photo-import-probe.png", import.meta.url));
  const fixture = new Blob([fixtureBytes], { type: "image/png" });
  const digest = createHash("sha256").update(fixtureBytes).digest("hex");
  assert.equal(fixture.size, PILOT_FIXTURE_SIZE);
  assert.equal(digest, PILOT_FIXTURE_SHA256);
  assert.equal(isPilotFixtureManifest(digest, fixture.size), true);
  assert.equal(isPilotFixtureManifest("a".repeat(64), fixture.size), false);

  let capturedUrl;
  let capturedInit;
  const body = await requestAccessApiJson("/api/access-v1/uploads/probe/chunks/0", apiOrigin, {
    method: "PUT",
    contentType: "application/octet-stream",
    body: fixture,
    fetcher: async (url, init) => {
      capturedUrl = url;
      capturedInit = init;
      return new Response(JSON.stringify({ index: 0 }), {
        status: 200,
        headers: { "content-type": "application/json; charset=utf-8", "cache-control": "private, no-store" },
      });
    },
  });

  assert.deepEqual(body, { index: 0 });
  assert.equal(capturedUrl, `${apiOrigin}/api/access-v1/uploads/probe/chunks/0`);
  assert.equal(capturedInit.method, "PUT");
  assert.equal(capturedInit.body, fixture);
  assert.equal(capturedInit.cache, "no-store");
  assert.equal(capturedInit.credentials, "include");
  assert.equal(capturedInit.mode, "cors");
  assert.equal(capturedInit.redirect, "error");
  assert.equal(capturedInit.referrerPolicy, "no-referrer");
  assert.equal(capturedInit.headers.get("x-vault-pilot"), "1");
  assert.equal(capturedInit.headers.get("authorization"), null);
  assert.equal(capturedInit.headers.get("content-type"), "application/octet-stream");
});

test("Access API rejects local, escaped, and non-origin routes before fetch", async () => {
  let fetchCount = 0;
  const fetcher = async () => {
    fetchCount += 1;
    return new Response("{}", {
      status: 200,
      headers: { "content-type": "application/json", "cache-control": "no-store" },
    });
  };
  await assert.rejects(requestAccessApiJson("/api/local-v1/session", apiOrigin, { fetcher }), { code: "INVALID_API_PATH" });
  await assert.rejects(requestAccessApiJson("/api/access-v1/../../private", apiOrigin, { fetcher }), { code: "INVALID_API_PATH" });
  await assert.rejects(requestAccessApiJson("/api/access-v1/session?redirect=1", apiOrigin, { fetcher }), { code: "INVALID_API_PATH" });
  await assert.rejects(requestAccessApiJson("/api/access-v1/session", "http://api.example.test", { fetcher }), { code: "INVALID_API_ORIGIN" });
  assert.equal(fetchCount, 0);
});

test("Access responses keep the same strict HTTP and JSON acceptance rules", async () => {
  const response = (body, status = 200, headers = {}) => new Response(body, { status, headers });
  const defaultHeaders = { "content-type": "application/json", "cache-control": "no-store" };

  await assert.rejects(requestAccessApiJson("/api/access-v1/session", apiOrigin, {
    fetcher: async () => response("{}", 302, defaultHeaders),
  }), { code: "HTTP_STATUS", status: 302 });
  await assert.rejects(requestAccessApiJson("/api/access-v1/session", apiOrigin, {
    fetcher: async () => response("{}", 200, { "content-type": "application/json" }),
  }), { code: "CACHE_POLICY" });
  await assert.rejects(requestAccessApiJson("/api/access-v1/session", apiOrigin, {
    fetcher: async () => response("{}", 200, { "cache-control": "no-store" }),
  }), { code: "CONTENT_TYPE" });
  await assert.rejects(requestAccessApiJson("/api/access-v1/session", apiOrigin, {
    fetcher: async () => response("[]", 200, defaultHeaders),
  }), { code: "INVALID_JSON" });
});

test("Access session owner format binds verified receipts to that session", async () => {
  const ownerId = `access-${"c".repeat(64)}`;
  assert.equal(isAccessOwnerId(ownerId), true);
  assert.equal(isAccessOwnerId(`access-${"C".repeat(64)}`), false);
  assert.equal(isAccessOwnerId(`access-${"c".repeat(63)}`), false);
  const keyPair = await webcrypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const rawPublicKey = new Uint8Array(await webcrypto.subtle.exportKey("raw", keyPair.publicKey));
  const session = validateSession({ ownerId, publicKey: encodeBase64Url(rawPublicKey) }, isAccessOwnerId);
  assert.equal(session.ownerId, ownerId);

  const payload = {
    v: 1,
    ownerId,
    uploadId,
    objectId,
    sha256: PILOT_FIXTURE_SHA256,
    size: PILOT_FIXTURE_SIZE,
    state: "DURABLE",
  };
  const payloadBytes = new TextEncoder().encode(JSON.stringify(payload));
  const signature = new Uint8Array(await webcrypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    keyPair.privateKey,
    payloadBytes,
  ));
  const receipt = { payload: encodeBase64Url(payloadBytes), signature: encodeBase64Url(signature) };
  const expected = { uploadId, sha256: PILOT_FIXTURE_SHA256, size: PILOT_FIXTURE_SIZE };

  await assert.doesNotReject(verifyReceipt(receipt, expected, keyPair.publicKey, session.ownerId));
  await assert.rejects(verifyReceipt(receipt, expected, keyPair.publicKey, `access-${"d".repeat(64)}`), {
    code: "INVALID_RECEIPT",
  });
});
