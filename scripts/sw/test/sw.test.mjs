// Behaviour tests for web/sw.js (stamped by scripts/stamp_sw.mjs) and the
// legacy cleanup worker, run in a fake ServiceWorkerGlobalScope.
// Run: node --test scripts/sw/test/*.test.mjs
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { after, beforeEach, describe, test } from 'node:test';

import {
  CLEANUP_WORKER,
  FakeCacheStorage,
  FakeServer,
  ORIGIN,
  SW_TEMPLATE,
  cleanup,
  loadWorker,
  makeBuildDir,
  req,
  stampOrThrow,
} from './harness.mjs';

function filesOf(dir) {
  const out = {};
  const walk = (d) => {
    for (const name of readdirSync(d)) {
      const full = join(d, name);
      if (statSync(full).isDirectory()) walk(full);
      else out[relative(dir, full).split(sep).join('/')] = readFileSync(full);
    }
  };
  walk(dir);
  return out;
}

// Two stamped builds that differ only in main.dart.js and index.html.
const v1Dir = makeBuildDir();
const v2Dir = makeBuildDir({
  'main.dart.js': 'console.log("main v2");',
  'index.html': '<!DOCTYPE html><html><body>v2</body></html>',
  // A file that v2 removed (rsync --delete).
  'canvaskit/chromium/canvaskit.wasm': null,
});
stampOrThrow(v1Dir);
stampOrThrow(v2Dir);
const V1 = filesOf(v1Dir);
const V2 = filesOf(v2Dir);
after(() => {
  cleanup(v1Dir);
  cleanup(v2Dir);
});

const versionOf = (files) => files['sw.js'].toString().match(/const VERSION = '([^']*)';/)[1];
const CACHE_V1 = `pl-app-${versionOf(V1)}`;
const CACHE_V2 = `pl-app-${versionOf(V2)}`;
const precacheOf = (files) =>
  JSON.parse(files['sw.js'].toString().match(/const PRECACHE = (\[.*?\]);\n/s)[1]);

let server;
let storage;
beforeEach(() => {
  server = new FakeServer(V1);
  storage = new FakeCacheStorage();
});

function worker(files = V1, options = {}) {
  return loadWorker(files['sw.js'].toString(), { server, cacheStorage: storage, ...options });
}

async function installed(files = V1, options = {}) {
  const w = worker(files, options);
  await w.install();
  await w.activate();
  server.requests.length = 0;
  return w;
}

async function bodyOf(responsePromise) {
  const response = await responsePromise;
  return { status: response.status, text: await response.text(), type: response.headers.get('content-type') };
}

describe('sw.js install', () => {
  test('precaches every manifest entry into pl-app-<version>', async () => {
    const w = worker();
    await w.install();
    assert.deepEqual(await storage.keys(), [CACHE_V1]);
    const cache = await storage.open(CACHE_V1);
    const keys = await cache.keys();
    const expected = precacheOf(V1).map((e) => new URL(e.url, `${ORIGIN}/`).href);
    assert.deepEqual(keys.sort(), expected.sort());
    for (const { url } of precacheOf(V1)) {
      const hit = await cache.match(`${ORIGIN}/${url}`);
      assert.equal(Buffer.from(await hit.arrayBuffer()).toString(), V1[url].toString(), url);
    }
    // Every precache fetch bypasses the HTTP cache.
    assert.ok(server.requests.every((r) => r.init.cache === 'reload'));
  });

  test('first install takes over at once; an update waits for SKIP_WAITING', async () => {
    const first = worker();
    await first.install();
    assert.equal(first.calls.skipWaiting, 1);

    const update = worker(V1, { registration: { active: { scriptURL: `${ORIGIN}/sw.js` } } });
    await update.install();
    assert.equal(update.calls.skipWaiting, 0);
    await update.message({ type: 'SKIP_WAITING' });
    assert.equal(update.calls.skipWaiting, 1);
    await update.message({ type: 'something else' });
    await update.message(null);
    assert.equal(update.calls.skipWaiting, 1);
  });

  test('replaces a legacy flutter_service_worker.js at once', async () => {
    const w = worker(V1, {
      registration: { active: { scriptURL: `${ORIGIN}/flutter_service_worker.js` } },
    });
    await w.install();
    assert.equal(w.calls.skipWaiting, 1);
  });

  test('fails when the server answers a deleted file with the index.html fallback', async () => {
    // Deploy of v2 raced the install of v1: v1 files are gone, nginx answers
    // them with index.html and 200.
    server.files = { ...V1 };
    delete server.files['main.dart.js'];
    const w = worker();
    await assert.rejects(w.install(), /main\.dart\.js/);
    assert.deepEqual(await storage.keys(), [], 'no half-filled cache is left');
    assert.equal(w.calls.skipWaiting, 0);
  });

  test('fails on a hash mismatch (file replaced mid-deploy)', async () => {
    server.files = { ...V1, 'main.dart.js': 'console.log("main v2");' };
    await assert.rejects(worker().install(), /hash mismatch/);
    assert.deepEqual(await storage.keys(), []);
  });

  test('fails on a non-ok response and while offline', async () => {
    server.status = 404;
    await assert.rejects(worker().install());
    assert.deepEqual(await storage.keys(), []);
    server.status = null;
    server.offline = true;
    await assert.rejects(worker().install());
    assert.deepEqual(await storage.keys(), []);
  });

  test('a failed v2 install keeps the v1 cache', async () => {
    await installed(V1);
    server.files = { ...V2, 'main.dart.js': 'truncated' };
    const w2 = worker(V2, { registration: { active: { scriptURL: `${ORIGIN}/sw.js` } } });
    await assert.rejects(w2.install());
    assert.deepEqual(await storage.keys(), [CACHE_V1]);
  });
});

describe('sw.js activate', () => {
  test('deletes older pl-app-* and legacy Flutter caches only', async () => {
    for (const name of [
      'pl-app-0000000000000000',
      'pl-app-old',
      'flutter-app-cache',
      'flutter-temp-cache',
      'flutter-app-manifest',
      'someone-elses-cache',
      'pl-other',
    ]) {
      await storage.open(name);
    }
    const w = worker();
    await w.install();
    await w.activate();
    assert.deepEqual((await storage.keys()).sort(), [CACHE_V1, 'pl-other', 'someone-elses-cache']);
    assert.equal(w.calls.claim, 1);
  });

  test('v2 activation removes the v1 cache', async () => {
    await installed(V1);
    server.files = { ...V2 };
    const w2 = worker(V2, { registration: { active: { scriptURL: `${ORIGIN}/sw.js` } } });
    await w2.install();
    assert.deepEqual((await storage.keys()).sort(), [CACHE_V1, CACHE_V2].sort());
    await w2.activate();
    assert.deepEqual(await storage.keys(), [CACHE_V2]);
  });
});

describe('sw.js fetch bypass', () => {
  const bypassed = [
    ['POST', req('/rest/v1/nodes', { method: 'POST' })],
    ['non-GET to an app path', req('/main.dart.js', { method: 'PUT' })],
    ['HEAD', req('/index.html', { method: 'HEAD' })],
    ['Range', req('/canvaskit/canvaskit.wasm', { headers: { range: 'bytes=0-10' } })],
    ['cross-origin Sentry', req('https://o1.ingest.sentry.io/api/1/envelope/')],
    ['cross-origin fonts', req('https://fonts.gstatic.com/s/roboto/v1/x.woff2')],
    ['cross-origin CDN', req('https://www.gstatic.com/flutter-canvaskit/abc/canvaskit.js')],
    ['other port same host', req('https://app.example:8443/main.dart.js')],
    ['auth', req('/auth/v1/token?grant_type=password')],
    ['auth navigation (OAuth callback)', req('/auth/v1/callback', { mode: 'navigate' })],
    ['rest', req('/rest/v1/nodes?select=*')],
    ['storage', req('/storage/v1/object/public/x.png')],
    ['realtime', req('/realtime/v1/websocket')],
    ['functions', req('/functions/v1/hello')],
    ['beaver root', req('/beaver', { mode: 'navigate' })],
    ['beaver navigation', req('/beaver/', { mode: 'navigate' })],
    ['beaver asset', req('/beaver/main.dart.js')],
    ['sw.js', req('/sw.js')],
    ['legacy worker', req('/flutter_service_worker.js')],
  ];
  for (const [name, request] of bypassed) {
    test(`does not handle ${name}`, async () => {
      const w = await installed();
      assert.equal(w.fetch(request), null);
      assert.equal(server.requests.length, 0);
    });
  }

  test('handles same-origin app paths that only look like bypass paths', async () => {
    const w = await installed();
    assert.notEqual(w.fetch(req('/main.dart.js')), null);
    assert.notEqual(w.fetch(req('/assets/auth/icon.png')), null);
  });
});

describe('sw.js assets (cache-first)', () => {
  test('serves precached files without the network', async () => {
    const w = await installed();
    server.offline = true;
    const r = await bodyOf(w.fetch(req('/main.dart.js')));
    assert.equal(r.text, V1['main.dart.js'].toString());
    assert.equal(server.requests.length, 0);
  });

  test('ignores the query string', async () => {
    const w = await installed();
    server.offline = true;
    const r = await bodyOf(w.fetch(req('/main.dart.js?v=123')));
    assert.equal(r.text, V1['main.dart.js'].toString());
  });

  test('a v1 page keeps getting v1 files after rsync --delete deployed v2', async () => {
    const w = await installed(V1);
    server.files = { ...V2 }; // chromium canvaskit.wasm is gone on the server
    const wasm = await bodyOf(w.fetch(req('/canvaskit/chromium/canvaskit.wasm')));
    assert.equal(wasm.text, V1['canvaskit/chromium/canvaskit.wasm'].toString());
    assert.equal(wasm.type, 'application/wasm');
    const main = await bodyOf(w.fetch(req('/main.dart.js')));
    assert.equal(main.text, V1['main.dart.js'].toString());
    assert.equal(server.requests.length, 0);
  });

  test('never stores the index.html fallback for a missing asset', async () => {
    const w = await installed();
    const r = await bodyOf(w.fetch(req('/main.dart.js_1.part.js')));
    assert.equal(r.type, 'text/html', 'the response itself is passed through');
    const cache = await storage.open(CACHE_V1);
    assert.equal(await cache.match(`${ORIGIN}/main.dart.js_1.part.js`), undefined);
  });

  test('never stores a non-ok response', async () => {
    const w = await installed();
    server.files['late.js'] = 'late';
    server.status = 503;
    const r = await bodyOf(w.fetch(req('/late.js')));
    assert.equal(r.status, 503);
    const cache = await storage.open(CACHE_V1);
    assert.equal(await cache.match(`${ORIGIN}/late.js`), undefined);
  });

  test('stores a real static file fetched on a miss, in this version cache', async () => {
    const w = await installed();
    server.files['assets/extra.png'] = 'PNGX';
    await bodyOf(w.fetch(req('/assets/extra.png')));
    server.offline = true;
    const r = await bodyOf(w.fetch(req('/assets/extra.png')));
    assert.equal(r.text, 'PNGX');
    assert.deepEqual(await storage.keys(), [CACHE_V1]);
  });

  test('does not store dynamic same-origin responses without a static extension', async () => {
    const w = await installed();
    server.files['api/data'] = 'dynamic';
    await bodyOf(w.fetch(req('/api/data')));
    const cache = await storage.open(CACHE_V1);
    assert.equal(await cache.match(`${ORIGIN}/api/data`), undefined);
  });

  test('a failed cache write (quota) still returns the network response', async () => {
    const w = await installed();
    server.files['assets/big.png'] = 'BIGPNG';
    const cache = await storage.open(CACHE_V1);
    cache.put = async () => {
      throw new DOMException('Quota exceeded', 'QuotaExceededError');
    };
    const r = await bodyOf(w.fetch(req('/assets/big.png')));
    assert.equal(r.status, 200);
    assert.equal(r.text, 'BIGPNG');
    assert.equal(await cache.match(`${ORIGIN}/assets/big.png`), undefined);
  });

  test('offline miss fails like the network would', async () => {
    const w = await installed();
    server.offline = true;
    await assert.rejects(w.fetch(req('/not-precached.js')));
  });
});

describe('sw.js navigations (network-first)', () => {
  test('online: returns the network response and does not cache it', async () => {
    const w = await installed();
    server.files = { ...V2 };
    const r = await bodyOf(w.fetch(req('/', { mode: 'navigate' })));
    assert.equal(r.text, V2['index.html'].toString());
    const cache = await storage.open(CACHE_V1);
    const cachedIndex = await cache.match(`${ORIGIN}/index.html`);
    assert.equal(await cachedIndex.text(), V1['index.html'].toString(), 'cache keeps v1 index');
    assert.equal(await cache.match(`${ORIGIN}/`), undefined);
  });

  test('offline: falls back to the cached index.html for any app route', async () => {
    const w = await installed();
    server.offline = true;
    for (const path of ['/', '/index.html', '/some/deep/route?x=1']) {
      const r = await bodyOf(w.fetch(req(path, { mode: 'navigate' })));
      assert.equal(r.text, V1['index.html'].toString(), path);
      assert.equal(r.type, 'text/html');
    }
  });

  test('server error: falls back to the cached index.html', async () => {
    const w = await installed();
    server.status = 502;
    const r = await bodyOf(w.fetch(req('/', { mode: 'navigate' })));
    assert.equal(r.status, 200);
    assert.equal(r.text, V1['index.html'].toString());
  });

  test('a 4xx answer is passed through', async () => {
    const w = await installed();
    server.status = 404;
    const r = await bodyOf(w.fetch(req('/', { mode: 'navigate' })));
    assert.equal(r.status, 404);
  });

  test('hanging network: falls back to the cache after the timeout', async () => {
    const fastTimers = {
      setTimeout: (fn) => setTimeout(fn, 5),
      clearTimeout: (id) => clearTimeout(id),
    };
    const w = await installed(V1, { timers: fastTimers });
    server.hang = true;
    const r = await bodyOf(w.fetch(req('/', { mode: 'navigate' })));
    assert.equal(r.text, V1['index.html'].toString());
  });

  test('slow network and no cached index: waits for the same request, no duplicate', async () => {
    const fastTimers = {
      setTimeout: (fn) => setTimeout(fn, 5),
      clearTimeout: (id) => clearTimeout(id),
    };
    await installed(V1, { timers: fastTimers });
    await storage.delete(CACHE_V1);
    const realFetch = server.fetch;
    let release;
    const gate = new Promise((resolve) => {
      release = resolve;
    });
    server.fetch = async (...args) => {
      const pending = realFetch(...args);
      await gate;
      return pending;
    };
    const w = loadWorker(V1['sw.js'].toString(), { server, cacheStorage: storage, timers: fastTimers });
    const responded = w.fetch(req('/', { mode: 'navigate' }));
    await new Promise((resolve) => setTimeout(resolve, 30)); // past the timeout
    release();
    const r = await bodyOf(responded);
    assert.equal(r.status, 200);
    assert.equal(r.text, V1['index.html'].toString());
    assert.equal(server.requests.length, 1, 'one navigation request, not a second fetch');
  });

  test('offline and no cached index: the network error surfaces, one request only', async () => {
    const w = await installed();
    await storage.delete(CACHE_V1);
    server.offline = true;
    await assert.rejects(w.fetch(req('/', { mode: 'navigate' })), TypeError);
    assert.equal(server.requests.length, 1);
  });
});

describe('sw.js unstamped (flutter run)', () => {
  const template = readFileSync(SW_TEMPLATE, 'utf8');

  test('registers no fetch handler and never caches', async () => {
    const w = loadWorker(template, { server, cacheStorage: storage });
    assert.equal(w.listeners.fetch, undefined);
    await w.install();
    assert.equal(w.calls.skipWaiting, 1);
    assert.equal(server.requests.length, 0);
  });

  test('removes caches of an earlier release build', async () => {
    await storage.open(CACHE_V1);
    await storage.open('flutter-app-cache');
    await storage.open('unrelated');
    const w = loadWorker(template, { server, cacheStorage: storage });
    await w.install();
    await w.activate();
    assert.deepEqual(await storage.keys(), ['unrelated']);
  });
});

describe('flutter_service_worker.js cleanup worker', () => {
  const source = readFileSync(CLEANUP_WORKER, 'utf8');

  test('takes over at once and has no fetch handler', async () => {
    const w = loadWorker(source, { cacheStorage: storage });
    assert.equal(w.listeners.fetch, undefined);
    await w.install();
    assert.equal(w.calls.skipWaiting, 1);
  });

  test('deletes the legacy caches and unregisters itself', async () => {
    for (const name of ['flutter-app-cache', 'flutter-temp-cache', 'flutter-app-manifest', CACHE_V1]) {
      await storage.open(name);
    }
    const w = loadWorker(source, {
      cacheStorage: storage,
      registration: { active: { scriptURL: `${ORIGIN}/flutter_service_worker.js` } },
    });
    await w.activate();
    assert.deepEqual(await storage.keys(), [CACHE_V1]);
    assert.equal(w.calls.unregister, 1);
  });

  test('leaves the registration alone once sw.js is installing or waiting', async () => {
    for (const slot of ['installing', 'waiting']) {
      const w = loadWorker(source, {
        cacheStorage: storage,
        registration: {
          active: { scriptURL: `${ORIGIN}/flutter_service_worker.js` },
          [slot]: { scriptURL: `${ORIGIN}/sw.js` },
        },
      });
      await w.activate();
      assert.equal(w.calls.unregister, 0, slot);
    }
  });
});
