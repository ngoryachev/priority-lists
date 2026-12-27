/// Opens the sembast database that holds the app's local read cache.
///
/// Native platforms keep it in one append-only file under the application
/// support directory; the browser keeps it in IndexedDB. Both come from pure
/// Dart packages, so nothing extra has to be shipped in `web/`.
library;

export 'cache_database_io.dart'
    if (dart.library.js_interop) 'cache_database_web.dart';
