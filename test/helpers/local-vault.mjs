import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { spawn, execFile } from 'node:child_process';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';

const run = promisify(execFile);
const api = '/api/local-v1';

export async function eventually(probe, description) {
  for (let attempt = 0; attempt < 100; attempt++) {
    const result = await probe();
    if (result) return result;
    await delay(100);
  }
  throw new Error(`Timed out waiting for ${description}`);
}

export async function createLocalVault(t) {
  const binary = resolve(process.env.VAULT_RECEIVER_BIN);
  const scratch = await mkdtemp(join(tmpdir(), 'photo-vault-test-'));
  let origin;
  let receiver;

  async function stop(signal = 'SIGTERM') {
    if (!receiver?.pid || receiver.exitCode !== null || receiver.signalCode !== null) return;
    const exited = once(receiver, 'exit');
    receiver.kill(signal);
    const deadline = setTimeout(() => receiver.kill('SIGKILL'), 3000);
    try {
      await exited;
    } finally {
      clearTimeout(deadline);
    }
  }

  t.after(async () => {
    await stop();
    await rm(scratch, { recursive: true, force: true });
  });

  const token = randomBytes(32).toString('hex');
  const options = {
    cwd: scratch,
    env: {
      PATH: process.env.PATH,
      VAULT_ROOT: join(scratch, 'vault'),
      VAULT_WEB_ROOT: resolve(process.env.VAULT_WEB_ROOT ?? 'web/dist'),
      VAULT_MOCK_TOKEN: token,
    },
  };

  function request(route, { auth = true, headers, ...init } = {}) {
    const requestHeaders = new Headers(headers);
    if (auth) requestHeaders.set('Authorization', `Bearer ${token}`);
    return fetch(`${origin}${api}${route}`, {
      ...init,
      headers: requestHeaders,
      cache: 'no-store',
      signal: AbortSignal.timeout(5000),
    });
  }

  async function start({ port } = {}) {
    let output = '';
    origin = undefined;
    const childOptions = {
      ...options,
      env: { ...options.env, ...(port === undefined ? {} : { VAULT_PORT: String(port) }) },
    };
    receiver = spawn(binary, ['serve'], { ...childOptions, stdio: ['ignore', 'pipe', 'ignore'] });
    receiver.stdout.setEncoding('utf8').on('data', (chunk) => {
      output = (output + chunk).slice(-4096);
    });
    await once(receiver, 'spawn');
    return eventually(async () => {
      if (receiver.exitCode !== null || receiver.signalCode !== null) {
        throw new Error(`VaultReceiver exited during startup (${receiver.exitCode ?? receiver.signalCode})`);
      }
      try {
        const fingerprint = output.match(/^PUBLIC_KEY_SHA256=([a-f0-9]{64})$/m)?.[1];
        const listening = output.match(/^LISTENING=(http:\/\/127\.0\.0\.1:[1-9][0-9]{0,4})$/m)?.[1];
        if (!fingerprint || !listening) return false;
        origin = listening;
        const response = await request('/session');
        return response.ok && { ...await response.json(), fingerprint };
      } catch (error) {
        if (error.cause?.code !== 'ECONNREFUSED' && error.cause?.code !== 'UND_ERR_SOCKET') throw error;
        return false;
      }
    }, 'VaultReceiver');
  }

  async function exportOriginal(uploadId, filename) {
    const destination = join(scratch, filename);
    const { stdout } = await run(binary, ['export', uploadId, destination], { ...options, timeout: 10000 });
    if (stdout !== 'EXPORTED\n') throw new Error('Unexpected legacy export response');
    return destination;
  }

  async function exportWithManifest(uploadId, filename) {
    const destination = join(scratch, filename);
    const { stdout } = await run(binary, ['export', uploadId, destination, '--json'], { ...options, timeout: 10000 });
    return { destination, manifest: JSON.parse(stdout) };
  }

  return { get origin() { return origin; }, token, scratch, request, start, stop, exportOriginal, exportWithManifest };
}
