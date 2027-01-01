import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { test } from 'node:test';
import { launchChrome } from './helpers/chrome.mjs';
import { createLocalVault, eventually } from './helpers/local-vault.mjs';

function json(body) {
  return {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  };
}

async function success(response) {
  assert.equal(response.status, 200);
  assert.match(response.headers.get('cache-control') ?? '', /\bno-store\b/i);
  return response.json();
}

function manifest(bytes) {
  return { requestId: randomUUID(), sha256: createHash('sha256').update(bytes).digest('hex'), size: bytes.length };
}

async function verifyReceipt(status, session, expected) {
  assert.equal(status.state, 'DURABLE');
  const payload = Buffer.from(status.receipt.payload, 'base64url');
  const signature = Buffer.from(status.receipt.signature, 'base64url');
  const key = await crypto.subtle.importKey(
    'raw', Buffer.from(session.publicKey, 'base64url'), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'],
  );
  assert.ok(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, signature, payload));
  const decoded = JSON.parse(payload);
  assert.equal(decoded.v, 1);
  assert.equal(decoded.ownerId, session.ownerId);
  assert.equal(decoded.uploadId, status.uploadId);
  assert.equal(decoded.sha256, expected.sha256);
  assert.equal(decoded.size, expected.size);
  assert.equal(decoded.state, 'DURABLE');
  return decoded.objectId;
}

test('local receiver resumes, verifies, deduplicates, and restores complete originals', {
  skip: !process.env.VAULT_RECEIVER_BIN && 'Set VAULT_RECEIVER_BIN to a built VaultReceiver.',
  timeout: 90_000,
}, async (t) => {
  const vault = await createLocalVault(t);
  const session = await vault.start();
  assert.equal(session.ownerId, 'local-fixture');
  assert.equal(createHash('sha256').update(Buffer.from(session.publicKey, 'base64url')).digest('hex'), session.fingerprint);
  assert.equal((await vault.request('/session', { auth: false })).status, 401);
  for (const alias of ['//api/local-v1/session', '/api//local-v1/session']) {
    const response = await fetch(`${vault.origin}${alias}`, { signal: AbortSignal.timeout(5000) });
    assert.ok([400, 401, 403, 404].includes(response.status));
  }
  assert.equal((await vault.request('/session', { headers: { Origin: 'https://example.invalid' } })).status, 403);
  const untrustedProxy = await vault.request('/session', {
    auth: false, headers: { 'Cf-Access-Jwt-Assertion': 'not-an-identity' },
  });
  assert.ok([401, 403].includes(untrustedProxy.status));
  const forwarded = await vault.request('/session', { headers: { 'X-Forwarded-Proto': 'https' } });
  assert.ok([400, 403].includes(forwarded.status));

  // Synthetic bytes cross a chunk boundary without requiring any real media.
  const bytes = Buffer.alloc(4 * 1024 * 1024 + 11, 0x4a);
  const original = manifest(bytes);
  assert.equal((await vault.request('/uploads', json({ ...manifest(bytes), size: 512 * 1024 * 1024 + 1 }))).status, 413);
  const upload = await success(await vault.request('/uploads', json(original)));
  const route = `/uploads/${upload.uploadId}`;
  assert.equal(upload.state, 'RECEIVING');
  assert.equal(upload.chunkSize, 4 * 1024 * 1024);
  assert.equal((await success(await vault.request('/uploads', json(original)))).uploadId, upload.uploadId);
  assert.equal((await vault.request(route + '/commit', { method: 'POST' })).status, 409);

  function put(route, index, body) {
    return vault.request(`${route}/chunks/${index}`, {
      method: 'PUT', headers: { 'Content-Type': 'application/octet-stream' }, body,
    });
  }

  const chunk = bytes.subarray(0, upload.chunkSize);
  assert.equal((await put(route, 0, Buffer.alloc(chunk.length + 1))).status, 413);
  assert.deepEqual(await success(await put(route, 0, chunk)), { index: 0 });
  await vault.stop('SIGKILL');
  assert.deepEqual(await vault.start(), session);
  assert.deepEqual((await success(await vault.request(route))).received, [0]);
  assert.deepEqual(await success(await put(route, 0, chunk)), { index: 0 });
  assert.equal((await put(route, 0, Buffer.alloc(chunk.length, 0x41))).status, 409);
  await success(await put(route, 1, bytes.subarray(upload.chunkSize)));
  const commit = { method: 'POST' };
  const first = await success(await vault.request(`${route}/commit`, commit));
  const objectId = await verifyReceipt(first, session, original);
  assert.deepEqual((await success(await vault.request(`${route}/commit`, commit))).receipt, first.receipt);

  const repeated = { ...original, requestId: randomUUID() };
  const observation = await success(await vault.request('/uploads', json(repeated)));
  assert.notEqual(observation.uploadId, upload.uploadId);
  assert.equal(await verifyReceipt(observation, session, repeated), objectId);

  const editedBytes = Buffer.from(bytes);
  editedBytes[editedBytes.length - 1] = 0x5a;
  const edited = manifest(editedBytes);
  const next = await success(await vault.request('/uploads', json(edited)));
  assert.equal(next.state, 'RECEIVING');
  const nextRoute = `/uploads/${next.uploadId}`;
  await success(await put(nextRoute, 0, editedBytes.subarray(0, next.chunkSize)));
  await success(await put(nextRoute, 1, editedBytes.subarray(next.chunkSize)));
  const nextReceipt = await success(await vault.request(`${nextRoute}/commit`, commit));
  const editedObjectId = await verifyReceipt(nextReceipt, session, edited);
  assert.notEqual(editedObjectId, objectId);

  const bad = { ...manifest(Buffer.from('x')), sha256: '0'.repeat(64) };
  const invalid = await success(await vault.request('/uploads', json(bad)));
  const badRoute = `/uploads/${invalid.uploadId}`;
  await success(await put(badRoute, 0, Buffer.from('x')));
  assert.equal((await vault.request(`${badRoute}/commit`, commit)).status, 422);
  const failed = await success(await vault.request(badRoute));
  assert.equal(failed.state, 'FAILED_INTEGRITY');
  assert.equal(failed.receipt, undefined);

  // A new index is acknowledged on its own merits; status and commit still verify prior indexes.
  const stagingBytes = Buffer.alloc(upload.chunkSize + 1, 0x18);
  const staging = await success(await vault.request('/uploads', json(manifest(stagingBytes))));
  const stagingRoute = `/uploads/${staging.uploadId}`;
  await success(await put(stagingRoute, 0, stagingBytes.subarray(0, upload.chunkSize)));
  const staged = join(vault.scratch, 'vault', 'staging', staging.uploadId.toLowerCase(), '0.chunk');
  await writeFile(staged, Buffer.from('synthetic corruption'));
  assert.deepEqual(await success(await put(stagingRoute, 1, stagingBytes.subarray(upload.chunkSize))), { index: 1 });
  assert.equal((await success(await vault.request(stagingRoute))).state, 'FAILED_INTEGRITY');
  assert.equal((await vault.request(`${stagingRoute}/commit`, commit)).status, 422);

  await vault.stop();
  const firstExport = await vault.exportWithManifest(upload.uploadId, 'original.bin');
  const repeatExport = await vault.exportWithManifest(observation.uploadId, 'repeated.bin');
  const editExport = await vault.exportWithManifest(next.uploadId, 'edited.bin');
  assert.deepEqual(firstExport.manifest, { uploadId: upload.uploadId, objectId, sha256: original.sha256, size: bytes.length });
  assert.deepEqual(repeatExport.manifest, { ...firstExport.manifest, uploadId: observation.uploadId });
  assert.deepEqual(editExport.manifest, {
    uploadId: next.uploadId, objectId: editedObjectId, sha256: edited.sha256, size: editedBytes.length,
  });
  assert.deepEqual(await readFile(firstExport.destination), bytes);
  assert.deepEqual(await readFile(repeatExport.destination), bytes);
  assert.deepEqual(await readFile(editExport.destination), editedBytes);
  await assert.rejects(vault.exportWithManifest(next.uploadId, 'original.bin'), { stdout: '' });
  await assert.rejects(vault.exportWithManifest(staging.uploadId, 'incomplete.bin'), { stdout: '' });
  assert.deepEqual(await readFile(firstExport.destination), bytes);
});

test('the signed Photos probe verifies the recovered synthetic upload without opening Photos', {
  skip: !(process.env.VAULT_RECEIVER_BIN && process.env.PHOTO_IMPORT_PROBE_BIN) &&
    'Set VAULT_RECEIVER_BIN and PHOTO_IMPORT_PROBE_BIN to the built executables.',
  timeout: 30_000,
}, async (t) => {
  const vault = await createLocalVault(t);
  const session = await vault.start();
  const fixture = await readFile(new URL('./fixtures/photo-import-probe.png', import.meta.url));
  const expected = manifest(fixture);
  const upload = await success(await vault.request('/uploads', json(expected)));
  const route = `/uploads/${upload.uploadId}`;
  await success(await vault.request(`${route}/chunks/0`, {
    method: 'PUT', headers: { 'Content-Type': 'application/octet-stream' }, body: fixture,
  }));
  const durable = await success(await vault.request(`${route}/commit`, { method: 'POST' }));
  const objectId = await verifyReceipt(durable, session, expected);

  await vault.stop();
  const recovered = await vault.exportWithManifest(upload.uploadId, 'recovered-probe.png');
  const bytes = await readFile(recovered.destination);
  assert.deepEqual(bytes, fixture);
  assert.deepEqual(recovered.manifest, { uploadId: upload.uploadId, objectId, sha256: expected.sha256, size: expected.size });
  const verification = JSON.parse(execFileSync(process.env.PHOTO_IMPORT_PROBE_BIN, ['--verify-fixture'], {
    input: bytes, encoding: 'utf8', timeout: 8000,
  }));
  assert.deepEqual(verification, {
    command: 'verify-fixture', status: 'VERIFIED', sha256: expected.sha256, bytes: expected.size,
  });
  const exported = JSON.parse(execFileSync(process.env.PHOTO_IMPORT_PROBE_BIN,
    ['--verify-export', JSON.stringify(recovered.manifest)], { input: bytes, encoding: 'utf8', timeout: 8000 }));
  assert.equal(exported.status, 'VERIFIED');
  assert.equal(exported.command, 'verify-export');
  assert.equal(exported.uploadId.toLowerCase(), upload.uploadId.toLowerCase());
  assert.equal(exported.objectId.toLowerCase(), objectId.toLowerCase());
  assert.equal(exported.sha256, expected.sha256);
  assert.equal(exported.size, expected.size);
});

function bitmap(pixel) {
  const bytes = Buffer.alloc(58);
  bytes.write('BM');
  bytes.writeUInt32LE(bytes.length, 2);
  bytes.writeUInt32LE(54, 10);
  bytes.writeUInt32LE(40, 14);
  bytes.writeInt32LE(1, 18);
  bytes.writeInt32LE(1, 22);
  bytes.writeUInt16LE(1, 26);
  bytes.writeUInt16LE(24, 28);
  bytes.writeUInt32LE(4, 34);
  bytes[54] = pixel;
  return bytes;
}

test('Chrome PWA backs up reselected edits and new files through the Mac receiver', {
  skip: !(process.env.VAULT_RECEIVER_BIN && process.env.CHROME_BINARY) &&
    'Set VAULT_RECEIVER_BIN and CHROME_BINARY to run browser acceptance.',
  timeout: 90_000,
}, async (t) => {
  const vault = await createLocalVault(t);
  const session = await vault.start();
  const pin = session.fingerprint;
  const page = await launchChrome(t);
  await page.navigate(vault.origin);
  await eventually(() => page.evaluate('Boolean(document.querySelector("#mock-token"))'), 'the pairing form');
  await eventually(() => page.evaluate('Boolean(navigator.serviceWorker.controller)'), 'the offline app shell');

  async function connect(samplePin, state) {
    await page.evaluate(`
      document.querySelector('#mock-token').value = ${JSON.stringify(vault.token)};
      document.querySelector('#key-pin').value = ${JSON.stringify(samplePin)};
      document.querySelector('#mock-token').dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('#key-pin').dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('#connect').click();
    `);
    await eventually(() => page.evaluate(
      `document.querySelector('#connection-status')?.dataset.connectionState === ${JSON.stringify(state)}`,
    ), `connection state ${state}`);
  }

  const invalidPin = `${pin[0] === '0' ? '1' : '0'}${pin.slice(1)}`;
  await connect(invalidPin, 'error');
  await connect(pin, 'connected');

  const original = bitmap(0x19);
  const edit = bitmap(0x37);
  const added = await readFile(new URL('./fixtures/photo-import-probe.png', import.meta.url));
  await mkdir(join(vault.scratch, 'edited'));
  const originalPath = join(vault.scratch, 'first.bmp');
  const editedPath = join(vault.scratch, 'edited', 'first.bmp');
  const addedPath = join(vault.scratch, 'photo-import-probe.png');
  await writeFile(originalPath, original);
  await writeFile(editedPath, edit);
  await writeFile(addedPath, added);

  async function verified() {
    const tasks = await page.evaluate(`Array.from(document.querySelectorAll('[data-upload-state]'), item => ({
      state: item.dataset.uploadState,
      uploadId: item.dataset.uploadId,
      message: item.querySelector('[data-task-message]')?.textContent,
    }))`);
    const rejected = tasks.filter(({ state }) => ['error', 'failed-integrity'].includes(state));
    assert.deepEqual(rejected.map(({ message }) => message), [], 'PWA rejected a synthetic upload');
    return tasks.filter(({ state }) => state === 'verified').map(({ uploadId }) => uploadId);
  }

  await page.selectFiles('#file-picker', [originalPath]);
  const first = await eventually(async () => {
    const selected = await verified();
    return selected.length === 1 && selected[0];
  }, 'the verified original');

  await page.selectFiles('#file-picker', [editedPath, addedPath]);
  const uploads = await eventually(async () => {
    const selected = await verified();
    return selected.length === 3 && selected;
  }, 'the verified edit and new file');
  assert.ok(uploads.includes(first));
  assert.equal(new Set(uploads).size, 3);
  const cachedShell = await page.evaluate(`(async () => {
    const script = document.querySelector('script[type=module][src]')?.src;
    const stylesheet = document.querySelector('link[rel=stylesheet][href]')?.href;
    return Boolean(script && stylesheet && await caches.match(script) && await caches.match(stylesheet));
  })()`);
  assert.ok(cachedShell, 'the built script and stylesheet must be cached for offline startup');
  assert.equal(await page.evaluate(`(async () => {
    for (const name of await caches.keys()) {
      const entries = await (await caches.open(name)).keys();
      if (entries.some(entry => new URL(entry.url).pathname.startsWith('/api/'))) return true;
    }
    return false;
  })()`), false);
  await vault.stop();
  await page.navigate('about:blank');
  await page.navigate(vault.origin);
  await eventually(() => page.evaluate('document.querySelectorAll("[data-task-id]").length === 3'), 'the initialized offline queue');
  const restored = [];
  for (const [index, uploadId] of uploads.entries()) {
    restored.push(await readFile(await vault.exportOriginal(uploadId, `restored-${index}`)));
  }
  assert.ok(restored[uploads.indexOf(first)].equals(original));
  for (const expected of [original, edit, added]) {
    assert.equal(restored.filter(bytes => bytes.equals(expected)).length, 1);
  }
});

test('Chrome resumes a partial upload after receiver restart and rejects a mismatched re-selection', {
  skip: !(process.env.VAULT_RECEIVER_BIN && process.env.CHROME_BINARY) &&
    'Set VAULT_RECEIVER_BIN and CHROME_BINARY to run browser acceptance.',
  timeout: 90_000,
}, async (t) => {
  const vault = await createLocalVault(t);
  const session = await vault.start();
  const page = await launchChrome(t);
  await page.navigate(vault.origin);
  await eventually(() => page.evaluate('Boolean(document.querySelector("#mock-token"))'), 'the pairing form');
  await eventually(() => page.evaluate('Boolean(navigator.serviceWorker.controller)'), 'the offline app shell');

  async function connect() {
    await page.evaluate(`
      document.querySelector('#mock-token').value = ${JSON.stringify(vault.token)};
      document.querySelector('#key-pin').value = ${JSON.stringify(session.fingerprint)};
      document.querySelector('#mock-token').dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('#key-pin').dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('#connect').click();
    `);
    await eventually(() => page.evaluate(
      'document.querySelector("#connection-status")?.dataset.connectionState === "connected"',
    ), 'receiver connection');
  }

  const bytes = Buffer.alloc(4 * 1024 * 1024 + 11, 0x4a);
  const wrongBytes = Buffer.alloc(bytes.length, 0x37);
  const originalPath = join(vault.scratch, 'partial-original.bin');
  const wrongPath = join(vault.scratch, 'same-size-wrong.bin');
  await writeFile(originalPath, bytes);
  await writeFile(wrongPath, wrongBytes);
  await connect();

  // Hold the second PUT in the page after the first chunk ACK is durable.
  await page.evaluate(`(() => {
    const nativeFetch = window.fetch.bind(window);
    window.__heldSecondChunk = new Promise(resolve => { window.__releaseSecondChunk = resolve; });
    window.fetch = async (input, init) => {
      const url = String(input instanceof Request ? input.url : input);
      if (url.includes('/chunks/1')) {
        window.__secondChunkIntercepted = true;
        await window.__heldSecondChunk;
      }
      return nativeFetch(input, init);
    };
  })()`);
  await page.selectFiles('#file-picker', [originalPath]);
  const originalOrigin = vault.origin;
  const firstChunkUpload = await eventually(async () => {
    const status = await page.evaluate(`({
      intercepted: window.__secondChunkIntercepted === true,
      task: Array.from(document.querySelectorAll('[data-upload-state]'), item => ({
        uploadId: item.dataset.uploadId, state: item.dataset.uploadState,
      })).find(item => item.uploadId),
    })`);
    if (!status.intercepted || !status.task?.uploadId) return false;
    const remote = await success(await vault.request(`/uploads/${status.task.uploadId}`));
    return remote.received.includes(0) && status.task.uploadId;
  }, 'the durable first chunk and held second chunk');
  const uploadRoute = `/uploads/${firstChunkUpload}`;
  assert.deepEqual((await success(await vault.request(uploadRoute))).received, [0]);

  await vault.stop('SIGKILL');
  const restarted = await vault.start({ port: new URL(originalOrigin).port });
  assert.equal(vault.origin, originalOrigin, 'receiver restart must preserve the exact browser origin');
  assert.equal(restarted.fingerprint, session.fingerprint);
  assert.deepEqual((await success(await vault.request(uploadRoute))).received, [0]);

  await page.navigate('about:blank');
  await page.navigate(vault.origin);
  await eventually(() => page.evaluate('Boolean(document.querySelector("#mock-token"))'), 'the reloaded pairing form');
  await eventually(() => page.evaluate('Boolean(navigator.serviceWorker.controller)'), 'the reloaded offline app shell');
  await eventually(() => page.evaluate(`Array.from(document.querySelectorAll('[data-upload-state]'))
    .some(item => item.dataset.uploadId === ${JSON.stringify(firstChunkUpload)})`), 'the restored upload task');
  await connect();
  await eventually(() => page.evaluate(`Boolean(document.querySelector(
    '[data-upload-id="${firstChunkUpload}"] [data-reselect-task]'))`), 'the source re-selection control');

  await page.evaluate(`window.__chunkPuts = [];
    const nativeFetch = window.fetch.bind(window);
    window.fetch = (input, init) => {
      const url = String(input instanceof Request ? input.url : input);
      if (init?.method === 'PUT' && url.includes('/chunks/')) window.__chunkPuts.push(url);
      return nativeFetch(input, init);
    };`);
  const taskId = await page.evaluate(`document.querySelector('[data-upload-id="${firstChunkUpload}"]')?.dataset.taskId`);
  assert.ok(taskId, 'the unfinished original task must retain its upload ID');
  await page.evaluate(`document.querySelector('[data-task-id="${taskId}"] [data-reselect-task]').click()`);
  await page.selectFiles('#file-picker', [wrongPath]);
  await eventually(() => page.evaluate(
    'document.querySelector("#selection-status").textContent.includes("did not match the selected task")',
  ), 'the rejected same-size source');
  assert.deepEqual(await page.evaluate('window.__chunkPuts'), []);
  assert.equal(await page.evaluate(`document.querySelector('[data-task-id="${taskId}"]').dataset.uploadId`), firstChunkUpload);
  assert.deepEqual((await success(await vault.request(uploadRoute))).received, [0]);

  await page.evaluate(`document.querySelector('[data-task-id="${taskId}"] [data-reselect-task]').click()`);
  await page.selectFiles('#file-picker', [originalPath]);
  await eventually(() => page.evaluate(`Array.from(document.querySelectorAll('[data-upload-state]'))
    .some(item => item.dataset.uploadId === ${JSON.stringify(firstChunkUpload)} && item.dataset.uploadState === 'verified')`),
  'the resumed durable upload');
  const sentChunks = await page.evaluate('window.__chunkPuts.map(url => Number(url.match(/chunks\\/(\\d+)$/)?.[1]))');
  assert.deepEqual(sentChunks, [1], 'only the missing second chunk should be uploaded');
  const durable = await success(await vault.request(uploadRoute));
  assert.deepEqual(durable.received, [0, 1]);
  assert.equal(durable.state, 'DURABLE');
  const expected = { sha256: createHash('sha256').update(bytes).digest('hex'), size: bytes.length };
  const objectId = await verifyReceipt(durable, session, expected);

  await vault.stop();
  const recovered = await vault.exportWithManifest(firstChunkUpload, 'resumed-original.bin');
  assert.deepEqual(recovered.manifest, {
    uploadId: firstChunkUpload,
    objectId,
    sha256: expected.sha256,
    size: bytes.length,
  });
  assert.deepEqual(await readFile(recovered.destination), bytes);
});
