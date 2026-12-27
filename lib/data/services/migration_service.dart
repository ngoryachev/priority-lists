import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../domain/repositories/priority_node_repository.dart';
import 'network_errors.dart';

/// What [MigrationService.migrateIfNeeded] did.
enum MigrationOutcome {
  /// Nothing to do any more: migrated now, migrated earlier, nothing local to
  /// migrate, or the account already had a tree. Marked as done.
  done,

  /// The server could not be reached. Nothing was marked and the local file
  /// is untouched, so the next launch tries again.
  skippedOffline,
}

class MigrationService {
  final PriorityNodeRepository localRepository;
  final PriorityNodeRepository remoteRepository;

  MigrationService({
    required this.localRepository,
    required this.remoteRepository,
  });

  /// Copies the pre-sign-in local tree to an empty account, once.
  ///
  /// A network failure while talking to the server is not an error: the
  /// migration is skipped for this launch ([MigrationOutcome.skippedOffline])
  /// without being marked done. Any other failure is thrown, as before.
  Future<MigrationOutcome> migrateIfNeeded() async {
    // No file system on web: the pre-auth repository is in-memory,
    // so there is never local data to migrate.
    if (kIsWeb) return MigrationOutcome.done;

    if (await _isMigrationCompleted()) return MigrationOutcome.done;

    final localNodes = await localRepository.getAllNodes();
    if (localNodes.isEmpty) {
      await _markMigrationCompleted();
      return MigrationOutcome.done;
    }

    try {
      final remoteNodes = await remoteRepository.getAllNodes();
      if (remoteNodes.isEmpty) {
        await remoteRepository.saveNodes(localNodes);
      }
    } catch (e) {
      if (isNetworkError(e)) return MigrationOutcome.skippedOffline;
      rethrow;
    }

    await _markMigrationCompleted();
    return MigrationOutcome.done;
  }

  Future<bool> _isMigrationCompleted() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/.migration_done').existsSync();
  }

  Future<void> _markMigrationCompleted() async {
    final dir = await getApplicationDocumentsDirectory();
    await File('${dir.path}/.migration_done').create();
  }
}
