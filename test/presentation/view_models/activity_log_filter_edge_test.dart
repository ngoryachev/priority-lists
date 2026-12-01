import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_filter_repository.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_log_repository.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/repositories/activity_filter_repository.dart';
import 'package:priority_lists/domain/repositories/activity_log_repository.dart';
import 'package:priority_lists/presentation/view_models/activity_log_view_model.dart';

/// Log whose every call can be held open or made to fail, one by one.
class _ScriptedLog implements ActivityLogRepository {
  final List<ActivityEvent> events;
  final List<Set<ActivityAction>?> actionsAsked = [];
  final List<Completer<void>?> gates = [];
  final List<Object?> failures = [];

  _ScriptedLog(this.events);

  @override
  Future<void> append(ActivityEvent event) async {}

  @override
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  }) async {
    final call = actionsAsked.length;
    actionsAsked.add(actions == null ? null : {...actions});
    final gate = call < gates.length ? gates[call] : null;
    if (gate != null) await gate.future;
    final failure = call < failures.length ? failures[call] : null;
    if (failure != null) throw failure;
    return events
        .where((e) => since == null || !e.at.isBefore(since))
        .where((e) => actions == null || actions.contains(e.action))
        .toList();
  }
}

/// Filter storage whose read is held open by the test.
class _SlowStore implements ActivityFilterRepository {
  final Completer<Set<ActivityAction>> read = Completer();
  final List<Set<ActivityAction>> saved = [];

  @override
  Future<Set<ActivityAction>> loadHidden() => read.future;

  @override
  Future<void> saveHidden(Set<ActivityAction> hidden) async =>
      saved.add({...hidden});
}

/// Filter storage whose save throws before returning a future.
class _SyncThrowingStore implements ActivityFilterRepository {
  @override
  Future<Set<ActivityAction>> loadHidden() async => {};

  @override
  Future<void> saveHidden(Set<ActivityAction> hidden) =>
      throw StateError('sync failure');
}

ActivityEvent event(
  String id,
  DateTime at, {
  ActivityAction action = ActivityAction.created,
}) =>
    ActivityEvent(
      id: id,
      at: at,
      action: action,
      nodeId: 'n-$id',
      nodeTitle: 'Node $id',
    );

DateTime midnight() {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day);
}

List<ActivityEvent> mixed() => [
      event('p1', midnight().add(const Duration(hours: 9)),
          action: ActivityAction.prioritized),
      event('c1', midnight().add(const Duration(hours: 10))),
      event('d1', midnight().add(const Duration(hours: 11)),
          action: ActivityAction.deleted),
      // Older than a week, inside the default 14 days.
      event('p-old', midnight().subtract(const Duration(days: 10)),
          action: ActivityAction.prioritized),
      event('c-old', midnight().subtract(const Duration(days: 10))),
    ];

List<String> shownIds(ActivityLogViewModel vm) => [
      for (final day in vm.days)
        for (final e in day.events) e.id,
    ];

void main() {
  test('a toggle made while the stored filter is still being read wins',
      () async {
    final log = _ScriptedLog(mixed());
    final store = _SlowStore();
    final vm = ActivityLogViewModel(log, filterRepository: store);

    final first = vm.load();
    await pumpEventQueue();
    // The user hides "deleted" before the stored value ({prioritized}) arrives.
    final toggle = vm.setActionVisible(ActivityAction.deleted, false);
    store.read.complete({ActivityAction.prioritized});
    await Future.wait([first, toggle]);

    expect(vm.hiddenActions, {ActivityAction.deleted});
    expect(log.actionsAsked, hasLength(1),
        reason: 'the superseded first load must not query at all');
    expect(log.actionsAsked.single, isNot(contains(ActivityAction.deleted)));
    expect(shownIds(vm), isNot(contains('d1')));
    expect(shownIds(vm), contains('p1'));
    expect(store.saved.last, {ActivityAction.deleted});
    expect(vm.isLoading, isFalse);
  });

  test('a stale load that fails does not put an error over newer rows',
      () async {
    final slow = Completer<void>();
    final log = _ScriptedLog(mixed())
      ..gates.addAll([null, slow])
      ..failures.addAll([null, Exception('timeout')]);
    final vm = ActivityLogViewModel(log);
    await vm.load();

    final stale = vm.setActionVisible(ActivityAction.prioritized, false);
    await vm.setActionVisible(ActivityAction.deleted, false);
    slow.complete();
    await stale;

    expect(vm.error, isNull);
    expect(shownIds(vm), ['c1', 'c-old']);
    expect(vm.isLoading, isFalse);
  });

  test('a failing filtered load shows the error and keeps the filter',
      () async {
    final log = _ScriptedLog(mixed())..failures.addAll([null, Exception('x')]);
    final vm = ActivityLogViewModel(log);
    await vm.load();

    await vm.setActionVisible(ActivityAction.prioritized, false);

    expect(vm.error, isNotNull);
    expect(vm.days, isEmpty);
    expect(vm.hiddenActions, {ActivityAction.prioritized});
    expect(vm.hasSelection, isFalse);
  });

  test('changing the period keeps the filter and sends it again', () async {
    final log = _ScriptedLog(mixed());
    final vm = ActivityLogViewModel(log);
    await vm.load();
    await vm.setActionVisible(ActivityAction.prioritized, false);

    await vm.load(windowDays: 7);

    expect(log.actionsAsked.last, isNot(contains(ActivityAction.prioritized)));
    expect(log.actionsAsked.last, isNotNull);
    expect(shownIds(vm), ['d1', 'c1']);

    await vm.load(windowDays: 30);
    expect(shownIds(vm), ['d1', 'c1', 'c-old']);
  });

  test('unhiding the last hidden type goes back to an unfiltered request',
      () async {
    final log = _ScriptedLog(mixed());
    final vm = ActivityLogViewModel(log);
    await vm.load();
    await vm.setActionVisible(ActivityAction.prioritized, false);

    await vm.setActionVisible(ActivityAction.prioritized, true);

    expect(vm.isFiltered, isFalse);
    expect(log.actionsAsked.last, isNull);
    expect(shownIds(vm), hasLength(5));
  });

  test('showing one type again after hiding all of them queries just it',
      () async {
    final log = _ScriptedLog(mixed());
    final vm = ActivityLogViewModel(
      log,
      filterRepository:
          InMemoryActivityFilterRepository(ActivityAction.values.toSet()),
    );
    await vm.load();
    expect(log.actionsAsked, isEmpty);
    expect(vm.days, isEmpty);
    expect(vm.error, isNull);

    await vm.setActionVisible(ActivityAction.deleted, true);

    expect(log.actionsAsked.single, {ActivityAction.deleted});
    expect(shownIds(vm), ['d1']);
  });

  test('a save that throws synchronously does not break the screen',
      () async {
    final log = _ScriptedLog(mixed());
    final vm = ActivityLogViewModel(log, filterRepository: _SyncThrowingStore());
    await vm.load();

    await vm.setActionVisible(ActivityAction.prioritized, false);
    await vm.showAllActions();

    expect(vm.error, isNull);
    expect(shownIds(vm), hasLength(5));
  });

  test('ticks made before a filter change are cleared, copy follows days',
      () async {
    final log = _ScriptedLog(mixed());
    final vm = ActivityLogViewModel(log);
    await vm.load();
    vm.setEventSelected('p1', true);
    vm.setEventSelected('c1', true);
    expect(vm.selectedCount, 2);

    await vm.setActionVisible(ActivityAction.prioritized, false);

    expect(vm.hasSelection, isFalse);
    final allText = vm.days.map((d) => d.digest()).join('\n');
    expect(allText, isNot(contains('Node p1')));
    expect(allText, contains('Node c1'));
  });

  test('the History filter does not leak into the role timeline', () async {
    final repo = InMemoryActivityLogRepository();
    for (final e in mixed()) {
      await repo.append(e);
    }
    final history = ActivityLogViewModel(
      repo,
      filterRepository:
          InMemoryActivityFilterRepository({ActivityAction.prioritized}),
    );
    await history.load();
    expect(shownIds(history), isNot(contains('p1')));

    // RoleTimeViewModel asks the same repository without `actions`.
    final unfiltered = await repo.recent();
    expect(unfiltered.map((e) => e.id), contains('p1'));
  });
}
