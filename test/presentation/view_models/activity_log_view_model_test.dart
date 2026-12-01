import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_filter_repository.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/repositories/activity_filter_repository.dart';
import 'package:priority_lists/domain/repositories/activity_log_repository.dart';
import 'package:priority_lists/presentation/view_models/activity_log_view_model.dart';

/// Records what the screen asked for, and hands back whatever it was given.
class _RecordingLog implements ActivityLogRepository {
  final List<ActivityEvent> events;
  final List<DateTime?> sinceAsked = [];
  final List<Set<ActivityAction>?> actionsAsked = [];
  Object? failure;

  /// Held open to keep a load in flight while the test ticks rows.
  Completer<void>? gate;

  _RecordingLog([this.events = const []]);

  @override
  Future<void> append(ActivityEvent event) async {}

  @override
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  }) async {
    sinceAsked.add(since);
    actionsAsked.add(actions == null ? null : {...actions});
    if (gate != null) await gate!.future;
    if (failure != null) throw failure!;
    return events
        .where((e) => since == null || !e.at.isBefore(since))
        .where((e) => actions == null || actions.contains(e.action))
        .toList();
  }
}

/// Filter storage whose writes always fail.
class _FailingFilterStore implements ActivityFilterRepository {
  int saves = 0;

  @override
  Future<Set<ActivityAction>> loadHidden() async => {};

  @override
  Future<void> saveHidden(Set<ActivityAction> hidden) async {
    saves++;
    throw Exception('disk full');
  }
}

/// Filter storage that cannot be read.
class _ThrowingStore implements ActivityFilterRepository {
  @override
  Future<Set<ActivityAction>> loadHidden() async => throw Exception('locked');

  @override
  Future<void> saveHidden(Set<ActivityAction> hidden) async {}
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

void main() {
  test('the default window is a fortnight counted in calendar days', () async {
    final log = _RecordingLog();
    final vm = ActivityLogViewModel(log);

    await vm.load();

    expect(vm.windowDays, ActivityLogViewModel.defaultDays);
    expect(log.sinceAsked.single,
        midnight().subtract(const Duration(days: 13)));
  });

  test('"Today" asks from this midnight, not from 24 hours ago', () async {
    final log = _RecordingLog();
    final vm = ActivityLogViewModel(log);

    await vm.load(windowDays: 1);

    expect(vm.windowDays, 1);
    expect(log.sinceAsked.single, midnight());
  });

  test('a chosen window sticks for the next reload', () async {
    final log = _RecordingLog();
    final vm = ActivityLogViewModel(log);

    await vm.load(windowDays: 7);
    await vm.load();

    expect(vm.windowDays, 7);
    expect(log.sinceAsked,
        List.filled(2, midnight().subtract(const Duration(days: 6))));
  });

  test('groups what came back by day, newest first', () async {
    final log = _RecordingLog([
      event('a', midnight().add(const Duration(hours: 9))),
      event('b', midnight().subtract(const Duration(hours: 2))),
      event('c', midnight().add(const Duration(hours: 11))),
    ]);
    final vm = ActivityLogViewModel(log);

    await vm.load();

    expect(vm.days.map((d) => d.day),
        [midnight(), midnight().subtract(const Duration(days: 1))]);
    expect(vm.days.first.events.map((e) => e.id), ['c', 'a']);
  });

  test('a failure is reported and leaves no stale days behind', () async {
    final log = _RecordingLog([event('a', midnight())]);
    final vm = ActivityLogViewModel(log);
    await vm.load();
    expect(vm.days, hasLength(1));

    log.failure = Exception('no table');
    await vm.load();

    expect(vm.error, contains('no table'));
    expect(vm.days, isEmpty);
    expect(vm.isLoading, isFalse);
  });

  test('a successful reload clears an earlier failure', () async {
    final log = _RecordingLog([event('a', midnight())])
      ..failure = Exception('no table');
    final vm = ActivityLogViewModel(log);
    await vm.load();
    expect(vm.error, isNotNull);

    log.failure = null;
    await vm.load();

    expect(vm.error, isNull);
    expect(vm.days, hasLength(1));
  });

  test('listeners hear the load start and finish', () async {
    final vm = ActivityLogViewModel(_RecordingLog());
    var notifications = 0;
    vm.addListener(() => notifications++);

    await vm.load();

    expect(notifications, 2);
    expect(vm.isLoading, isFalse);
  });

  group('selection', () {
    test('nothing is ticked to begin with', () async {
      final vm = ActivityLogViewModel(_RecordingLog([event('a', midnight())]));
      await vm.load();

      expect(vm.hasSelection, isFalse);
      expect(vm.selectedCount, 0);
      expect(vm.selectedIn(vm.days.single), isEmpty);
    });

    test('a day tick covers that day and nothing else', () async {
      final log = _RecordingLog([
        event('a', midnight().add(const Duration(hours: 9))),
        event('b', midnight().add(const Duration(hours: 10))),
        event('c', midnight().subtract(const Duration(hours: 2))),
      ]);
      final vm = ActivityLogViewModel(log);
      await vm.load();

      vm.setDaySelected(vm.days.first, true);

      expect(vm.selectedCount, 2);
      expect(vm.selectedIn(vm.days.first).map((e) => e.id), ['b', 'a']);
      expect(vm.selectedIn(vm.days.last), isEmpty);

      vm.setDaySelected(vm.days.first, false);
      expect(vm.hasSelection, isFalse);
    });

    test('ticking an id twice does not notify twice', () async {
      final vm = ActivityLogViewModel(_RecordingLog([event('a', midnight())]));
      await vm.load();
      var notifications = 0;
      vm.addListener(() => notifications++);

      vm.setEventSelected('a', true);
      vm.setEventSelected('a', true);
      vm.setEventSelected('b', false);

      expect(notifications, 1);
      expect(vm.selectedCount, 1);
    });

    test('a row ticked during a reload is dropped if the log lost it',
        () async {
      final log = _RecordingLog([
        event('a', midnight().add(const Duration(hours: 9))),
        event('b', midnight().add(const Duration(hours: 10))),
      ]);
      final vm = ActivityLogViewModel(log);
      await vm.load();

      // A reload starts, and the user ticks while it is still in flight.
      log.gate = Completer<void>();
      log.events.removeWhere((e) => e.id == 'b');
      final reload = vm.load();
      vm.setEventSelected('a', true);
      vm.setEventSelected('b', true);
      log.gate!.complete();
      await reload;

      // "a" is still there and stays ticked; "b" is gone and is forgotten.
      expect(vm.selectedCount, 1);
      expect(vm.isSelected('a'), isTrue);
      expect(vm.isSelected('b'), isFalse);
    });

    test('a failed reload leaves nothing ticked', () async {
      final log = _RecordingLog([event('a', midnight())]);
      final vm = ActivityLogViewModel(log);
      await vm.load();

      log.gate = Completer<void>();
      log.failure = Exception('no table');
      final reload = vm.load();
      vm.setEventSelected('a', true);
      log.gate!.complete();
      await reload;

      expect(vm.hasSelection, isFalse);
    });
  });

  group('type filter', () {
    /// Two prioritised rows and two others today, one other yesterday.
    _RecordingLog mixedLog() => _RecordingLog([
          event('p1', midnight().add(const Duration(hours: 9)),
              action: ActivityAction.prioritized),
          event('p2', midnight().add(const Duration(hours: 10)),
              action: ActivityAction.prioritized),
          event('c1', midnight().add(const Duration(hours: 11))),
          event('d1', midnight().add(const Duration(hours: 12)),
              action: ActivityAction.deleted),
          event('c2', midnight().subtract(const Duration(hours: 2))),
        ]);

    List<String> shownIds(ActivityLogViewModel vm) => [
          for (final day in vm.days)
            for (final e in day.events) e.id,
        ];

    test('everything shows by default and no filter is sent', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);

      await vm.load();

      expect(vm.isFiltered, isFalse);
      expect(vm.visibleActions, ActivityAction.values.toSet());
      expect(log.actionsAsked.single, isNull);
      expect(shownIds(vm), hasLength(5));
    });

    test('hiding a type asks for the others and drops its rows', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();

      await vm.setActionVisible(ActivityAction.prioritized, false);

      expect(vm.isFiltered, isTrue);
      expect(vm.isActionVisible(ActivityAction.prioritized), isFalse);
      expect(vm.hiddenActions, {ActivityAction.prioritized});
      expect(log.actionsAsked.last,
          ActivityAction.values.toSet()..remove(ActivityAction.prioritized));
      expect(shownIds(vm), ['d1', 'c1', 'c2']);
      expect(vm.error, isNull);
    });

    test('a toggle that changes nothing does not reload', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();

      await vm.setActionVisible(ActivityAction.created, true);
      await vm.showAllActions();

      expect(log.actionsAsked, hasLength(1));
    });

    test('Show all sends no filter again', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();
      await vm.setActionVisible(ActivityAction.prioritized, false);
      await vm.setActionVisible(ActivityAction.deleted, false);

      await vm.showAllActions();

      expect(vm.isFiltered, isFalse);
      expect(log.actionsAsked.last, isNull);
      expect(shownIds(vm), hasLength(5));
    });

    test('a filter change clears the ticks', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();
      vm.setEventSelected('c1', true);
      vm.setEventSelected('p1', true);

      await vm.setActionVisible(ActivityAction.prioritized, false);

      expect(vm.hasSelection, isFalse);
    });

    test('a row ticked during the filter reload is dropped if now hidden',
        () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();

      log.gate = Completer<void>();
      final reload = vm.setActionVisible(ActivityAction.prioritized, false);
      // The old list is still on screen and tickable while the reload runs.
      vm.setEventSelected('p1', true);
      vm.setEventSelected('c1', true);
      log.gate!.complete();
      await reload;

      expect(vm.isSelected('p1'), isFalse);
      expect(vm.isSelected('c1'), isTrue);
      expect(vm.selectedCount, 1);
    });

    test('every copy is built from visible rows only', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();
      await vm.setActionVisible(ActivityAction.prioritized, false);

      // A day copy and the "everything shown" copy work from the loaded days.
      final everything = vm.days.map((d) => d.digest()).join('\n\n');
      expect(everything, isNot(contains('Re-prioritised')));
      expect(everything, contains('Added: "Node c1"'));
      expect(everything, contains('Deleted: "Node d1"'));
      expect(everything, contains('Added: "Node c2"'));

      // The ticked copy: a whole-day tick covers only what that day shows.
      vm.setDaySelected(vm.days.first, true);
      final ticked = [
        for (final day in vm.days) day.digestOf(vm.selectedIn(day)),
      ].where((d) => d.isNotEmpty).join('\n\n');
      expect(vm.selectedCount, 2);
      expect(ticked, isNot(contains('Re-prioritised')));
      expect(ticked, contains('— 2 changes'));
    });

    test('a stored filter is applied by the one and only first request',
        () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(
        log,
        filterRepository:
            InMemoryActivityFilterRepository({ActivityAction.prioritized}),
      );

      await vm.load();

      expect(log.actionsAsked, hasLength(1));
      expect(log.actionsAsked.single,
          isNot(contains(ActivityAction.prioritized)));
      expect(vm.isFiltered, isTrue);
      expect(shownIds(vm), ['d1', 'c1', 'c2']);
    });

    test('the stored filter is read once, not on every reload', () async {
      final store =
          InMemoryActivityFilterRepository({ActivityAction.prioritized});
      final log = mixedLog();
      final vm = ActivityLogViewModel(log, filterRepository: store);
      await vm.load();

      // Something else writes the store; this screen keeps its own state.
      await store.saveHidden({});
      await vm.load();

      expect(vm.hiddenActions, {ActivityAction.prioritized});
    });

    test('a change is saved for the next visit', () async {
      final store = InMemoryActivityFilterRepository();
      final vm = ActivityLogViewModel(mixedLog(), filterRepository: store);
      await vm.load();

      await vm.setActionVisible(ActivityAction.prioritized, false);
      await vm.setActionVisible(ActivityAction.moved, false);

      expect(await store.loadHidden(),
          {ActivityAction.prioritized, ActivityAction.moved});

      final next = ActivityLogViewModel(mixedLog(), filterRepository: store);
      await next.load();
      expect(next.hiddenActions,
          {ActivityAction.prioritized, ActivityAction.moved});
    });

    test('hiding every type asks nothing and shows nothing', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();

      for (final action in ActivityAction.values) {
        await vm.setActionVisible(action, false);
      }
      final asked = log.actionsAsked.length;
      await vm.load();

      expect(log.actionsAsked, hasLength(asked));
      expect(vm.visibleActions, isEmpty);
      expect(vm.days, isEmpty);
      expect(vm.error, isNull);
      expect(vm.isLoading, isFalse);
    });

    test('a stored "everything hidden" makes no request at all', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(
        log,
        filterRepository:
            InMemoryActivityFilterRepository(ActivityAction.values.toSet()),
      );

      await vm.load();

      expect(log.actionsAsked, isEmpty);
      expect(vm.days, isEmpty);
      expect(vm.error, isNull);
    });

    test('a failed save leaves the screen working', () async {
      final store = _FailingFilterStore();
      final log = mixedLog();
      final vm = ActivityLogViewModel(log, filterRepository: store);
      await vm.load();

      await vm.setActionVisible(ActivityAction.prioritized, false);
      await Future<void>.delayed(Duration.zero);

      expect(store.saves, 1);
      expect(vm.error, isNull);
      expect(log.actionsAsked, hasLength(2));
      expect(shownIds(vm), ['d1', 'c1', 'c2']);
    });

    test('an unreadable stored filter shows everything', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log, filterRepository: _ThrowingStore());

      await vm.load();

      expect(vm.isFiltered, isFalse);
      expect(vm.error, isNull);
      expect(log.actionsAsked.single, isNull);
    });

    test('a slow older reload cannot overwrite a newer filter', () async {
      final log = mixedLog();
      final vm = ActivityLogViewModel(log);
      await vm.load();

      // The first toggle's request hangs; the second one answers at once.
      final slow = Completer<void>();
      log.gate = slow;
      final first = vm.setActionVisible(ActivityAction.prioritized, false);
      log.gate = null;
      await vm.setActionVisible(ActivityAction.deleted, false);
      expect(shownIds(vm), ['c1', 'c2']);

      slow.complete();
      await first;

      expect(shownIds(vm), ['c1', 'c2']);
      expect(vm.isLoading, isFalse);
    });
  });
}
