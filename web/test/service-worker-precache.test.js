import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import test from "node:test";

const indexPath = new URL("../dist/index.html", import.meta.url);
const serviceWorkerPath = new URL("../dist/service-worker.js", import.meta.url);

test("built service worker precaches the actual app JavaScript and CSS", () => {
  assert.ok(existsSync(indexPath), "pretest should build dist/index.html");
  assert.ok(existsSync(serviceWorkerPath), "pretest should generate dist/service-worker.js");
  const html = readFileSync(indexPath, "utf8");
  const serviceWorker = readFileSync(serviceWorkerPath, "utf8");
  const shellMatch = serviceWorker.match(/const SHELL_FILES = (\[[\s\S]*?\]);/);
  assert.ok(shellMatch, "the built worker must contain its explicit shell manifest");
  const shellFiles = JSON.parse(shellMatch[1]);
  const linkedAppAssets = [...html.matchAll(/(?:src|href)="(\.\/assets\/[^\"]+\.(?:js|css))"/g)]
    .map((match) => match[1]);

  assert.ok(linkedAppAssets.some((fileName) => fileName.endsWith(".js")));
  assert.ok(linkedAppAssets.some((fileName) => fileName.endsWith(".css")));
  for (const fileName of [
    "./index.html",
    ...linkedAppAssets,
    "./manifest.webmanifest",
    "./icons/icon-192.png",
    "./icons/icon-512.png",
    "./icons/apple-touch-icon.png",
  ]) {
    assert.ok(shellFiles.includes(fileName), `${fileName} must be precached`);
    assert.ok(existsSync(new URL(`../dist/${fileName.slice(2)}`, import.meta.url)), `${fileName} must exist in dist`);
  }
  assert.match(serviceWorker, /const CACHE_VERSION = "[a-f0-9]{16}";/);
  assert.match(serviceWorker, /requestUrl\.pathname\.startsWith\(apiPath\) \|\| request\.headers\.has\("authorization"\)/);
  assert.match(serviceWorker, /requestUrl\.origin === scopeUrl\.origin/);
  assert.ok(shellFiles.every((fileName) => !fileName.includes("/api/")));
});
