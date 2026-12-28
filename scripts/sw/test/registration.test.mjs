// Tests for the service worker registration in web/index.html and for
// web/manifest.json. Run: node --test scripts/sw/test/*.test.mjs
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import vm from 'node:vm';

import { REPO } from './harness.mjs';

const html = readFileSync(join(REPO, 'web', 'index.html'), 'utf8');
const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/g)].map((m) => ({
  attrs: m[1],
  body: m[2],
}));
const inline = scripts.filter((s) => !/\bsrc=/.test(s.attrs));
const registrationScript = inline.find((s) => s.body.includes('serviceWorker')).body;

class FakeTarget {
  constructor() {
    this.listeners = {};
  }
  addEventListener(type, fn) {
    (this.listeners[type] ||= []).push(fn);
  }
  emit(type, event = {}) {
    for (const fn of this.listeners[type] || []) fn(event);
  }
}

function fakeWorker(state = 'installing') {
  const w = new FakeTarget();
  w.state = state;
  w.messages = [];
  w.postMessage = (m) => w.messages.push(m);
  return w;
}

// Runs the inline script against a fake window/navigator.
function run({ serviceWorker, registerResult } = {}) {
  const win = new FakeTarget();
  const warnings = [];
  let reloads = 0;
  win.location = { reload: () => (reloads += 1) };
  const nav = {};
  if (serviceWorker) {
    serviceWorker.registerCalls = [];
    serviceWorker.register = (...args) => {
      serviceWorker.registerCalls.push(args);
      return typeof registerResult === 'function' ? registerResult() : registerResult;
    };
    nav.serviceWorker = serviceWorker;
  }
  const sandbox = {
    window: win,
    navigator: nav,
    console: { warn: (...a) => warnings.push(a) },
  };
  vm.createContext(sandbox);
  vm.runInContext(registrationScript, sandbox);
  return { win, warnings, reloads: () => reloads };
}

// Objects built inside the vm context have other prototypes; compare plain copies.
const plain = (v) => JSON.parse(JSON.stringify(v));
const flush = () => new Promise((r) => setTimeout(r, 0));

describe('index.html registration', () => {
  test('flutter_bootstrap.js is loaded first, async, and not wrapped by the SW code', () => {
    const bootstrapIndex = scripts.findIndex((s) => /src="flutter_bootstrap\.js"/.test(s.attrs));
    assert.ok(bootstrapIndex >= 0);
    assert.match(scripts[bootstrapIndex].attrs, /\basync\b/);
    assert.ok(scripts.indexOf(inline.find((s) => s.body.includes('serviceWorker'))) > bootstrapIndex);
  });

  test('without service worker support the script does nothing and does not throw', () => {
    const { win, warnings } = run();
    assert.deepEqual(win.listeners, {});
    assert.deepEqual(warnings, []);
  });

  test('a throwing navigator.serviceWorker getter is caught', () => {
    const win = new FakeTarget();
    const nav = {};
    Object.defineProperty(nav, 'serviceWorker', {
      get() {
        throw new Error('SecurityError');
      },
    });
    const warnings = [];
    const sandbox = { window: win, navigator: nav, console: { warn: (...a) => warnings.push(a) } };
    vm.createContext(sandbox);
    assert.doesNotThrow(() => vm.runInContext(registrationScript, sandbox));
    assert.equal(warnings.length, 1);
  });

  test('registers sw.js only after load, with scope ./ and updateViaCache none', async () => {
    const sw = new FakeTarget();
    sw.controller = null;
    const reg = new FakeTarget();
    const { win } = run({ serviceWorker: sw, registerResult: Promise.resolve(reg) });
    assert.equal(sw.registerCalls.length, 0, 'not before load');
    win.emit('load');
    assert.deepEqual(plain(sw.registerCalls), [['sw.js', { scope: './', updateViaCache: 'none' }]]);
  });

  test('a rejected registration (plain HTTP) only logs a warning', async () => {
    const sw = new FakeTarget();
    sw.controller = null;
    const { win, warnings, reloads } = run({
      serviceWorker: sw,
      registerResult: () => Promise.reject(new Error('SecurityError: insecure origin')),
    });
    win.emit('load');
    await flush();
    assert.equal(warnings.length, 1);
    assert.equal(reloads(), 0);
  });

  test('first install: no SKIP_WAITING and no reload on claim', async () => {
    const sw = new FakeTarget();
    sw.controller = null;
    const reg = new FakeTarget();
    reg.active = null;
    reg.waiting = null;
    const { win, reloads } = run({ serviceWorker: sw, registerResult: Promise.resolve(reg) });
    win.emit('load');
    await flush();
    const worker = fakeWorker();
    reg.installing = worker;
    reg.emit('updatefound');
    worker.state = 'installed';
    worker.emit('statechange');
    assert.deepEqual(worker.messages, []);
    sw.controller = worker;
    sw.emit('controllerchange');
    assert.equal(reloads(), 0);
  });

  test('update: an installed new worker is told to skip waiting, page reloads once', async () => {
    const sw = new FakeTarget();
    sw.controller = fakeWorker('activated');
    const reg = new FakeTarget();
    reg.active = sw.controller;
    reg.waiting = null;
    const { win, reloads } = run({ serviceWorker: sw, registerResult: Promise.resolve(reg) });
    win.emit('load');
    await flush();
    const worker = fakeWorker();
    reg.installing = worker;
    reg.emit('updatefound');
    worker.state = 'installing';
    worker.emit('statechange');
    assert.deepEqual(worker.messages, [], 'not before installed');
    worker.state = 'installed';
    worker.emit('statechange');
    assert.deepEqual(plain(worker.messages), [{ type: 'SKIP_WAITING' }]);
    sw.emit('controllerchange');
    sw.emit('controllerchange');
    assert.equal(reloads(), 1);
  });

  test('update already waiting at load is promoted', async () => {
    const sw = new FakeTarget();
    sw.controller = fakeWorker('activated');
    const reg = new FakeTarget();
    reg.active = sw.controller;
    reg.waiting = fakeWorker('installed');
    const { win } = run({ serviceWorker: sw, registerResult: Promise.resolve(reg) });
    win.emit('load');
    await flush();
    assert.deepEqual(plain(reg.waiting.messages), [{ type: 'SKIP_WAITING' }]);
  });

  test('update already installing when register() resolves is promoted once installed', async () => {
    const sw = new FakeTarget();
    sw.controller = fakeWorker('activated');
    const reg = new FakeTarget();
    reg.active = sw.controller;
    reg.waiting = null;
    const worker = fakeWorker('installing');
    reg.installing = worker; // updatefound already fired before the page listened
    const { win, reloads } = run({ serviceWorker: sw, registerResult: Promise.resolve(reg) });
    win.emit('load');
    await flush();
    assert.deepEqual(worker.messages, [], 'not before installed');
    // A late updatefound for the same worker must not add a second listener.
    reg.emit('updatefound');
    worker.state = 'installed';
    worker.emit('statechange');
    assert.deepEqual(plain(worker.messages), [{ type: 'SKIP_WAITING' }]);
    sw.emit('controllerchange');
    assert.equal(reloads(), 1);
  });

  test('worker already installed (still in reg.installing) at resolve is promoted', async () => {
    const sw = new FakeTarget();
    sw.controller = fakeWorker('activated');
    const reg = new FakeTarget();
    reg.active = sw.controller;
    reg.waiting = null;
    reg.installing = fakeWorker('installed');
    const { win } = run({ serviceWorker: sw, registerResult: Promise.resolve(reg) });
    win.emit('load');
    await flush();
    assert.deepEqual(plain(reg.installing.messages), [{ type: 'SKIP_WAITING' }]);
  });
});

describe('manifest.json', () => {
  const manifest = JSON.parse(readFileSync(join(REPO, 'web', 'manifest.json'), 'utf8'));

  test('is installable at the root scope', () => {
    assert.equal(manifest.display, 'standalone');
    assert.ok(manifest.name && manifest.short_name);
    const base = 'https://app.example/manifest.json';
    const start = new URL(manifest.start_url, base).href;
    const scope = new URL(manifest.scope, base).href;
    assert.equal(scope, 'https://app.example/');
    assert.ok(start.startsWith(scope), 'start_url is inside scope');
  });

  test('has 192 and 512 icons, plain and maskable, that exist', () => {
    const have = (size, maskable) =>
      manifest.icons.some(
        (i) =>
          i.sizes === `${size}x${size}` &&
          (maskable ? (i.purpose || '').includes('maskable') : !i.purpose || i.purpose.includes('any')),
      );
    for (const size of [192, 512]) {
      assert.ok(have(size, false), `${size} any`);
      assert.ok(have(size, true), `${size} maskable`);
    }
    for (const icon of manifest.icons) {
      assert.ok(existsSync(join(REPO, 'web', icon.src)), icon.src);
    }
  });
});

describe('flutter_bootstrap.js template', () => {
  const template = readFileSync(join(REPO, 'web', 'flutter_bootstrap.js'), 'utf8');
  test('loads Flutter without registering its own service worker', () => {
    const code = template.replace(/\/\/.*$/gm, '');
    assert.match(code, /\{\{flutter_js\}\}/);
    assert.match(code, /\{\{flutter_build_config\}\}/);
    assert.match(code, /_flutter\.loader\.load\(\s*\)/);
    assert.doesNotMatch(code, /serviceWorker/);
  });
});
