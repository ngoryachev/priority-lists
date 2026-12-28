// Replaces Flutter's generated flutter_service_worker.js in build/web
// (copied there by scripts/stamp_sw.mjs).
//
// Browsers that still have the old caching flutter_service_worker.js
// registered pick this script up on their next update check. It deletes the
// old Flutter caches and unregisters itself. It has no fetch handler, so
// requests go to the network. It does not navigate clients: the page's own
// registration of sw.js (see web/index.html) takes over the scope.
'use strict';

const LEGACY_CACHES = ['flutter-app-cache', 'flutter-temp-cache', 'flutter-app-manifest'];

self.addEventListener('install', () => self.skipWaiting());

self.addEventListener('activate', (event) => {
  event.waitUntil(
    (async () => {
      await Promise.all(LEGACY_CACHES.map((name) => caches.delete(name)));
      // Unregister only if this script still owns the registration; if the
      // page has already switched the scope to sw.js, leave it alone.
      const reg = self.registration;
      const newest = reg.installing || reg.waiting || reg.active;
      if (!newest || new URL(newest.scriptURL).pathname.endsWith('/flutter_service_worker.js')) {
        await reg.unregister();
      }
    })(),
  );
});
