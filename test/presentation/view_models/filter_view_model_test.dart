import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/repositories/priority_filter_repository.dart';
import 'package:priority_lists/presentation/view_models/filter_view_model.dart';

const alice = 'alice';
const bob = 'bob';

/// One store, by user: either the server or a device's `shared_preferences`.
///
/// With [holdLoads] / [holdSaves] every call waits for the test to finish it,
/// in whichever order the test likes.
class _Store implements PriorityFilterRepository {
  final Map<String, int> values;
  bool failLoads = false;
  bool failSaves = false;
  bool holdLoads = false;
  bool holdSaves = false;

  final List<Completer<int?>> loads = [];
  final List<Completer<void>> heldSaves = [];
  final List<(String, int)> saves = [];

  _Store([Map<String, int>? values]) : values = {...?values};

  @override
  Future<int?> load(String userId) async {
    if (failLoads) throw StateError('offline');
    if (holdLoads) {
      final completer = Completer<int?>();
      loads.add(completer);
      return completer.future;
    }
    return values[userId];
  }

  @override
  Future<void> save(String userId, int level) async {
    saves.add((userId, level));
    if (holdSaves) {
      final completer = Completer<void>();
      heldSaves.add(completer);
      await completer.future;
    }
    if (failSaves) throw StateError('offline');
    values[userId] = level;
  }
}

/// A device: its own copy, its own signed-in user, the server it talks to.
class _Device {
  final _Store server;
  final _Store local;
  String? user;
  int notified = 0;
  late FilterViewModel filter;

  _Device(this.server, {_Store? local, this.user = alice})
    : local = local ?? _Store() {
    start();
  }

  /// A fresh process on the same device.
  void start() {
    notified = 0;
    filter = FilterViewModel(
      remote: server,
      local: local,
      currentUserId: () => user,
    )..addListener(() => notified++);
  }
}

/// Lets everything that can run without a held call finish.
Future<void> settle() => Future<void>.delayed(Duration.zero);

void main() {
  group('without stores', () {
    test('works in memory, and a reload changes nothing', () async {
      final filter = FilterViewModel();
      expect(filter.level, 4);
      filter.setLevel(2);
      await filter.reload();
      expect(filter.level, 2);
      expect(filter.isVisible(Priority.high), isTrue);
      expect(filter.isVisible(Priority.medium), isFalse);
    });

    test('a level out of range is ignored', () async {
      final device = _Device(_Store());
      device.filter
        ..setLevel(0)
        ..setLevel(5);
      await device.filter.idle;
      expect(device.filter.level, 4);
      expect(device.notified, 0);
      expect(device.server.saves, isEmpty);
      expect(device.local.saves, isEmpty);
    });
  });

  group('two devices of one account', () {
    test('a choice reaches the other at launch and on a reload', () async {
      final server = _Store();
      final laptop = _Device(server);
      laptop.filter.setLevel(1);
      await laptop.filter.idle;

      final phone = _Device(server);
      await phone.filter.reload();
      expect(phone.filter.level, 1);

      laptop.filter.setLevel(3);
      await laptop.filter.idle;
      await phone.filter.reload();
      expect(phone.filter.level, 3);
    });

    test('going back to 4 carries over too', () async {
      final server = _Store({alice: 1});
      final laptop = _Device(server);
      final phone = _Device(server);
      await laptop.filter.reload();
      await phone.filter.reload();
      expect(phone.filter.level, 1);

      laptop.filter.setLevel(4);
      await laptop.filter.idle;
      await phone.filter.reload();
      expect(phone.filter.level, 4);
    });
  });

  group('a restart', () {
    test('offline brings back the last choice', () async {
      final device = _Device(_Store());
      device.filter.setLevel(2);
      await device.filter.idle;

      device.server.failLoads = true;
      device.start();
      await device.filter.reload();
      expect(device.filter.level, 2);
    });

    test('offline brings back a level only ever read from the server', () async {
      final device = _Device(_Store({alice: 3}));
      await device.filter.reload();
      await device.filter.idle;

      device.server.failLoads = true;
      device.start();
      await device.filter.reload();
      expect(device.filter.level, 3);
    });

    test('shows the local copy while the server read hangs', () async {
      final device = _Device(
        _Store()..holdLoads = true,
        local: _Store({alice: 2}),
      );
      unawaited(device.filter.reload());
      await settle();
      expect(device.filter.level, 2);

      device.server.loads.single.complete(1);
      await settle();
      expect(device.filter.level, 1);
      expect(device.local.values[alice], 1);
    });

    test('the server wins over a local copy that is read later', () async {
      final device = _Device(
        _Store({alice: 1}),
        local: _Store()..holdLoads = true,
      );
      unawaited(device.filter.reload());
      await settle();
      expect(device.filter.level, 1);

      device.local.loads.single.complete(3);
      await settle();
      expect(device.filter.level, 1);
    });

    test('falls back to the local copy when the server holds NULL', () async {
      final device = _Device(_Store(), local: _Store({alice: 2}));
      await device.filter.reload();
      expect(device.filter.level, 2);
      // The fallback is not a choice either.
      await device.filter.idle;
      expect(device.server.saves, isEmpty);
    });

    test('shows everything when neither store has anything', () async {
      final device = _Device(_Store());
      await device.filter.reload();
      expect(device.filter.level, 4);

      device
        ..server.failLoads = true
        ..local.failLoads = true;
      await device.filter.reload();
      expect(device.filter.level, 4);
      expect(device.notified, 0);
    });
  });

  group('a choice during a read', () {
    test('is not overwritten by the older answer', () async {
      final device = _Device(_Store()..holdLoads = true);
      unawaited(device.filter.reload());
      await settle();

      device.filter.setLevel(2);
      device.server.loads.single.complete(1);
      await settle();

      expect(device.filter.level, 2);
      expect(device.server.values[alice], 2);
      expect(device.local.values[alice], 2);
    });

    test('is not overwritten by the local copy', () async {
      final device = _Device(
        _Store()..failLoads = true,
        local: _Store()..holdLoads = true,
      );
      unawaited(device.filter.reload());
      await settle();

      device.filter.setLevel(2);
      device.local.loads.single.complete(1);
      await settle();
      expect(device.filter.level, 2);
    });

    test('counts when the level was already active, without a notification', () async {
      final device = _Device(_Store()..holdLoads = true);
      unawaited(device.filter.reload());
      await settle();

      device.filter.setLevel(4);
      expect(device.notified, 0);
      device.server.loads.single.complete(1);
      await settle();

      expect(device.filter.level, 4);
      expect(device.notified, 0);
      expect(device.server.values[alice], 4);
      expect(device.local.values[alice], 4);
    });

    test('a reload waits for the pending write of the choice', () async {
      final device = _Device(_Store({alice: 1})..holdSaves = true);
      device.filter.setLevel(3);
      unawaited(device.filter.reload());
      await settle();
      expect(device.filter.level, 3);

      device.server.heldSaves.single.complete();
      await settle();
      expect(device.filter.level, 3);
      expect(device.server.values[alice], 3);
    });
  });

  group('a level read from the server', () {
    test('is never written back to it', () async {
      final device = _Device(_Store({alice: 1}));
      await device.filter.reload();
      await device.filter.reload();
      await device.filter.idle;

      expect(device.filter.level, 1);
      expect(device.notified, 1);
      expect(device.server.saves, isEmpty);
      expect(device.local.values[alice], 1);
    });

    test('does not land over a newer choice in the local copy', () async {
      final device = _Device(
        _Store({alice: 1}),
        local: _Store()..holdSaves = true,
      );
      await device.filter.reload();
      await settle();
      // The copy of the server's 1 is still being written.
      device.filter.setLevel(3);
      await settle();
      expect(device.local.saves, [(alice, 1)]);

      device.local.heldSaves.first.complete();
      await settle();
      device.local.heldSaves.last.complete();
      await device.filter.idle;
      expect(device.local.saves, [(alice, 1), (alice, 3)]);
      expect(device.local.values[alice], 3);
    });

    test('an earlier read returning later does not override a later one', () async {
      final device = _Device(_Store()..holdLoads = true);
      unawaited(device.filter.reload());
      unawaited(device.filter.reload());
      await settle();

      device.server.loads[1].complete(2);
      await settle();
      device.server.loads[0].complete(1);
      await settle();

      expect(device.filter.level, 2);
      expect(device.local.values[alice], 2);
    });

    test('an earlier read still counts when the later one failed', () async {
      final device = _Device(_Store()..holdLoads = true);
      unawaited(device.filter.reload());
      unawaited(device.filter.reload());
      await settle();

      device.server.loads[1].completeError(StateError('offline'));
      await settle();
      device.server.loads[0].complete(1);
      await settle();
      expect(device.filter.level, 1);
    });
  });

  group('failures', () {
    test('a failed or empty read on a later reload keeps the level', () async {
      final device = _Device(_Store({alice: 1}));
      await device.filter.reload();

      device.server.failLoads = true;
      await device.filter.reload();
      expect(device.filter.level, 1);

      device.server
        ..failLoads = false
        ..values.clear();
      await device.filter.reload();
      expect(device.filter.level, 1);
      expect(device.notified, 1);
    });

    test('a failed server write keeps the local copy and later writes', () async {
      final device = _Device(_Store()..failSaves = true);
      device.filter.setLevel(2);
      await device.filter.idle;
      expect(device.filter.level, 2);
      expect(device.local.values[alice], 2);

      device.server.failSaves = false;
      device.filter.setLevel(3);
      await device.filter.idle;
      expect(device.server.values[alice], 3);
    });

    test('a hung server write does not hold up the local copy', () async {
      final device = _Device(_Store()..holdSaves = true);
      device.filter
        ..setLevel(2)
        ..setLevel(1);
      await settle();
      expect(device.local.values[alice], 1);
    });

    test('a failed local write still reaches the server', () async {
      final device = _Device(_Store(), local: _Store()..failSaves = true);
      device.filter.setLevel(2);
      await device.filter.idle;
      expect(device.server.values[alice], 2);
    });

    test('a read outliving the view model is dropped', () async {
      final device = _Device(_Store()..holdLoads = true);
      unawaited(device.filter.reload());
      await settle();

      device.filter.dispose();
      device.server.loads.single.complete(1);
      await settle();
      expect(device.notified, 0);
      expect(device.local.saves, isEmpty);
      await device.filter.reload();
    });
  });

  test('rapid switches are written one at a time and end on the last', () async {
    final device = _Device(_Store()..holdSaves = true);
    for (final level in [1, 3, 2]) {
      device.filter.setLevel(level);
    }
    expect(device.filter.level, 2);
    for (var i = 0; i < 3; i++) {
      await settle();
      // The next write only starts once the previous one is done.
      expect(device.server.saves, hasLength(i + 1));
      device.server.heldSaves[i].complete();
    }
    await device.filter.idle;
    expect(device.server.saves, [(alice, 1), (alice, 3), (alice, 2)]);
    expect(device.server.values[alice], 2);
    expect(device.local.values[alice], 2);
  });

  group('bad values', () {
    for (final bad in [0, 5, -1]) {
      test('$bad on the server falls back to the local copy', () async {
        final device = _Device(
          _Store({alice: bad}),
          local: _Store({alice: 2}),
        );
        await device.filter.reload();
        await device.filter.idle;
        expect(device.filter.level, 2);
        expect(device.local.values[alice], 2);
      });

      test('$bad in both stores shows everything', () async {
        final device = _Device(
          _Store({alice: bad}),
          local: _Store({alice: bad}),
        );
        await device.filter.reload();
        expect(device.filter.level, 4);
      });
    }

    test('only an integer from 1 to 4 parses', () {
      for (final good in [1, 2, 3, 4]) {
        expect(parsePriorityFilter(good), good);
      }
      for (final bad in [null, 0, 5, -1, 2.5, '2', true, <int>[2]]) {
        expect(parsePriorityFilter(bad), isNull, reason: '$bad');
      }
    });
  });

  group('an account switch', () {
    test('hides the old level at once, before anything is read', () async {
      final device = _Device(_Store({alice: 1})..holdLoads = true);
      device.filter.setLevel(1);
      await device.filter.idle;

      device.user = bob;
      expect(device.filter.level, 4);
      expect(device.filter.isVisible(Priority.low), isTrue);
      unawaited(device.filter.reload());
      await settle();
      expect(device.filter.level, 4);

      device.server.loads.single.complete(3);
      await settle();
      expect(device.filter.level, 3);
      expect(device.local.values, {alice: 1, bob: 3});
    });

    test('a tap on the level the old account had still notifies', () async {
      final device = _Device(_Store());
      device.filter.setLevel(1);
      device.user = bob;
      device.filter.setLevel(1);
      expect(device.filter.level, 1);
      expect(device.notified, 2);
    });

    test('offline does not give the new account the old local copy', () async {
      final device = _Device(_Store()..failLoads = true);
      device.filter.setLevel(1);
      await device.filter.idle;

      device.user = bob;
      await device.filter.reload();
      expect(device.filter.level, 4);

      // Back again: the first account still has its own.
      device.user = alice;
      await device.filter.reload();
      expect(device.filter.level, 1);
    });

    test('drops the writes still queued for the old account', () async {
      final device = _Device(_Store()..holdSaves = true);
      device.filter
        ..setLevel(1)
        ..setLevel(2);
      await settle();
      expect(device.server.saves, [(alice, 1)]);

      device.user = bob;
      device.server.heldSaves.single.complete();
      await device.filter.idle;
      expect(device.server.saves, [(alice, 1)]);
      expect(device.server.values.containsKey(bob), isFalse);
      // This device's copy is the old account's own, so it is kept.
      expect(device.local.values, {alice: 2});
    });

    test('a hung write of the old account does not block the new one', () async {
      final device = _Device(_Store()..holdSaves = true);
      device.filter.setLevel(1);
      await settle();

      device.user = bob;
      device.server.holdSaves = false;
      device.filter.setLevel(3);
      await settle();
      expect(device.server.values, {bob: 3});
      await device.filter.reload();
      expect(device.filter.level, 3);
    });

    test('a read finishing under the new account changes nothing', () async {
      final device = _Device(
        _Store()..holdLoads = true,
        local: _Store()..holdLoads = true,
      );
      unawaited(device.filter.reload());
      await settle();

      device.user = bob;
      device.server.loads.single.complete(1);
      device.local.loads.single.complete(1);
      await settle();
      expect(device.filter.level, 4);
      expect(device.local.saves, isEmpty);
      expect(device.server.saves, isEmpty);
    });

    test('an old read does not displace what the new account read', () async {
      final device = _Device(_Store()..holdLoads = true);
      unawaited(device.filter.reload());
      await settle();
      device.user = bob;
      unawaited(device.filter.reload());
      await settle();

      device.server.loads[1].complete(3);
      await settle();
      device.server.loads[0].complete(1);
      await settle();
      expect(device.filter.level, 3);
      expect(device.local.values, {bob: 3});
    });

    test('a choice with nobody signed in is not stored or inherited', () async {
      final device = _Device(_Store(), user: null);
      device.filter.setLevel(1);
      await device.filter.reload();
      await device.filter.idle;
      expect(device.filter.level, 1);
      expect(device.server.saves, isEmpty);
      expect(device.local.saves, isEmpty);

      device.user = alice;
      expect(device.filter.level, 4);
      await device.filter.reload();
      expect(device.filter.level, 4);
    });
  });
}
