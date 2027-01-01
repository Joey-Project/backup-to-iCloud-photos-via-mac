import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { randomBytes } from "node:crypto";

const appOrigin = "https://vault-pilot.example";
const html = readFileSync(new URL("./bridge.html", import.meta.url), "utf8");
const script = html.split("<script>")[1].split("</script>")[0].replace("__APP_ORIGIN__", appOrigin);

test("only the recorded HTTPS opener can relay one encrypted offer", async () => {
  const messages = [];
  const requests = [];
  const listeners = new Map();
  const status = {};
  const close = { addEventListener() {} };
  const challenge = randomBytes(32).toString("base64url");
  const offer = { iv: randomBytes(12).toString("base64url"), ciphertext: randomBytes(32).toString("base64url") };
  const answer = { iv: randomBytes(12).toString("base64url"), ciphertext: randomBytes(32).toString("base64url") };
  const opener = { postMessage: (message, target) => messages.push({ message, target }) };
  let closed = false;

  runInNewContext(script, {
    AbortSignal,
    document: { querySelector: (selector) => selector === "#status" ? status : close },
    window: {
      opener,
      close: () => { closed = true; },
      addEventListener: (name, handler) => listeners.set(name, handler),
      removeEventListener: (name) => listeners.delete(name),
    },
    fetch: async (path, options) => {
      requests.push({ path, options });
      return { ok: true, json: async () => path === "/challenge" ? { challenge } : answer };
    },
  });
  await new Promise(setImmediate);
  assert.equal(messages[0].message.kind, "ready");
  assert.equal(messages[0].message.challenge, challenge);
  assert.equal(messages[0].target, appOrigin);

  const send = (origin, source) => listeners.get("message")?.({
    origin,
    source,
    data: { kind: "offer", envelope: { ...offer, irrelevant: "not forwarded" } },
  });
  await send("https://untrusted.example", opener);
  await send(appOrigin, {});
  assert.equal(requests.length, 1);
  await send(appOrigin, opener);
  await send(appOrigin, opener);
  assert.equal(requests.length, 2);
  assert.equal(requests[1].path, "/offer");
  assert.equal(requests[1].options.credentials, "omit");
  assert.equal(requests[1].options.cache, "no-store");
  assert.deepEqual(JSON.parse(requests[1].options.body), offer);
  assert.equal(messages[1].message.kind, "answer");
  assert.equal(messages[1].message.envelope, answer);
  assert.equal(messages[1].target, appOrigin);
  assert.equal(closed, true);
});
