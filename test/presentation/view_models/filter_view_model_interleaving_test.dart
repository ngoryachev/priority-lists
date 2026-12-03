import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/domain/repositories/priority_filter_repository.dart';
import 'package:priority_lists/presentation/view_models/filter_view_model.dart';

/// Taps, reads, account switches and answers arriving in seeded random orders,
/// checked against the rules that must hold in every one of them. The named
/// cases live in `filter_view_model_test.dart`.

/// The levels each account ever uses. They do not overlap, so a level that
/// leaks from one account to the other is recognisable. 4 is the default.
const levels = {
  'alice': [1, 2],
  'bob': [3],
};

/// A store whose every call waits until the test lets it through, in any order.
class _Store implements PriorityFilterRepository {
  final Map<String, int> values = {};
  final List<void Function(bool ok)> held = [];
  final void Function(String userId, int level)? onSave;
  final Map<String, int> _saving = {};
  bool hold = true;

  /// Broken rules seen inside a call. Collected, because the view model
  /// swallows whatever a store throws — a failed `expect` included.
  final List<String> violations = [];

  _Store({this.onSave});

  @override
  Future<int?> load(String userId) {
    if (!hold) return Future.value(values[userId]);
    final answer = Completer<int?>();
    // Read when asked, answered later: the answer may be stale by then.
    final value = values[userId];
    held.add(
      (ok) => ok ? answer.complete(value) : answer.completeError('offline'),
    );
    return answer.future;
  }

  @override
  Future<void> save(String userId, int level) {
    onSave?.call(userId, level);
    if (!levels[userId]!.contains(level)) {
      violations.add('a foreign level $level saved for $userId');
    }
    if ((_saving[userId] ?? 0) != 0) violations.add('two writes at once');
    if (!hold) {
      values[userId] = level;
      return Future.value();
    }
    _saving[userId] = 1;
    final done = Completer<void>();
    held.add((ok) {
      _saving[userId] = 0;
      if (ok) values[userId] = level;
      ok ? done.complete() : done.completeError('offline');
    });
    return done.future;
  }
}

Future<void> settle() => Future<void>.delayed(Duration.zero);

Future<void> run(int seed) async {
  final random = Random(seed);
  var user = 'alice';
  final choices = <String, List<int>>{'alice': [], 'bob': []};
  final sent = <String, int>{'alice': 0, 'bob': 0};

  final misplaced = <String>[];
  final server = _Store(
    onSave: (userId, level) {
      if (userId != user) misplaced.add('written while $user is signed in');
      // Only choices reach the server, in the order they were made.
      final at = choices[userId]!.indexOf(level, sent[userId]!);
      if (at == -1) {
        misplaced.add('an echo, or a write out of order');
      } else {
        sent[userId] = at + 1;
      }
    },
  );
  final local = _Store();
  final filter = FilterViewModel(
    remote: server,
    local: local,
    currentUserId: () => user,
  );
  var shown = filter.level;
  filter.addListener(() => shown = filter.level);

  /// The last choice, until a read that started after it may replace it.
  int? pinned;

  T pick<T>(List<T> from) => from[random.nextInt(from.length)];

  for (var step = 0; step < 60; step++) {
    switch (random.nextInt(10)) {
      case 0 || 1:
        final level = pick(levels[user]!);
        choices[user]!.add(level);
        filter.setLevel(level);
        pinned = level;
      case 2 || 3:
        unawaited(filter.reload());
        pinned = null;
      case 4:
        user = user == 'alice' ? 'bob' : 'alice';
        pinned = null;
        // The gate mounts a new screen, which builds and then reads.
        shown = filter.level;
        expect(shown, 4, reason: 'a level shown before anything was read');
        unawaited(filter.reload());
      case 5:
        // Another device of either account.
        final account = pick(levels.keys.toList());
        server.values[account] = pick(levels[account]!);
      default:
        final store = random.nextBool() ? server : local;
        if (store.held.isNotEmpty) {
          store.held.removeAt(random.nextInt(store.held.length))(
            random.nextInt(4) != 0,
          );
        }
    }
    if (random.nextBool()) await settle();
    expect([4, ...levels[user]!], contains(filter.level));
    expect(shown, filter.level, reason: 'changed without a notification');
    if (pinned != null) expect(filter.level, pinned);
  }

  // Everything gets through, and one last read brings the device in line.
  server.hold = local.hold = false;
  while (server.held.isNotEmpty || local.held.isNotEmpty) {
    for (final store in [server, local]) {
      while (store.held.isNotEmpty) {
        store.held.removeAt(0)(true);
      }
    }
    await settle();
  }
  await filter.reload();
  await filter.idle;
  final stored = server.values[user];
  if (stored != null) {
    expect(filter.level, stored);
    expect(local.values[user], stored);
  }
  expect([...misplaced, ...server.violations, ...local.violations], isEmpty);
  filter.dispose();
}

void main() {
  test('the rules hold whatever order things happen in', () async {
    for (var seed = 0; seed < 300; seed++) {
      try {
        await run(seed);
      } on TestFailure catch (failure) {
        fail('seed $seed: ${failure.message}');
      }
    }
  });
}
