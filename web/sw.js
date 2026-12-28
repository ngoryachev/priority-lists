// Offline service worker for the priority-lists web app.
//
// This file is a template. After `flutter build web`, scripts/stamp_sw.mjs
// writes the build version and the precache manifest into build/web/sw.js.
// Unstamped (e.g. under `flutter run`) the worker never caches and registers
// no fetch handler; it only removes caches of earlier release builds.
//
// Strategy:
// - install: precache every build file of this version (app shell,
//   main.dart.js, local CanvasKit, fonts, assets) into `pl-app-<version>`.
//   Each body is checked against the manifest's SHA-256, so a half-finished
//   rsync or nginx's `try_files … /index.html` fallback (HTML with 200 for a
//   missing file) fails the install and the previous version stays in charge.
// - navigations: network-first with a timeout, falling back to the cached
//   index.html of this version. Navigations are never written to the cache.
// - other same-origin GETs: cache-first from this version's cache only, so a
//   page running an old version keeps getting its own files after the server
//   has deleted them. Misses go to the network and are stored only when they
//   are a real, non-HTML static file.
// - update: the new version waits until the page asks it to take over
//   (SKIP_WAITING, sent from index.html), then claims the clients; the page
//   reloads once on `controllerchange`. activate deletes all other caches
//   owned by this worker (prefix `pl-app-`) and the legacy Flutter caches.
// - bypass: non-GET, Range requests, cross-origin requests, Supabase paths,
//   /beaver and the worker scripts themselves are never intercepted.
'use strict';

const PREFIX = 'pl-app-';
const VERSION = '__SW_VERSION__';
/** @type {{url: string, sha256: string}[]} */
const PRECACHE = [/*__SW_PRECACHE__*/];

const STAMPED = VERSION !== '__SW_' + 'VERSION__';
const CACHE = PREFIX + VERSION;
const INDEX_URL = new URL('index.html', self.registration.scope).href;
const NAVIGATION_TIMEOUT_MS = 4000;

// Caches created by the legacy flutter_service_worker.js (Flutter <= 3.38).
const LEGACY_CACHES = ['flutter-app-cache', 'flutter-temp-cache', 'flutter-app-manifest'];

const BYPASS_PREFIXES = [
  '/auth/',
  '/rest/',
  '/storage/',
  '/realtime/',
  '/functions/',
  '/graphql/',
  '/pg/',
  '/beaver/',
];
const BYPASS_EXACT = ['/beaver', '/sw.js', '/flutter_service_worker.js'];

// Only these are stored when fetched on a cache miss; everything else that is
// not in the precache manifest is passed through from the network.
const STATIC_EXTENSIONS = /\.(?:js|mjs|wasm|css|png|jpe?g|gif|webp|svg|ico|ttf|otf|woff2?|frag|bin)$/i;

function toHex(buffer) {
  return Array.from(new Uint8Array(buffer), (b) => b.toString(16).padStart(2, '0')).join('');
}

function isHtml(response) {
  return (response.headers.get('content-type') || '').toLowerCase().includes('text/html');
}

function isHtmlPath(pathname) {
  return pathname.endsWith('/') || pathname.endsWith('.html');
}

async function precacheEntry(cache, entry) {
  const url = new URL(entry.url, self.registration.scope);
  const response = await fetch(url.href, { cache: 'reload', credentials: 'same-origin' });
  if (!response.ok || response.redirected) {
    throw new Error(`precache ${entry.url}: HTTP ${response.status}`);
  }
  if (isHtml(response) && !isHtmlPath(url.pathname)) {
    throw new Error(`precache ${entry.url}: got HTML (server fallback?)`);
  }
  const body = await response.clone().arrayBuffer();
  const hash = toHex(await crypto.subtle.digest('SHA-256', body));
  if (hash !== entry.sha256) {
    throw new Error(`precache ${entry.url}: hash mismatch (deploy in progress?)`);
  }
  await cache.put(url.href, response);
}

async function install() {
  const cache = await caches.open(CACHE);
  try {
    await Promise.all(PRECACHE.map((entry) => precacheEntry(cache, entry)));
  } catch (error) {
    // Do not leave a half-filled cache behind; the browser retries later.
    await caches.delete(CACHE);
    throw error;
  }
  // Take over at once when nothing of ours is running yet: first install, or
  // the active worker is the legacy flutter_service_worker.js. Otherwise wait
  // for SKIP_WAITING from the page, so a running old version keeps its files.
  const active = self.registration.active;
  if (!active || !new URL(active.scriptURL).pathname.endsWith('/sw.js')) {
    await self.skipWaiting();
  }
}

async function activate() {
  const names = await caches.keys();
  await Promise.all(
    names
      .filter((name) => (name.startsWith(PREFIX) && name !== CACHE) || LEGACY_CACHES.includes(name))
      .map((name) => caches.delete(name)),
  );
  await self.clients.claim();
}

function shouldBypass(request, url) {
  if (request.method !== 'GET') return true;
  if (request.headers.has('range')) return true;
  if (url.origin !== self.location.origin) return true;
  const path = url.pathname;
  if (BYPASS_EXACT.includes(path)) return true;
  return BYPASS_PREFIXES.some((prefix) => path.startsWith(prefix));
}

async function cachedIndex() {
  const cache = await caches.open(CACHE);
  return cache.match(INDEX_URL);
}

async function handleNavigation(request) {
  let timer;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => resolve(null), NAVIGATION_TIMEOUT_MS);
  });
  const network = fetch(request);
  try {
    const response = await Promise.race([network.catch(() => null), timeout]);
    if (response && response.status < 500) return response;
    const cached = await cachedIndex();
    if (cached) return cached;
    if (response) return response;
    // Timed out (or failed) and nothing cached: wait for the same request.
    return await network;
  } finally {
    clearTimeout(timer);
  }
}

async function handleAsset(request, url) {
  const cache = await caches.open(CACHE);
  const cached = await cache.match(request, { ignoreSearch: true });
  if (cached) return cached;
  const response = await fetch(request);
  if (
    response.ok &&
    response.type === 'basic' &&
    !response.redirected &&
    STATIC_EXTENSIONS.test(url.pathname) &&
    !isHtml(response)
  ) {
    // Best effort: a failed write (e.g. quota) must not fail the response.
    await cache.put(request, response.clone()).catch(() => {});
  }
  return response;
}

self.addEventListener('message', (event) => {
  if (event.data && event.data.type === 'SKIP_WAITING') {
    self.skipWaiting();
  }
});

if (!STAMPED) {
  // Development build: no caching at all. activate() still removes caches
  // left by an earlier release build on this origin (CACHE never exists here).
  self.addEventListener('install', () => self.skipWaiting());
  self.addEventListener('activate', (event) => event.waitUntil(activate()));
} else {
  self.addEventListener('install', (event) => event.waitUntil(install()));
  self.addEventListener('activate', (event) => event.waitUntil(activate()));
  self.addEventListener('fetch', (event) => {
    const request = event.request;
    const url = new URL(request.url);
    if (shouldBypass(request, url)) return;
    if (request.mode === 'navigate') {
      event.respondWith(handleNavigation(request));
      return;
    }
    event.respondWith(handleAsset(request, url));
  });
}
