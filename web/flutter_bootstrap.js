{{flutter_js}}
{{flutter_build_config}}
// No serviceWorkerSettings on purpose: Flutter must not register its own
// flutter_service_worker.js. The app's offline worker is web/sw.js, registered
// from index.html.
_flutter.loader.load();
