import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { createHash, randomBytes, randomUUID, X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { request as httpRequest } from 'node:http';
import { createServer as createHTTPS } from 'node:https';
import { join, resolve, sep } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { launchChrome } from './helpers/chrome.mjs';
import { eventually } from './helpers/local-vault.mjs';

const run = promisify(execFile);
const relayHost = 'vault-test.local';
const loopback = '127.0.0.1';

async function listen(server) {
  server.listen(0, loopback);
  await once(server, 'listening');
  return server.address().port;
}

async function start(t, executable, args, pattern) {
  const child = spawn(executable, args, {
    env: { PATH: process.env.PATH, PYTHONDONTWRITEBYTECODE: '1' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  async function stop() {
    if (!child.pid || child.exitCode !== null || child.signalCode !== null) return;
    const exited = once(child, 'exit');
    child.kill('SIGTERM');
    const deadline = setTimeout(() => child.kill('SIGKILL'), 3000);
    try {
      await exited;
    } finally {
      clearTimeout(deadline);
    }
  }
  t.after(stop);
  let output = '';
  let errors = '';
  child.stdout.setEncoding('utf8').on('data', (text) => { output = (output + text).slice(-4096); });
  child.stderr.setEncoding('utf8').on('data', (text) => { errors = (errors + text).slice(-1024); });
  await once(child, 'spawn');
  const ready = await eventually(() => {
    assert.equal(child.exitCode, null, `LAN test service exited while starting: ${executable}\n${errors}`);
    return output.match(pattern)?.[1];
  }, `LAN test service startup: ${executable}`);
  return { ready, stop, output: () => output };
}

async function serveShell(t, scratch) {
  const root = resolve(process.env.VAULT_LAN_WEB_ROOT);
  const keyPath = join(scratch, 'key.pem');
  const certPath = join(scratch, 'cert.pem');
  await run('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-subj', `/CN=${loopback}`, '-addext', `subjectAltName=IP:${loopback}`,
    '-keyout', keyPath, '-out', certPath], { timeout: 5000 });
  const cert = await readFile(certPath);
  const spki = new X509Certificate(cert).publicKey.export({ type: 'spki', format: 'der' });
  const trust = createHash('sha256').update(spki).digest('base64');
  const server = createHTTPS({ cert, key: await readFile(keyPath) }, async (request, response) => {
    const pathname = new URL(request.url, `https://${loopback}`).pathname;
    const filename = resolve(root, `.${pathname === '/' ? '/index.html' : pathname}`);
    const type = { html: 'text/html', js: 'text/javascript', css: 'text/css',
      webmanifest: 'application/manifest+json', png: 'image/png' }[filename.split('.').at(-1)];
    try {
      assert.ok(filename.startsWith(root + sep) && type && request.method === 'GET');
      const bytes = await readFile(filename);
      response.writeHead(200, { 'Content-Type': type, 'Cache-Control': 'no-store' });
      response.end(bytes);
    } catch {
      response.writeHead(404).end();
    }
  });
  const port = await listen(server);
  t.after(() => { server.close(); server.closeAllConnections(); });
  return { origin: `https://${loopback}:${port}`, trust };
}

function bitmap(pixel) {
  const width = 1536;
  const height = 1024;
  const size = width * 3 * height;
  const bytes = Buffer.alloc(54 + size, pixel);
  bytes.fill(0, 0, 54);
  bytes.write('BM');
  bytes.writeUInt32LE(bytes.length, 2);
  bytes.writeUInt32LE(54, 10);
  bytes.writeUInt32LE(40, 14);
  bytes.writeInt32LE(width, 18);
  bytes.writeInt32LE(height, 22);
  bytes.writeUInt16LE(1, 26);
  bytes.writeUInt16LE(24, 28);
  bytes.writeUInt32LE(size, 34);
  return bytes;
}

async function startVault(t, directory, appOrigin) {
  await mkdir(directory, { mode: 0o700 });
  const receiver = resolve(process.env.VAULT_RECEIVER_BIN);
  const peer = fileURLToPath(new URL('../tools/lan-signaling-pilot/peer.py', import.meta.url));
  const ownerId = `lan-${randomUUID()}`;
  const vault = join(directory, 'vault');
  const socketPath = join(directory, 'receiver.sock');
  const tokenPath = join(directory, 'bridge-token');
  const secretPath = join(directory, 'pairing-key');
  const token = randomBytes(32).toString('hex');
  const secret = randomBytes(32).toString('base64url');
  await writeFile(tokenPath, token, { mode: 0o600 });
  await writeFile(secretPath, secret + '\n', { mode: 0o600 });
  const ownerOptions = ['--data-root', vault, '--owner-id', ownerId];
  const receiverProcess = await start(t, receiver, ['serve-lan', ...ownerOptions,
    '--socket', socketPath, '--token-file', tokenPath], /^PUBLIC_KEY_SHA256=([a-f0-9]{64})$/m);
  const peerProcess = await start(t, process.env.LAN_PILOT_PYTHON, [peer, '--bind', loopback,
    '--relay-host', relayHost, '--port', '0', '--app-origin', appOrigin, '--key-file', secretPath,
    '--receiver-socket', socketPath, '--receiver-token-file', tokenPath, '--telemetry'],
  /listening at http:\/\/vault-test\.local:(\d+)\/relay/);

  return { receiver, socketPath, receiverProcess, peerProcess, ownerOptions, token, secret,
    fingerprint: receiverProcess.ready, relayPort: peerProcess.ready };
}

async function readUploadStatus(vault, uploadID) {
  const response = await new Promise((resolveResponse, reject) => {
    const request = httpRequest({
      socketPath: vault.socketPath, path: `/api/lan-v1/uploads/${uploadID}`,
      headers: { Host: 'localhost', Authorization: `Bearer ${vault.token}` },
      signal: AbortSignal.timeout(5000),
    }, resolveResponse);
    request.once('error', reject);
    request.end();
  });
  assert.equal(response.statusCode, 200);
  let json = '';
  response.setEncoding('utf8');
  for await (const text of response) json += text;
  return JSON.parse(json);
}

test('Chrome resumes originals and keeps pending WebRTC uploads bound to their paired Vault', {
  skip: !(process.env.VAULT_RECEIVER_BIN && process.env.CHROME_BINARY &&
    process.env.LAN_PILOT_PYTHON && process.env.VAULT_LAN_WEB_ROOT) &&
    'Set VAULT_RECEIVER_BIN, CHROME_BINARY, LAN_PILOT_PYTHON, and VAULT_LAN_WEB_ROOT.',
  timeout: 90_000,
}, async (t) => {
  // Use a short canonical path within macOS's Unix-domain socket path limit.
  const scratch = await mkdtemp('/private/tmp/pv-lan-test-');
  t.after(() => rm(scratch, { recursive: true, force: true }));
  const shell = await serveShell(t, scratch);
  const firstVault = await startVault(t, join(scratch, 'first-vault'), shell.origin);
  const { receiver, receiverProcess, peerProcess, ownerOptions, fingerprint } = firstVault;
  const page = await launchChrome(t, [`--ignore-certificate-errors-spki-list=${shell.trust}`,
    `--host-resolver-rules=MAP ${relayHost} ${loopback}`]);
  await page.navigate(shell.origin);
  await eventually(() => page.evaluate('Boolean(document.querySelector("#lan-key"))'), 'the LAN pairing form');

  function clickFallback() {
    return page.evaluate(`(() => {
      const retry = document.querySelector('#lan-retry');
      if (retry.hidden || retry.disabled) return false;
      retry.click();
      return true;
    })()`, { userGesture: true });
  }

  async function waitForBrowser(probe, description) {
    try {
      return await eventually(probe, description);
    } catch (error) {
      const state = await page.evaluate(`({
        connection: document.querySelector('#connection-status').textContent,
        tasks: [...document.querySelectorAll('[data-upload-state]')].map(row => row.textContent),
        requests: window.testRequests,
      })`);
      throw new Error(`${error.message}. Browser: ${JSON.stringify(state)}. Peer: ${peerProcess.output()}`, { cause: error });
    }
  }

  async function connect(vault, pin) {
    const fields = { 'lan-host': relayHost, 'lan-port': vault.relayPort, 'lan-key': vault.secret, 'key-pin': pin };
    await page.evaluate(`(() => {
      for (const [id, value] of Object.entries(${JSON.stringify(fields)})) {
        const field = document.getElementById(id);
        field.value = value;
        field.dispatchEvent(new Event('input', { bubbles: true }));
      }
      document.querySelector('#lan-connect').click();
    })()`, { userGesture: true });
    let clicked = false;
    const condition = pin === vault.fingerprint
      ? `document.querySelector('#connection-status').dataset.connectionState === 'connected' &&
        document.querySelector('#connection-status').dataset.expectedPin === ${JSON.stringify(pin)}`
      : `document.querySelector('#connection-status').textContent.includes('Key pin mismatch')`;
    await waitForBrowser(async () => {
      if (await page.evaluate(condition)) return true;
      if (!clicked) clicked = await clickFallback();
      return false;
    }, 'LAN session check');
  }

  await connect(firstVault, `${fingerprint[0] === '0' ? '1' : '0'}${fingerprint.slice(1)}`);
  await connect(firstVault, fingerprint);
  const visibleActions = await page.evaluate(`['connect', 'lan-connect', 'lan-retry'].filter(id =>
    document.getElementById(id).getClientRects().length > 0)`);
  assert.deepEqual(visibleActions, ['lan-connect'], 'a connected LAN app shows only its active pairing action');

  // Interrupt the data channel before the second PUT starts, after the first PUT has been acknowledged.
  await page.evaluate(`(() => {
    const send = RTCDataChannel.prototype.send;
    window.testChunkSends = [];
    window.testRequests = [];
    RTCDataChannel.prototype.send = function(data) {
      if (this.label === 'vault-upload-v1' && typeof data === 'string') {
        const {method, path} = JSON.parse(data);
        if (window.testRequests.length < 24) window.testRequests.push([method, path]);
        if (method === 'PUT') {
          if (path.endsWith('/chunks/1') && !window.testInterruptedUpload) {
            window.testInterruptedUpload = path.split('/')[2];
            this.close();
            throw new DOMException('Test disconnection', 'InvalidStateError');
          }
          window.testChunkSends.push(path);
        }
      }
      return send.call(this, data);
    };
  })()`);
  const original = bitmap(0x19);
  const edited = bitmap(0x37);
  const originalPath = join(scratch, 'test.bmp');
  const editedPath = join(scratch, 'edited', 'test.bmp');
  await writeFile(originalPath, original);
  await mkdir(join(scratch, 'edited'));
  await writeFile(editedPath, edited);
  await page.selectFiles('#file-picker', [originalPath]);
  const uploadID = await waitForBrowser(() => page.evaluate('window.testInterruptedUpload'), 'the interrupted upload');

  const status = await readUploadStatus(firstVault, uploadID);
  assert.ok(status.received.includes(0), 'the first chunk was durable across the disconnect');
  const verifiedIDs = () => page.evaluate(`Array.from(document.querySelectorAll('[data-upload-state="verified"]'),
    item => item.dataset.uploadId.toLowerCase())`);
  let resumeClick = false;
  await waitForBrowser(async () => {
    if ((await verifiedIDs()).includes(uploadID)) return true;
    if (!resumeClick) resumeClick = await clickFallback();
    return false;
  }, 'the resumed and verified upload');
  t.diagnostic(resumeClick ? 'Resume used the one-click fallback' : 'Resume was automatic');
  assert.deepEqual(await page.evaluate('window.testChunkSends'),
    [`/uploads/${uploadID}/chunks/0`, `/uploads/${uploadID}/chunks/1`]);

  await page.selectFiles('#file-picker', [editedPath]);
  const editID = await waitForBrowser(async () => (await verifiedIDs()).find(id => id !== uploadID), 'the verified edit');
  await page.selectFiles('#file-picker', [originalPath]);
  const repeatID = await waitForBrowser(async () => (await verifiedIDs()).find(id => id !== uploadID && id !== editID),
    'the verified unchanged selection');
  assert.deepEqual(await page.evaluate('window.testChunkSends.filter(path => path.includes(' +
    JSON.stringify(repeatID) + '))'), [], 'deduplication needs no repeat chunk writes');
  assert.equal(await page.evaluate(`performance.getEntriesByType('resource').some(entry =>
    new URL(entry.name).pathname.startsWith('/api/'))`), false, 'the LAN PWA sends no browser HTTP API requests');

  // Hold the local queue save after the first Vault creates an upload, before its first chunk is sent.
  const nextVault = await startVault(t, join(scratch, 'second-vault'), shell.origin);
  const pendingPath = join(scratch, 'pending.bmp');
  await writeFile(pendingPath, bitmap(0x53));
  await page.evaluate(`(() => {
    const put = IDBObjectStore.prototype.put;
    const complete = Object.getOwnPropertyDescriptor(IDBTransaction.prototype, 'oncomplete');
    let heldTransaction;
    IDBObjectStore.prototype.put = function(value, ...args) {
      if (!heldTransaction && this.name === 'tasks' && value.state === 'uploading') {
        heldTransaction = this.transaction;
        window.testHeldUpload = value.uploadId.toLowerCase();
      }
      return put.call(this, value, ...args);
    };
    Object.defineProperty(IDBTransaction.prototype, 'oncomplete', {
      ...complete,
      set(callback) {
        if (this !== heldTransaction) return complete.set.call(this, callback);
        complete.set.call(this, event => {
          window.testReleaseSave = () => {
            IDBObjectStore.prototype.put = put;
            Object.defineProperty(IDBTransaction.prototype, 'oncomplete', complete);
            callback.call(this, event);
          };
        });
      },
    });
  })()`);
  await page.selectFiles('#file-picker', [pendingPath]);
  const pendingID = await waitForBrowser(() => page.evaluate('window.testReleaseSave && window.testHeldUpload'),
    'the first Vault upload held before its first chunk');
  await connect(nextVault, nextVault.fingerprint);
  await page.evaluate('window.testReleaseSave()');
  await page.selectFiles('#file-picker', [originalPath]);
  await waitForBrowser(async () => (await verifiedIDs()).length === 4,
    'a new upload verified at the second Vault');
  assert.equal(await page.evaluate(`window.testChunkSends.some(path => path.includes(${JSON.stringify(pendingID)}))`),
    false, 'the in-flight upload from the first Vault must send no chunks on the second channel');
  assert.equal(await page.evaluate(`Array.from(document.querySelectorAll('[data-upload-id]')).find(row =>
    row.dataset.uploadId.toLowerCase() === ${JSON.stringify(pendingID)} && row.dataset.uploadState
  )?.dataset.uploadState`), 'waiting-credentials');

  await page.navigate('about:blank');
  await peerProcess.stop();
  await receiverProcess.stop();

  const objects = new Map();
  for (const [id, expected] of [[uploadID, original], [editID, edited], [repeatID, original]]) {
    const exportPath = join(scratch, `${id}.bmp`);
    const { stdout } = await run(receiver, ['export-lan', ...ownerOptions, id, exportPath, '--json'], { timeout: 10000 });
    assert.deepEqual(await readFile(exportPath), expected);
    const manifest = JSON.parse(stdout);
    assert.equal(manifest.uploadId.toLowerCase(), id);
    assert.equal(manifest.sha256, createHash('sha256').update(expected).digest('hex'));
    objects.set(id, manifest.objectId);
  }
  assert.equal(objects.get(repeatID), objects.get(uploadID));
  assert.notEqual(objects.get(editID), objects.get(uploadID));
});
