import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import { randomBytes, webcrypto } from "node:crypto";
import test from "node:test";
import { decryptEnvelope, derivePilotKeys, encryptEnvelope } from "./client/client.mjs";

const pythonPath = process.env.LAN_PILOT_PYTHON ?? "python3";
const peerPath = fileURLToPath(new URL("./peer.py", import.meta.url));
const pythonExchange = String.raw`
import base64, importlib.util, json, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).resolve().parent))
spec = importlib.util.spec_from_file_location("lan_peer", sys.argv[1])
peer = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = peer
spec.loader.exec_module(peer)
request = json.load(sys.stdin)
secret = base64.urlsafe_b64decode(request["secret"] + "==")
offer_plaintext = peer.decrypt_packet(secret, "offer", request["offer"])
answer = peer.encrypt_packet(secret, "answer", request["answer"].encode("utf-8"))
json.dump({"offer": offer_plaintext.decode("utf-8"), "answer": answer}, sys.stdout)
`;

test("WebCrypto and Python cryptography exchange offer and answer envelopes", async () => {
  const secret = randomBytes(32);
  const keys = await derivePilotKeys(secret, webcrypto);
  const offer = { version: 1, type: "offer", sdp: "v=0\r\n" };
  const answer = JSON.stringify({ version: 1, type: "answer", sdp: "v=0\r\na=setup:active\r\n" });

  const sealedOffer = await encryptEnvelope(offer, keys.offerKey, "offer", webcrypto);
  assert.deepEqual(Object.keys(sealedOffer).sort(), ["ciphertext", "iv"]);
  assert.match(sealedOffer.iv, /^(?:[A-Za-z0-9_-]{16})$/);
  assert.match(sealedOffer.ciphertext, /^(?:[A-Za-z0-9_-]+)$/);

  const result = spawnSync(pythonPath, ["-c", pythonExchange, peerPath], {
    encoding: "utf8",
    input: JSON.stringify({
      secret: secret.toString("base64url"),
      offer: sealedOffer,
      answer,
    }),
    maxBuffer: 1024 * 1024,
  });
  assert.equal(result.error, undefined, "Python cryptography helper did not start");
  assert.equal(result.status, 0, "Python cryptography rejected the client offer or failed to seal the answer");
  const python = JSON.parse(result.stdout);
  assert.equal(python.offer, JSON.stringify(offer));
  assert.deepEqual(await decryptEnvelope(python.answer, keys.answerKey, "answer", webcrypto), answer);
});
