import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/models/priority_node.dart';
import 'package:priority_lists/domain/repositories/last_node_repository.dart';
import 'package:priority_lists/domain/repositories/priority_filter_repository.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:priority_lists/presentation/screens/node_screen.dart';
import 'package:priority_lists/presentation/view_models/filter_view_model.dart';
import 'package:priority_lists/presentation/view_models/last_node_view_model.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';
import 'package:provider/provider.dart';

/// The priority filter another device chose, picked up at launch and on the
/// way back to the foreground — without holding anything else up.

const roleId = 'Root';
const userId = 'user-1';

PriorityNode node(String id, {String? parent, required Priority priority}) {
  final created = DateTime(2026, 1, 1);
  return PriorityNode(
    id: id,
    parentId: parent,
    title: id,
    description: '',
    priority: priority,
    createdAt: created,
    updatedAt: created,
  );
}

Future<PriorityNodeRepository> tree() async {
  final repository = InMemoryPriorityNodeRepository();
  await repository.saveNodes([
    node(roleId, priority: Priority.critical),
    node('Urgent', parent: roleId, priority: Priority.critical),
    node('Someday', parent: roleId, priority: Priority.low),
    node('Deep', parent: 'Urgent', priority: Priority.critical),
  ]);
  return repository;
}

/// The shared server column, as seen by this device.
class _SharedFilter implements PriorityFilterRepository {
  int? stored;
  bool failing = false;
  bool hanging = false;
  int loads = 0;

  _SharedFilter([this.stored]);

  @override
  Future<int?> load(String userId) async {
    loads++;
    if (failing) throw StateError('offline');
    if (hanging) return Completer<int?>().future;
    return stored;
  }

  @override
  Future<void> save(String userId, int level) async => stored = level;
}

class _SharedPointer implements LastNodeRepository {
  LastNodePointer? stored;

  _SharedPointer(String? nodeId)
    : stored = LastNodePointer(userId: userId, nodeId: nodeId);

  @override
  Future<LastNodePointer?> load() async => stored;

  @override
  Future<void> save(LastNodePointer pointer) async => stored = pointer;

  @override
  Future<void> clear() async => stored = null;
}

void main() {
  /// Everything is built inside the test body: the write queues have to live
  /// in the test's fake-async zone.
  Future<void> launch(
    WidgetTester tester,
    _SharedFilter server, {
    _SharedPointer? pointer,
  }) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final repository = await tree();
    final filter = FilterViewModel(remote: server, currentUserId: () => userId);
    addTearDown(filter.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<LastNodeViewModel>.value(
            value: LastNodeViewModel(
              repository: pointer ?? _SharedPointer(null),
              currentUserId: () => userId,
            ),
          ),
          ChangeNotifierProvider<FilterViewModel>.value(value: filter),
          ChangeNotifierProvider(create: (_) => NodeTreeViewModel(repository)),
        ],
        child: const MaterialApp(home: NodeScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> resume(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
  }

  testWidgets('a launch applies the filter another device chose', (
    tester,
  ) async {
    await launch(tester, _SharedFilter(1));
    expect(find.text('Urgent'), findsOneWidget);
    expect(find.text('Someday'), findsNothing);
  });

  testWidgets('a resume re-reads it, in both directions', (tester) async {
    final server = _SharedFilter();
    await launch(tester, server);
    expect(find.text('Someday'), findsOneWidget);

    server.stored = 1;
    await resume(tester);
    expect(find.text('Urgent'), findsOneWidget);
    expect(find.text('Someday'), findsNothing);

    server.stored = 4;
    await resume(tester);
    expect(find.text('Someday'), findsOneWidget);
    expect(server.loads, 3);
  });

  testWidgets('a level opened above the main screen follows too', (
    tester,
  ) async {
    final server = _SharedFilter();
    await launch(tester, server, pointer: _SharedPointer('Urgent'));
    expect(find.widgetWithText(AppBar, 'Urgent'), findsOneWidget);

    server.stored = 1;
    await resume(tester);
    final context = tester.element(find.widgetWithText(AppBar, 'Urgent'));
    expect(context.read<FilterViewModel>().level, 1);
    expect(find.text('Deep'), findsOneWidget);
  });

  testWidgets('a tap on a button reaches the server', (tester) async {
    final server = _SharedFilter();
    await launch(tester, server);
    await tester.tap(find.byTooltip('Only Critical'));
    await tester.pumpAndSettle();
    expect(server.stored, 1);
    expect(find.text('Someday'), findsNothing);
  });

  testWidgets('a failed read on resume keeps the filter', (tester) async {
    final server = _SharedFilter(1);
    await launch(tester, server);

    server.failing = true;
    await resume(tester);
    expect(server.loads, 2);
    expect(find.text('Urgent'), findsOneWidget);
    expect(find.text('Someday'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hung read holds up neither the restore nor the following', (
    tester,
  ) async {
    final server = _SharedFilter()..hanging = true;
    final pointer = _SharedPointer('Urgent');
    await launch(tester, server, pointer: pointer);
    expect(server.loads, 1);
    expect(find.widgetWithText(AppBar, 'Urgent'), findsOneWidget);

    // Another device walks on while this one is in the background.
    pointer.stored = const LastNodePointer(userId: userId, nodeId: 'Someday');
    await resume(tester);
    expect(server.loads, 2);
    expect(find.widgetWithText(AppBar, 'Someday'), findsOneWidget);
  });
}
