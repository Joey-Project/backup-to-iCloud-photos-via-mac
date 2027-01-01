import test from "node:test";
import assert from "node:assert/strict";
import { LanApiTransport } from "../../tools/lan-signaling-pilot/client/client.mjs";

class Channel extends EventTarget {
  constructor() {
    super();
    this.readyState = "open";
    this.bufferedAmount = 0;
    this.sent = [];
    this.onHeader = null;
  }
  send(data) {
    this.sent.push(data);
    if (typeof data === "string") this.onHeader?.(JSON.parse(data));
  }
  close() {
    this.readyState = "closed";
    this.dispatchEvent(new Event("close"));
  }
  reply(value) {
    this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify(value) }));
  }
}

const ID = "11111111-1111-4111-8111-111111111111";

test("LAN transport sends a bounded request header and serializes requests", async () => {
  const channel = new Channel();
  const transport = new LanApiTransport({ uuid: () => ID, timeoutMs: 1000 });
  transport.attach(channel);
  channel.onHeader = header => setTimeout(() => channel.reply({ id: header.id, status: 200, body: { ownerId: "local-fixture" } }), 0);
  const response = await transport.request("GET", "/session");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ownerId: "local-fixture" });
  assert.deepEqual(JSON.parse(channel.sent[0]), { id: ID, method: "GET", path: "/session", size: 0 });

  let release;
  channel.onHeader = () => { release = () => channel.reply({ id: ID, status: 200, body: {} }); };
  const first = transport.request("GET", "/session");
  await new Promise(resolve => setTimeout(resolve, 0));
  await assert.rejects(transport.request("GET", "/session"), /Only one LAN request/);
  release();
  await first;
});

test("LAN chunk bodies are split into frames no larger than 16384 bytes", async () => {
  const channel = new Channel();
  const transport = new LanApiTransport({ uuid: () => ID, timeoutMs: 1000 });
  transport.attach(channel);
  channel.onHeader = header => setTimeout(() => channel.reply({ id: header.id, status: 200, body: { index: 0 } }), 0);
  const bytes = new Uint8Array(32769);
  await transport.request("PUT", `/uploads/${ID}/chunks/0`, new Blob([bytes]));
  assert.deepEqual(channel.sent.slice(1).map(frame => frame.byteLength), [16384, 16384, 1]);
});

test("LAN transport rejects invalid routes and mismatched replies", async () => {
  const channel = new Channel();
  const transport = new LanApiTransport({ uuid: () => ID, timeoutMs: 1000 });
  transport.attach(channel);
  await assert.rejects(transport.request("GET", "https://example.test/session"), /Invalid API route/);
  channel.onHeader = () => setTimeout(() => channel.reply({ id: "22222222-2222-4222-8222-222222222222", status: 200, body: {} }), 0);
  await assert.rejects(transport.request("GET", "/session"), /Mismatched LAN reply/);
});

test("LAN transport accepts the persisted upload status route", async () => {
  const channel = new Channel();
  const transport = new LanApiTransport({ uuid: () => ID, timeoutMs: 1000 });
  transport.attach(channel);
  channel.onHeader = header => setTimeout(() => channel.reply({ id: header.id, status: 200, body: { state: "RECEIVING" } }), 0);
  const response = await transport.request("GET", `/uploads/${ID}`);
  assert.equal(response.status, 200);
  assert.equal(JSON.parse(channel.sent[0]).path, `/uploads/${ID}`);
});

test("a request cannot move its unread chunk body onto a replacement channel", async () => {
  const firstChannel = new Channel();
  const secondChannel = new Channel();
  const transport = new LanApiTransport({ uuid: () => ID, timeoutMs: 1000 });
  transport.attach(firstChannel);
  let releaseBody;
  const body = new Blob([Uint8Array.of(0)]);
  body.arrayBuffer = () => new Promise(resolve => { releaseBody = () => resolve(Uint8Array.of(7).buffer); });
  const request = transport.request("PUT", `/uploads/${ID}/chunks/0`, body, firstChannel);
  await new Promise(resolve => setTimeout(resolve, 0));
  transport.attach(secondChannel);
  releaseBody();
  await assert.rejects(request, /channel changed while reading body/);
  assert.equal(firstChannel.sent.length, 1, "only the request header reached the original channel");
  assert.deepEqual(secondChannel.sent, [], "the old chunk body never reached the replacement Vault");
});
