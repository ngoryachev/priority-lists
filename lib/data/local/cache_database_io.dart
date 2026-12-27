import 'package:path_provider/path_provider.dart';
import 'package:sembast/sembast_io.dart';

/// File name of the cache database inside the application support directory.
const String cacheDatabaseFileName = 'priority_lists_cache.db';

/// Opens (creating if needed) the cache database file.
Future<Database> openCacheDatabase() async {
  final dir = await getApplicationSupportDirectory();
  return databaseFactoryIo.openDatabase('${dir.path}/$cacheDatabaseFileName');
}
