// Tests for scripts/stamp_sw.mjs. Run: node --test scripts/sw/test/*.test.mjs
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, test } from 'node:test';
import vm from 'node:vm';

import { CLEANUP_WORKER, cleanup, makeBuildDir, runStamp, stampOrThrow } from './harness.mjs';

const dirs = [];
function build(overrides) {
  const dir = makeBuildDir(overrides);
  dirs.push(dir);
  return dir;
}
afterEach(() => {
  while (dirs.length) cleanup(dirs.pop());
});

// Reads VERSION and PRECACHE out of a stamped sw.js without running it.
function stampedConstants(dir) {
  const source = readFileSync(join(dir, 'sw.js'), 'utf8');
  const version = source.match(/const VERSION = '([^']*)';/)[1];
  const precache = JSON.parse(source.match(/const PRECACHE = (\[.*?\]);\n/s)[1]);
  return { source, version, precache };
}

const sha = (data) => createHash('sha256').update(data).digest('hex');

describe('stamp_sw.mjs', () => {
  test('writes a 16-hex version and the precache manifest into sw.js', () => {
    const dir = build();
    const out = stampOrThrow(dir);
    const { source, version, precache } = stampedConstants(dir);
    assert.match(version, /^[0-9a-f]{16}$/);
    assert.match(out, new RegExp(`version ${version}, ${precache.length} files, precache [0-9.]+ MiB`));
    assert.ok(!source.includes('__SW_PRECACHE__'));
    // The stamped worker is valid JavaScript.
    assert.doesNotThrow(() => new vm.Script(source));
    // Sorted list.
    const urls = precache.map((e) => e.url);
    assert.deepEqual(urls, [...urls].sort());
  });

  test('precaches the app shell, build assets and local CanvasKit only', () => {
    const dir = build();
    stampOrThrow(dir);
    const urls = stampedConstants(dir).precache.map((e) => e.url);
    for (const wanted of [
      'index.html',
      'main.dart.js',
      'flutter_bootstrap.js',
      'manifest.json',
      'icons/Icon-192.png',
      'assets/NOTICES',
      'assets/fonts/MaterialIcons-Regular.otf',
      'assets/assets/fonts/Roboto-Regular.ttf',
      'canvaskit/canvaskit.js',
      'canvaskit/canvaskit.wasm',
      'canvaskit/chromium/canvaskit.js',
      'canvaskit/chromium/canvaskit.wasm',
    ]) {
      assert.ok(urls.includes(wanted), `${wanted} must be precached`);
    }
    for (const unwanted of [
      'sw.js',
      'flutter_service_worker.js',
      '.last_build_id',
      'main.dart.js.map',
      'canvaskit/canvaskit.js.symbols',
      'canvaskit/skwasm.js',
      'canvaskit/skwasm.wasm',
      'canvaskit/skwasm_heavy.wasm',
      'canvaskit/wimp.wasm',
    ]) {
      assert.ok(!urls.includes(unwanted), `${unwanted} must not be precached`);
    }
    for (const url of urls) assert.ok(!url.startsWith('/'), `${url} is relative to the scope`);
  });

  test('manifest hashes match the file contents', () => {
    const dir = build();
    stampOrThrow(dir);
    for (const { url, sha256 } of stampedConstants(dir).precache) {
      assert.equal(sha256, sha(readFileSync(join(dir, url))), url);
    }
  });

  test('replaces flutter_service_worker.js with the cleanup worker', () => {
    const dir = build();
    stampOrThrow(dir);
    assert.equal(
      readFileSync(join(dir, 'flutter_service_worker.js'), 'utf8'),
      readFileSync(CLEANUP_WORKER, 'utf8'),
    );
  });

  test('also writes the cleanup worker when the build has no flutter_service_worker.js', () => {
    const dir = build({ 'flutter_service_worker.js': null });
    stampOrThrow(dir);
    assert.equal(
      readFileSync(join(dir, 'flutter_service_worker.js'), 'utf8'),
      readFileSync(CLEANUP_WORKER, 'utf8'),
    );
  });

  test('the version is deterministic and changes with any precached file', () => {
    const a = build();
    const b = build();
    const c = build({ 'main.dart.js': 'console.log("main v2");' });
    const d = build({ 'assets/NOTICES': 'other notices' });
    for (const dir of [a, b, c, d]) stampOrThrow(dir);
    const [va, vb, vc, vd] = [a, b, c, d].map((dir) => stampedConstants(dir).version);
    assert.equal(va, vb);
    assert.notEqual(va, vc);
    assert.notEqual(va, vd);
    assert.notEqual(vc, vd);
  });

  test('files outside the precache do not change the version', () => {
    const a = build();
    const b = build({ '.last_build_id': 'different', 'main.dart.js.map': '{"x":1}' });
    stampOrThrow(a);
    stampOrThrow(b);
    assert.equal(stampedConstants(a).version, stampedConstants(b).version);
  });

  test('refuses to stamp twice', () => {
    const dir = build();
    stampOrThrow(dir);
    const before = readFileSync(join(dir, 'sw.js'), 'utf8');
    const second = runStamp(dir);
    assert.equal(second.status, 1);
    assert.match(second.stderr, /already stamped/);
    assert.equal(readFileSync(join(dir, 'sw.js'), 'utf8'), before);
  });

  test('fails without sw.js, index.html or main.dart.js', () => {
    for (const missing of ['sw.js', 'index.html', 'main.dart.js']) {
      const dir = build();
      rmSync(join(dir, missing));
      const result = runStamp(dir);
      assert.equal(result.status, 1, `missing ${missing}`);
      assert.match(result.stderr, /stamp_sw:/);
    }
  });

  test('fails without an argument', () => {
    const result = runStamp(undefined);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /usage/);
  });

  test('fails when the sw.js template lost its placeholders', () => {
    const dir = build();
    writeFileSync(join(dir, 'sw.js'), "const VERSION = 'x';\n");
    const result = runStamp(dir);
    assert.equal(result.status, 1);
  });
});
