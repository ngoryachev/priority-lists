import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/models/priority.dart';
import '../../domain/repositories/priority_filter_repository.dart';

/// Global priority-visibility filter shared across screens.
///
/// [level] selects the lowest [Priority.value] that is still visible:
///   * 1 — only `critical`
///   * 2 — `critical` + `high`
///   * 3 — `critical` + `high` + `medium`
///   * 4 — every priority (default)
///
/// The level belongs to the account. Every choice goes to the server, which is
/// what other devices read, and to this device's own copy, which stands in
/// when the server cannot be read or has nothing stored. Persistence is
/// best-effort throughout: a store that fails never shows on screen, and
/// without stores the level simply lives as long as the process.
class FilterViewModel extends ChangeNotifier {
  static const int minLevel = 1;
  static const int maxLevel = 4;

  final PriorityFilterRepository? _remote;
  final PriorityFilterRepository? _local;

  /// Read lazily, not captured: this view model is registered above the
  /// `AuthGate` and so outlives a sign-out.
  final String? Function() _currentUserId;

  int _level = maxLevel;

  /// The account [_level] belongs to; null while nobody was signed in.
  String? _ownerId;

  /// Whether [_level] was chosen or read, as opposed to being the default.
  /// This device's copy only ever replaces the default.
  bool _known = false;

  /// Counts the user's choices, so a read can tell that one was made since it
  /// started — including a tap that left the level as it was.
  int _choices = 0;

  /// Numbers the server reads, so an earlier one that returns late can tell
  /// that a later one has already answered.
  int _reads = 0;
  int _answeredRead = 0;

  /// Writes are chained so an older level can never land after a newer one.
  /// The two stores have separate chains, so a server that fails or hangs
  /// never holds up this device's copy; the server has one chain per account,
  /// so one account's hung write never holds up another's.
  Future<void> _localQueue = Future.value();
  final Map<String, Future<void>> _remoteQueues = {};

  bool _disposed = false;

  FilterViewModel({
    PriorityFilterRepository? remote,
    PriorityFilterRepository? local,
    String? Function()? currentUserId,
  }) : _remote = remote,
       _local = local,
       _currentUserId = currentUserId ?? _nobody;

  static String? _nobody() => null;

  /// The level of whoever is signed in right now. Another account's level is
  /// never shown, even before anything was read for the new one.
  int get level => _ownerId == _currentUserId() ? _level : maxLevel;

  bool isVisible(Priority priority) => priority.value <= level;

  /// Completes once every write asked for so far has finished (or failed).
  Future<void> get idle => Future.wait([_localQueue, ..._remoteQueues.values]);

  /// Records the user's choice. A tap on the level that is already active is a
  /// choice too: it is stored, and a read in flight must not undo it.
  void setLevel(int level) {
    if (level < minLevel || level > maxLevel) return;
    final userId = _currentUserId();
    final reset = _adoptAccount(userId);
    final changed = level != _level;
    _level = level;
    _known = true;
    _choices++;
    if (userId != null) {
      _saveLocal(userId, level);
      _saveRemote(userId, level);
    }
    if (reset || changed) notifyListeners();
  }

  /// Brings in the level another device chose, or this device's copy of it.
  ///
  /// The two are read side by side, so the copy is on screen even while the
  /// server read hangs. Never throws; a read that gives nothing to go on
  /// leaves the level as it is.
  Future<void> reload() async {
    if (_disposed) return;
    final userId = _currentUserId();
    if (_adoptAccount(userId)) notifyListeners();
    if (userId == null) return;
    await Future.wait([_readLocal(userId), _readRemote(userId)]);
  }

  /// Starts over from the default when somebody else has signed in. Answers
  /// whether that replaced a level a mounted screen may still be showing.
  bool _adoptAccount(String? userId) {
    if (_ownerId == userId) return false;
    final replaced = _level != maxLevel;
    _ownerId = userId;
    _level = maxLevel;
    _known = false;
    return replaced;
  }

  Future<void> _readLocal(String userId) async {
    final local = _local;
    if (local == null) return;
    await _localQueue;
    final int? stored;
    try {
      stored = parsePriorityFilter(await local.load(userId));
    } catch (_) {
      return;
    }
    if (stored == null || _known || !_isCurrent(userId)) return;
    _show(stored);
  }

  Future<void> _readRemote(String userId) async {
    final remote = _remote;
    if (remote == null) return;
    final read = ++_reads;
    final choices = _choices;
    // Our own pending write first: reading across it would bring back the
    // level the user has just left.
    await _remoteQueues[userId];
    if (!_isCurrent(userId)) return;
    final int? stored;
    try {
      stored = parsePriorityFilter(await remote.load(userId));
    } catch (_) {
      return;
    }
    if (!_isCurrent(userId) || choices != _choices || read < _answeredRead) {
      return;
    }
    _answeredRead = read;
    if (stored == null) return;
    // Only this device's copy, never back to the server: it is not a choice.
    // Queued before anything else can run, so a later choice lands after it.
    _saveLocal(userId, stored);
    _show(stored);
  }

  /// Whether an answer read for [userId] may still be applied.
  bool _isCurrent(String userId) =>
      !_disposed && _ownerId == userId && _currentUserId() == userId;

  void _show(int level) {
    _known = true;
    if (level == _level) return;
    _level = level;
    notifyListeners();
  }

  void _saveLocal(String userId, int level) {
    final local = _local;
    if (local == null) return;
    _localQueue = _localQueue
        .then((_) => local.save(userId, level))
        .catchError((_) {});
  }

  void _saveRemote(String userId, int level) {
    final remote = _remote;
    if (remote == null) return;
    _remoteQueues[userId] = (_remoteQueues[userId] ?? Future<void>.value())
        .then((_) async {
          // Whoever is signed in by the time this write's turn comes may not
          // be the one who made the choice.
          if (_currentUserId() != userId) return;
          await remote.save(userId, level);
        })
        .catchError((_) {});
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
