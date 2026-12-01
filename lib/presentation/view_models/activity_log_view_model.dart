import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../data/repositories/in_memory_activity_filter_repository.dart';
import '../../domain/models/activity_event.dart';
import '../../domain/repositories/activity_filter_repository.dart';
import '../../domain/repositories/activity_log_repository.dart';

/// Backs the history screen: loads the log and hands it over grouped by day.
class ActivityLogViewModel extends ChangeNotifier {
  /// How far back the screen looks by default. A standup is about the last day
  /// or two; a fortnight covers "what did I do since the last one".
  static const int defaultDays = 14;

  final ActivityLogRepository _repository;
  final ActivityFilterRepository _filterRepository;

  List<ActivityDay> _days = [];
  bool _isLoading = false;
  String? _error;
  int _windowDays = defaultDays;

  /// Event ids the user ticked for the next copy. Empty means "no selection",
  /// which the screen reads as "copy everything" — not as "copy nothing".
  final Set<String> _selectedIds = {};

  /// Kinds of event the user chose not to see. Empty means everything shows.
  Set<ActivityAction> _hidden = {};

  /// Whether the stored filter was read yet. It is read once, by the first
  /// load, so that load already asks for the filtered rows.
  bool _filterRestored = false;

  /// Bumped by every load; a response from an older load is dropped, so quick
  /// toggles cannot leave an earlier filter's rows on screen.
  int _loadGeneration = 0;

  /// [filterRepository] keeps the hidden kinds between visits; without one
  /// the filter lasts as long as this view model.
  ActivityLogViewModel(
    this._repository, {
    ActivityFilterRepository? filterRepository,
  }) : _filterRepository =
            filterRepository ?? InMemoryActivityFilterRepository();

  List<ActivityDay> get days => _days;
  bool get isLoading => _isLoading;
  String? get error => _error;
  int get windowDays => _windowDays;

  Set<ActivityAction> get hiddenActions => Set.unmodifiable(_hidden);

  /// True while at least one kind is hidden.
  bool get isFiltered => _hidden.isNotEmpty;

  bool isActionVisible(ActivityAction action) => !_hidden.contains(action);

  /// The kinds that show, in enum order.
  Set<ActivityAction> get visibleActions =>
      {...ActivityAction.values.where(isActionVisible)};

  /// Shows or hides one kind of event, remembers it, and reloads. Hiding every
  /// kind is allowed: the screen then shows its empty state.
  Future<void> setActionVisible(ActivityAction action, bool visible) {
    final changed = visible ? _hidden.remove(action) : _hidden.add(action);
    if (!changed) return Future.value();
    _persistFilter();
    return load();
  }

  /// Drops the filter altogether.
  Future<void> showAllActions() {
    if (_hidden.isEmpty) return Future.value();
    _hidden = {};
    _persistFilter();
    return load();
  }

  bool get hasSelection => _selectedIds.isNotEmpty;
  int get selectedCount => _selectedIds.length;

  bool isSelected(String eventId) => _selectedIds.contains(eventId);

  /// The ticked events of one day, in the day's own order (newest first).
  List<ActivityEvent> selectedIn(ActivityDay day) =>
      day.events.where((e) => _selectedIds.contains(e.id)).toList();

  void setEventSelected(String eventId, bool selected) {
    if (selected ? _selectedIds.add(eventId) : _selectedIds.remove(eventId)) {
      notifyListeners();
    }
  }

  /// Ticks or unticks every row of [day] — what the day header's checkbox does.
  void setDaySelected(ActivityDay day, bool selected) {
    final ids = day.events.map((e) => e.id);
    if (selected) {
      _selectedIds.addAll(ids);
    } else {
      _selectedIds.removeAll(ids);
    }
    notifyListeners();
  }

  Future<void> load({int? windowDays}) async {
    if (windowDays != null) _windowDays = windowDays;
    final generation = ++_loadGeneration;
    _isLoading = true;
    _error = null;
    // A reload, a new period or a new filter shows a different set of rows, so
    // whatever was ticked no longer means what the user ticked it for.
    _selectedIds.clear();
    notifyListeners();

    try {
      if (!_filterRestored) {
        _filterRestored = true;
        final stored = await _storedFilter();
        // A toggle made meanwhile wins over what was stored.
        if (generation != _loadGeneration) return;
        _hidden = stored;
      }
      final visible = visibleActions;
      final List<ActivityEvent> events;
      if (visible.isEmpty) {
        // Nothing can match; no need to ask.
        events = const [];
      } else {
        // Counted in calendar days including today, so "Today" means from
        // this morning and "Last 7 days" covers this day and the six before.
        final today = DateTime.now();
        final since = DateTime(today.year, today.month, today.day)
            .subtract(Duration(days: _windowDays - 1));
        events = await _repository.recent(
          since: since,
          actions: isFiltered ? visible : null,
        );
      }
      if (generation != _loadGeneration) return;
      _days = ActivityDay.group(events);
      _pruneSelection();
    } catch (e) {
      if (generation != _loadGeneration) return;
      _error = e.toString();
      _days = [];
      _selectedIds.clear();
    } finally {
      // A newer load owns the spinner and the final notification.
      if (generation == _loadGeneration) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  Future<Set<ActivityAction>> _storedFilter() async {
    try {
      return {...await _filterRepository.loadHidden()};
    } catch (_) {
      // An unreadable filter shows everything rather than breaking the log.
      return {};
    }
  }

  /// Saves the filter without holding up the reload; a failed save only means
  /// the next visit starts from the previous filter.
  void _persistFilter() {
    // The filter changed, so whatever is stored no longer needs restoring.
    _filterRestored = true;
    final snapshot = {..._hidden};
    try {
      unawaited(
        _filterRepository.saveHidden(snapshot).catchError((Object _) {}),
      );
    } catch (_) {
      // A save that throws synchronously is ignored as well.
    }
  }

  /// Forgets ticks for events the loaded log no longer holds. The list stays
  /// on screen and tickable while a reload is in flight, so a row ticked
  /// during it can be missing from the log that arrives.
  void _pruneSelection() {
    if (_selectedIds.isEmpty) return;
    final present = {
      for (final day in _days)
        for (final event in day.events) event.id,
    };
    _selectedIds.retainWhere(present.contains);
  }
}
