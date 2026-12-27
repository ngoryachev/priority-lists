import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:sembast/sembast.dart' show Database;

import 'data/repositories/in_memory_activity_filter_repository.dart';
import 'data/services/auth_service.dart';
import 'domain/repositories/activity_filter_repository.dart';
import 'domain/repositories/card_page_repository.dart';
import 'domain/repositories/last_node_repository.dart';
import 'domain/repositories/priority_filter_repository.dart';
import 'domain/repositories/priority_node_repository.dart';
import 'presentation/view_models/auth_view_model.dart';
import 'presentation/view_models/card_page_view_model.dart';
import 'presentation/view_models/filter_view_model.dart';
import 'presentation/view_models/last_node_view_model.dart';
import 'presentation/widgets/auth_gate.dart';

class PriorityListsApp extends StatelessWidget {
  final PriorityNodeRepository localRepository;
  final AuthService authService;

  /// Where the last opened node is kept. Optional: without it every launch
  /// opens at the root, which is the behaviour the app shipped with.
  final LastNodeRepository? lastNodeRepository;

  /// Where the card pages are kept. Optional: without it a card remembers its
  /// page only for the lifetime of the process.
  final CardPageRepository? cardPageRepository;

  /// Where the account's priority filter is kept. Optional: without it the
  /// filter does not follow the user to other devices.
  final PriorityFilterRepository? priorityFilterRepository;

  /// This device's copy of the priority filter. Optional: without it an
  /// offline launch shows every priority.
  final PriorityFilterRepository? priorityFilterCache;

  /// Where the history screen's type filter is kept. Optional: without it the
  /// filter is forgotten when the app closes.
  final ActivityFilterRepository? activityFilterRepository;

  /// This device's database: the cached tree, so it opens without network,
  /// and the outbox of writes not yet sent. Optional: without it the tree is
  /// read from and written to the server only.
  final Database? localDatabase;

  const PriorityListsApp({
    super.key,
    required this.localRepository,
    required this.authService,
    this.lastNodeRepository,
    this.cardPageRepository,
    this.priorityFilterRepository,
    this.priorityFilterCache,
    this.activityFilterRepository,
    this.localDatabase,
  });

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => AuthViewModel(authService),
        ),
        // Above the AuthGate, so it outlives a sign-out: the user id is read
        // at every choice and every read.
        ChangeNotifierProvider(
          create: (_) => FilterViewModel(
            remote: priorityFilterRepository,
            local: priorityFilterCache,
            currentUserId: () => authService.currentUser?.id,
          ),
        ),
        // Above the MaterialApp: the user id is read per write, so the same
        // instance serves whoever signs in next.
        Provider<LastNodeViewModel>(
          create: (_) => LastNodeViewModel(
            repository: lastNodeRepository,
            currentUserId: () => authService.currentUser?.id,
          ),
        ),
        // Above the MaterialApp as well, so the page a card was swiped to
        // survives leaving its level and coming back.
        Provider<CardPageViewModel>(
          create: (_) => CardPageViewModel(repository: cardPageRepository),
        ),
        // Device-local and independent of who is signed in; the history route
        // carries it across the Navigator next to the log repository.
        Provider<ActivityFilterRepository>(
          create: (_) =>
              activityFilterRepository ?? InMemoryActivityFilterRepository(),
        ),
        Provider<AuthService>.value(value: authService),
      ],
      child: MaterialApp(
        title: 'Priority Lists',
        theme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          useMaterial3: true,
        ),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          useMaterial3: true,
          brightness: Brightness.dark,
        ),
        home: AuthGate(
          localRepository: localRepository,
          localDatabase: localDatabase,
        ),
      ),
    );
  }
}
