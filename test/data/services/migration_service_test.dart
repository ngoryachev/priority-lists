import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/data/repositories/local_priority_node_repository.dart';
import 'package:priority_lists/data/services/migration_service.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';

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
}
