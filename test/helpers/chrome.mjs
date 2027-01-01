import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export async function launchChrome(t, extraSwitches = []) {
  const profile = await mkdtemp(join(tmpdir(), 'photo-vault-chrome-'));
  const browser = spawn(process.env.CHROME_BINARY, [
    '--headless', '--enable-automation', '--mute-audio', '--disable-background-networking',
    '--disable-extensions', '--no-first-run', '--no-default-browser-check', '--no-proxy-server',
    '--remote-debugging-pipe', `--user-data-dir=${profile}`, ...extraSwitches, 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] });
  const output = browser.stdio[4];
  const input = browser.stdio[3];

  t.after(async () => {
    if (browser.pid && browser.exitCode === null && browser.signalCode === null) {
      const exited = once(browser, 'exit');
      browser.kill('SIGTERM');
      const deadline = setTimeout(() => browser.kill('SIGKILL'), 3000);
      try {
        await exited;
      } finally {
        clearTimeout(deadline);
      }
    }
    await rm(profile, { recursive: true, force: true });
  });

  const pending = new Map();
  let sequence = 0;
  let buffered = '';
  output.setEncoding('utf8');
  output.on('data', (data) => {
    buffered += data;
    let cursor;
    while ((cursor = buffered.indexOf('\0')) >= 0) {
      const event = JSON.parse(buffered.slice(0, cursor));
      buffered = buffered.slice(cursor + 1);
      pending.get(event.id)?.(event);
    }
  });

  function command(method, params = {}, sessionId) {
    const id = ++sequence;
    return new Promise((resolve, reject) => {
      const timeout = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`DevTools timed out during ${method}`));
      }, 8000);
      pending.set(id, (event) => {
        pending.delete(id);
        clearTimeout(timeout);
        if (event.error) reject(new Error(`${method}: ${event.error.message}`));
        else resolve(event.result);
      });
      input.write(`${JSON.stringify({ id, method, params, sessionId })}\0`, (error) => {
        if (!error) return;
        pending.delete(id);
        clearTimeout(timeout);
        reject(error);
      });
    });
  }

  await once(browser, 'spawn');
  const { arguments: switches } = await command('Browser.getBrowserCommandLine');
  assert.ok(switches.includes('--mute-audio'), 'Chrome audio must be muted before navigation');
  const { targetId } = await command('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await command('Target.attachToTarget', { targetId, flatten: true });

  return {
    async navigate(url) {
      const { errorText } = await command('Page.navigate', { url }, sessionId);
      assert.equal(errorText, undefined);
    },

    async evaluate(expression, { userGesture = false } = {}) {
      const { result, exceptionDetails } = await command('Runtime.evaluate', {
        expression, awaitPromise: true, returnByValue: true, userGesture,
      }, sessionId);
      assert.equal(exceptionDetails, undefined, exceptionDetails?.text);
      return result.value;
    },

    async selectFiles(selector, files) {
      const { root } = await command('DOM.getDocument', {}, sessionId);
      const { nodeId } = await command('DOM.querySelector', { nodeId: root.nodeId, selector }, sessionId);
      assert.notEqual(nodeId, 0, `No file input at ${selector}`);
      await command('DOM.setFileInputFiles', { nodeId, files }, sessionId);
    },
  };
}
