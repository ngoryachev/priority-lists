import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../data/local/node_cache_store.dart';
import '../../data/repositories/caching_priority_node_repository.dart';
import '../../data/repositories/supabase_activity_log_repository.dart';
import '../../data/repositories/supabase_priority_node_repository.dart';
import '../../data/services/activity_logger.dart';
import '../../data/services/migration_service.dart';
import '../../domain/repositories/activity_log_repository.dart';
import '../../domain/repositories/priority_node_repository.dart';
import '../screens/login_screen.dart';
import '../screens/node_screen.dart';
import '../view_models/role_time_view_model.dart';
import '../view_models/auth_view_model.dart';
import '../view_models/node_tree_view_model.dart';

class AuthGate extends StatelessWidget {
  final PriorityNodeRepository localRepository;

  /// This device's copy of the tree. Optional: without it the tree is read
  /// straight from the server, as before, and nothing opens offline.
  final NodeCacheStore? nodeCache;

  const AuthGate({super.key, required this.localRepository, this.nodeCache});

  @override
  Widget build(BuildContext context) {
    final authVm = context.watch<AuthViewModel>();

    // Signed out: the login screen, without touching the Supabase client
    // (tests pump the app without initializing it).
    if (!authVm.isAuthenticated) {
      return const LoginScreen();
    }

    final client = Supabase.instance.client;
    // The client drops the session before its signedOut event reaches the
    // view model; a rebuild in between must not dereference a missing user.
    final user = client.auth.currentUser;
    if (user == null) {
      return const LoginScreen();
    }
    final userId = user.id;

    // Keyed by the user, so another account gets a fresh migration run and a
    // cache wrapper of its own, never the previous user's.
    return _SignedIn(
      key: ValueKey(userId),
      userId: userId,
      client: client,
      localRepository: localRepository,
      nodeCache: nodeCache,
    );
  }
}

/// Everything that lives for one signed-in user: the migration check, then
/// the tree. The repositories are built once per user, not on every rebuild.
class _SignedIn extends StatefulWidget {
  final String userId;
  final SupabaseClient client;
  final PriorityNodeRepository localRepository;
  final NodeCacheStore? nodeCache;

  const _SignedIn({
    super.key,
    required this.userId,
    required this.client,
    required this.localRepository,
    required this.nodeCache,
  });

  @override
  State<_SignedIn> createState() => _SignedInState();
}

class _SignedInState extends State<_SignedIn> {
  late final SupabasePriorityNodeRepository _supabaseRepository =
      SupabasePriorityNodeRepository(widget.client);
  late final ActivityLogRepository _activityLog =
      SupabaseActivityLogRepository(widget.client);

  /// What the tree is read through: the caching wrapper when there is a
  /// cache, the server alone otherwise.
  late final PriorityNodeRepository _repository = switch (widget.nodeCache) {
    final cache? => CachingPriorityNodeRepository(
        remote: _supabaseRepository,
        store: cache,
        userId: widget.userId,
      ),
    null => _supabaseRepository,
  };

  @override
  void dispose() {
    final repository = _repository;
    if (repository is CachingPriorityNodeRepository) repository.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final repository = _repository;
    return MigrationGate(
      // Migration talks to the server directly: it must see the server's
      // tree, never the cache's.
      migrate: () => MigrationService(
        localRepository: widget.localRepository,
        remoteRepository: _supabaseRepository,
      ).migrateIfNeeded(),
      builder: (_) => MultiProvider(
        providers: [
          Provider<PriorityNodeRepository>.value(value: repository),
          Provider<ActivityLogRepository>.value(value: _activityLog),
          ChangeNotifierProvider(
            create: (_) => NodeTreeViewModel(
              repository,
              serverUpdates: repository is CachingPriorityNodeRepository
                  ? repository.serverUpdates
                  : null,
              logger: ActivityLogger(_activityLog),
            ),
          ),
          // Today's time per role, read back from the same log.
          ChangeNotifierProvider(
            create: (context) => RoleTimeViewModel(
              _activityLog,
              context.read<NodeTreeViewModel>(),
            )..refresh(),
          ),
        ],
        child: const NodeScreen(),
      ),
    );
  }
}

/// Runs the one-time migration of the pre-sign-in tree, then shows [builder].
///
/// A migration skipped because the server was unreachable
/// ([MigrationOutcome.skippedOffline]) opens the app as a finished one would:
/// the tree comes from this device's cache, and the next launch tries again.
/// Only a migration that actually failed shows the error screen with Retry.
class MigrationGate extends StatefulWidget {
  final Future<MigrationOutcome> Function() migrate;
  final WidgetBuilder builder;

  const MigrationGate({
    super.key,
    required this.migrate,
    required this.builder,
  });

  @override
  State<MigrationGate> createState() => _MigrationGateState();
}

class _MigrationGateState extends State<MigrationGate> {
  bool _migrating = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _runMigration();
  }

  Future<void> _runMigration() async {
    try {
      // Either outcome opens the app; a skipped run was not marked done.
      await widget.migrate();
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString());
      }
      return;
    }
    if (mounted) {
      setState(() => _migrating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('Migration error: $_error'),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () {
                    setState(() {
                      _error = null;
                      _migrating = true;
                    });
                    _runMigration();
                  },
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (_migrating) {
      return const Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(),
              SizedBox(height: 16),
              Text('Syncing data...'),
            ],
          ),
        ),
      );
    }

    return widget.builder(context);
  }
}
