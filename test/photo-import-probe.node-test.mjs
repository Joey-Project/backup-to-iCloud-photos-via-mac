import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const probe = process.env.PHOTO_IMPORT_PROBE_BIN;
const fixture = readFileSync(new URL('./fixtures/photo-import-probe.png', import.meta.url));
const otherPNG = readFileSync(new URL('../web/public/icons/icon-512.png', import.meta.url));
const testAccount = 'photovault-test';
const exportManifest = {
  uploadId: '60adc8f7-f9b0-425f-a18d-35073775acde',
  objectId: 'f86edd16-ff59-4d56-98d9-2c0c16fd48be',
  sha256: createHash('sha256').update(otherPNG).digest('hex'),
  size: otherPNG.length,
};

function invoke(args, input, env = process.env) {
  const result = spawnSync(probe, args, { input, env, encoding: 'utf8', timeout: 8000 });
  assert.ifError(result.error);
  assert.equal(result.signal, null);
  return { exitCode: result.status, result: JSON.parse(result.stdout) };
}

test('signed CLI verifies the recovered PNG from standard input', { skip: !probe }, () => {
  const outcome = invoke(['--verify-fixture'], fixture);

  assert.equal(outcome.exitCode, 0);
  assert.equal(outcome.result.status, 'VERIFIED');
  assert.equal(outcome.result.bytes, 475);
  assert.equal(outcome.result.sha256, 'd5a71e8d89040b8861be4ccb7e224beaafbc691a8b0920176a39018dd471d70f');
});

test('signed CLI rejects truncated, changed, and oversized inputs', { skip: !probe }, () => {
  const changed = Buffer.from(fixture);
  changed[changed.length - 1] ^= 1;

  for (const input of [fixture.subarray(1), changed, Buffer.concat([fixture, Buffer.from([0])])]) {
    const outcome = invoke(['--verify-fixture'], input);
    assert.equal(outcome.exitCode, 65);
    assert.equal(outcome.result.status, 'ERROR');
  }
});

test('signed CLI verifies an exported original and rejects mismatched bytes or metadata', { skip: !probe }, () => {
  const argumentsFor = value => ['--verify-export', JSON.stringify(value)];
  const outcome = invoke(argumentsFor(exportManifest), otherPNG);
  assert.equal(outcome.exitCode, 0);
  assert.deepEqual(outcome.result, { ...exportManifest, command: 'verify-export', status: 'VERIFIED' });

  const changed = Buffer.from(otherPNG);
  changed[changed.length - 1] ^= 1;
  const cases = [
    [exportManifest, changed],
    [exportManifest, otherPNG.subarray(1)],
    [exportManifest, Buffer.concat([otherPNG, Buffer.of(0)])],
    [{ ...exportManifest, objectId: 'invalid' }, otherPNG],
  ];
  for (const [metadata, input] of cases) {
    const rejected = invoke(argumentsFor(metadata), input);
    assert.equal(rejected.exitCode, 65);
    assert.equal(rejected.result.status, 'ERROR');
  }
});

test('Photos CLI commands reject an unrelated operating-system account', { skip: !probe }, (t) => {
  const currentAccount = execFileSync('/usr/bin/id', ['-un'], { encoding: 'utf8' }).trim();
  if (currentAccount === testAccount) {
    t.skip('Run the account guard check from the build account');
    return;
  }
  const spoofed = { ...process.env, USER: testAccount, LOGNAME: testAccount };
  for (const args of [
    ['--authorize-photos'],
    ['--import-fixture', '60adc8f7-f9b0-425f-afe1-35073775acde'],
    ['--import-export', JSON.stringify(exportManifest)],
  ]) {
    const outcome = invoke(args, fixture, spoofed);
    assert.equal(outcome.exitCode, 77);
    assert.equal(outcome.result.status, 'ERROR');
  }
});
