import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sembast/sembast.dart' show Database;
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'app.dart';
import 'config/env.dart';
import 'data/local/cache_database.dart';
import 'data/repositories/in_memory_priority_node_repository.dart';
import 'data/repositories/local_priority_node_repository.dart';
import 'data/repositories/shared_preferences_activity_filter_repository.dart';
import 'data/repositories/shared_preferences_card_page_repository.dart';
import 'data/repositories/shared_preferences_last_node_repository.dart';
import 'data/repositories/shared_preferences_priority_filter_repository.dart';
import 'data/repositories/supabase_view_state_repository.dart';
import 'data/repositories/synced_card_page_repository.dart';
import 'data/repositories/synced_last_node_repository.dart';
import 'data/services/auth_service.dart';
import 'domain/repositories/priority_node_repository.dart';

void main() async {
  await SentryFlutter.init(
    (options) {
      options.dsn = Env.sentryDsn;
      options.tracesSampleRate = 0.2;
    },
    appRunner: _runApp,
  );
}

Future<void> _runApp() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Supabase.initialize(
    url: Env.supabaseUrl,
    anonKey: Env.supabaseAnonKey,
  );

  final PriorityNodeRepository localRepository;
  if (kIsWeb) {
    // path_provider (and dart:io files) are unavailable in the browser.
    localRepository = InMemoryPriorityNodeRepository();
  } else {
    final appDir = await getApplicationDocumentsDirectory();
    localRepository = LocalPriorityNodeRepository(
      filePath: '${appDir.path}/priority_lists.json',
    );
  }

  final client = Supabase.instance.client;
  final authService = AuthService(client);

  // This device's copy of the tree and the outbox of unsent writes, so the
  // app opens and edits without network. A database that cannot be opened
  // costs only that: the app still runs online.
  Database? localDatabase;
  try {
    localDatabase = await openCacheDatabase();
  } catch (e, stackTrace) {
    await Sentry.captureException(e, stackTrace: stackTrace);
  }

  runApp(PriorityListsApp(
    localRepository: localRepository,
    authService: authService,
    // The position lives on the server so every device opens where the user
    // last was; shared_preferences (which works in the browser too) keeps
    // this device's copy for when the server cannot be read.
    lastNodeRepository: SyncedLastNodeRepository(
      remote: SupabaseLastNodeRepository(client),
      local: SharedPreferencesLastNodeRepository(),
    ),
    // Same arrangement for the card pages; the local copy is kept per user.
    cardPageRepository: SyncedCardPageRepository(
      remote: SupabaseCardPageRepository(client),
      local: SharedPreferencesCardPageRepository(
        currentUserId: () => authService.currentUser?.id,
      ),
    ),
    // The header's priority filter: the account's value, and this device's
    // copy of it for when the server cannot be read.
    priorityFilterRepository: SupabasePriorityFilterRepository(client),
    priorityFilterCache: SharedPreferencesPriorityFilterRepository(),
    // Which kinds of event History hides is a per-device view preference.
    activityFilterRepository: SharedPreferencesActivityFilterRepository(),
    localDatabase: localDatabase,
  ));
}
