import 'package:sembast_web/sembast_web.dart';

/// Name of the IndexedDB database that holds the cache.
const String cacheDatabaseFileName = 'priority_lists_cache';

/// Opens (creating if needed) the cache database in IndexedDB.
Future<Database> openCacheDatabase() =>
    databaseFactoryWeb.openDatabase(cacheDatabaseFileName);
