import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/data/repositories/local_priority_node_repository.dart';
import 'package:priority_lists/data/services/migration_service.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';

/// A remote that throws [error] on every call while [error] is set.
class _BrokenRemote implements PriorityNodeRepository {
  final InMemoryPriorityNodeRepository inner = InMemoryPriorityNodeRepository();
  Object? error;

  _BrokenRemote(this.error);

  Future<T> _call<T>(Future<T> Function() body) async {
    final e = error;
    if (e != null) throw e;
    return body();
  }

  @override
  Future<List<PriorityNode>> getAllNodes() => _call(inner.getAllNodes);

  @override
  Future<void> saveNode(PriorityNode node) => _call(() => inner.saveNode(node));

  @override
  Future<void> saveNodes(List<PriorityNode> nodes) =>
      _call(() => inner.saveNodes(nodes));

  @override
  Future<void> deleteNode(String id) => _call(() => inner.deleteNode(id));
}

/// The first sign-in copies the local tree up as it is; the focus flag is part
/// of that tree and has to make the trip.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('migration_service_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => tempDir.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  PriorityNode role(String id, {bool unfocused = false, int position = 0}) =>
      PriorityNode(
        id: id,
        title: id,
        priority: Priority.low,
        position: position,
        unfocused: unfocused,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  test('a role flagged out of focus locally arrives flagged', () async {
    final local =
        LocalPriorityNodeRepository(filePath: '${tempDir.path}/nodes.json');
    await local.saveNodes([
      role('work'),
      role('later', unfocused: true, position: 1),
    ]);
    final remote = InMemoryPriorityNodeRepository();

    await MigrationService(localRepository: local, remoteRepository: remote)
        .migrateIfNeeded();

    final byId = {for (final n in await remote.getAllNodes()) n.id: n};
    expect(byId.keys.toSet(), {'work', 'later'});
    expect(byId['later']!.unfocused, isTrue);
    expect(byId['work']!.unfocused, isFalse);
  });

  group('without network', () {
    File marker() => File('${tempDir.path}/.migration_done');

    Future<LocalPriorityNodeRepository> localWithTree() async {
      final local =
          LocalPriorityNodeRepository(filePath: '${tempDir.path}/nodes.json');
      await local.saveNodes([role('work')]);
      return local;
    }

    test('is skipped for this launch: not marked, local file intact',
        () async {
      final local = await localWithTree();
      final fileBefore =
          File('${tempDir.path}/nodes.json').readAsStringSync();

      final outcome = await MigrationService(
        localRepository: local,
        remoteRepository: _BrokenRemote(ClientException('Failed host lookup')),
      ).migrateIfNeeded();

      expect(outcome, MigrationOutcome.skippedOffline);
      expect(marker().existsSync(), isFalse);
      expect(File('${tempDir.path}/nodes.json').readAsStringSync(), fileBefore);
    });

    test('a failure that is not about the network is still thrown, unmarked',
        () async {
      final local = await localWithTree();

      await expectLater(
        MigrationService(
          localRepository: local,
          remoteRepository: _BrokenRemote(StateError('permission denied')),
        ).migrateIfNeeded(),
        throwsStateError,
      );
      expect(marker().existsSync(), isFalse);
    });

    test('the next launch with network migrates and marks', () async {
      final local = await localWithTree();
      final remote = _BrokenRemote(ClientException('Failed host lookup'));
      final service =
          MigrationService(localRepository: local, remoteRepository: remote);

      expect(await service.migrateIfNeeded(), MigrationOutcome.skippedOffline);

      remote.error = null;
      expect(await service.migrateIfNeeded(), MigrationOutcome.done);
      expect(marker().existsSync(), isTrue);
      expect(
        [for (final n in await remote.inner.getAllNodes()) n.id],
        ['work'],
      );
    });
  });
}
