import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_filter_repository.dart';
import 'package:priority_lists/data/repositories/in_memory_activity_log_repository.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/data/services/activity_logger.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:priority_lists/domain/models/priority.dart';
import 'package:priority_lists/domain/repositories/activity_filter_repository.dart';
import 'package:priority_lists/domain/repositories/activity_log_repository.dart';
import 'package:priority_lists/domain/repositories/priority_node_repository.dart';
import 'package:priority_lists/presentation/screens/activity_log_screen.dart';
import 'package:priority_lists/presentation/screens/node_screen.dart';
import 'package:priority_lists/presentation/view_models/filter_view_model.dart';
import 'package:priority_lists/presentation/view_models/node_tree_view_model.dart';
import 'package:provider/provider.dart';

ActivityEvent event(
  String id,
  DateTime at, {
  ActivityAction action = ActivityAction.created,
  String title = 'Node',
  List<String> path = const [],
  String details = '',
}) {
  return ActivityEvent(
    id: id,
    at: at,
    action: action,
    nodeId: 'n-$id',
    nodeTitle: title,
    path: path,
    details: details,
  );
}

DateTime todayAt(int hour) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day, hour);
}

Widget screen(ActivityLogRepository log, {ActivityFilterRepository? filter}) {
  return MaterialApp(
    home: MultiProvider(
      providers: [
        Provider<ActivityLogRepository>.value(value: log),
        if (filter != null)
          Provider<ActivityFilterRepository>.value(value: filter),
      ],
      child: const ActivityLogScreen(),
    ),
  );
}

void main() {
  late List<MethodCall> clipboard;

  setUp(() {
    clipboard = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard.add(call);
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('lists the day with its entries', (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Fix login', details: 'High'));
    await log.append(event('2', todayAt(10),
        action: ActivityAction.prioritized,
        title: 'Fix logout',
        path: ['Work'],
        details: 'Medium → High'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    expect(find.text('Today · 2 changes'), findsOneWidget);
    expect(find.text('Fix login'), findsOneWidget);
    expect(find.text('Medium → High · in Work'), findsOneWidget);
  });

  testWidgets('a mark row has its own icon, and every action has one',
      (tester) async {
    final log = InMemoryActivityLogRepository();
    // One row per action, so the two exhaustive switches behind the icon and
    // the colour are exercised rather than trusted.
    for (final (i, action) in ActivityAction.values.indexed) {
      await log.append(event('$i', todayAt(9).add(Duration(minutes: i)),
          action: action, title: action.name, details: 'd$i'));
    }
    await log.append(event('mark', todayAt(8),
        action: ActivityAction.marked,
        title: 'Fix login',
        details: '🔥 In progress'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('🔥 In progress'), findsOneWidget);
    // The mark's own icon, and no other row borrowing it.
    expect(find.byIcon(Icons.push_pin_outlined), findsNWidgets(2));
    expect(
      find.byTooltip('Marked'),
      findsNWidgets(2),
      reason: 'the row names the action it stands for',
    );
  });

  testWidgets('says so when the period is empty', (tester) async {
    await tester.pumpWidget(screen(InMemoryActivityLogRepository()));
    await tester.pumpAndSettle();

    expect(find.textContaining('Nothing recorded'), findsOneWidget);
  });

  testWidgets('copies the day as a standup digest', (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Fix login', details: 'High'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.copy));
    await tester.pumpAndSettle();

    expect(clipboard, hasLength(1));
    expect(
      clipboard.single.arguments['text'],
      contains('- Added: "Fix login" — High'),
    );
    expect(find.textContaining('Copied'), findsOneWidget);
  });

  testWidgets('copies everything shown when nothing is ticked', (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Today only'));
    await log.append(event('2', todayAt(9).subtract(const Duration(days: 1)),
        title: 'Yesterday only'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.copy_all));
    await tester.pumpAndSettle();

    final text = clipboard.single.arguments['text'] as String;
    expect(text, contains('- Added: "Today only"'));
    expect(text, contains('- Added: "Yesterday only"'));
    expect(find.text('Copied 2 days'), findsOneWidget);
  });

  testWidgets('the day copy takes only the ticked rows', (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'First'));
    await log.append(event('2', todayAt(10), title: 'Second'));
    await log.append(event('3', todayAt(11), title: 'Third'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    // Rows run newest first, after the day header's own checkbox.
    await tester.tap(find.byType(Checkbox).at(1)); // Third
    await tester.tap(find.byType(Checkbox).at(3)); // First
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.copy));
    await tester.pumpAndSettle();

    expect(clipboard, hasLength(1));
    final text = clipboard.single.arguments['text'] as String;
    expect(text, '''
${ActivityDay.formatDay(todayAt(9))} — 2 changes
- Added: "First"
- Added: "Third"''');
    expect(find.textContaining('Copied 2 changes from today'), findsOneWidget);
  });

  testWidgets('the app-bar copy takes the ticked rows across days',
      (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Today only'));
    await log.append(event('2', todayAt(9).subtract(const Duration(days: 1)),
        title: 'Yesterday only'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    // The second card is yesterday: its header, then its single row.
    await tester.tap(find.byType(Checkbox).at(3));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.copy_all));
    await tester.pumpAndSettle();

    final text = clipboard.single.arguments['text'] as String;
    expect(text, contains('- Added: "Yesterday only"'));
    expect(text, isNot(contains('Today only')));
    expect(find.text('Copied 1 change'), findsOneWidget);
  });

  testWidgets("a day's copy button is off while only other days are ticked",
      (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Today only'));
    await log.append(event('2', todayAt(9).subtract(const Duration(days: 1)),
        title: 'Yesterday only'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).at(1)); // today's only row
    await tester.pumpAndSettle();

    final buttons = tester
        .widgetList<IconButton>(find.widgetWithIcon(IconButton, Icons.copy))
        .toList();
    expect(buttons.first.onPressed, isNotNull);
    expect(buttons.last.onPressed, isNull);
  });

  testWidgets('the day header checkbox ticks and unticks all of its rows',
      (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'First'));
    await log.append(event('2', todayAt(10), title: 'Second'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [true, true, true]);

    // One row off leaves the header in its tri-state "some of them".
    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [null, false, true]);

    // From there the header ticks everything, and a second tap clears it.
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [true, true, true]);
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [false, false, false]);
  });

  testWidgets('reloading drops the ticks', (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'First'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [true, true]);

    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [false, false]);

    await tester.tap(find.byIcon(Icons.copy));
    await tester.pumpAndSettle();
    expect(find.text('Copied today'), findsOneWidget);
  });

  testWidgets('switching the period drops the ticks', (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'First'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.date_range));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Today').last);
    await tester.pumpAndSettle();

    expect(_checkboxValues(tester), [false, false]);
  });

  testWidgets('shows the text to copy by hand when the clipboard refuses',
      (tester) async {
    // What an insecure web origin does: the platform channel fails, so the
    // screen must not claim a copy it did not make.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        throw PlatformException(code: 'copy_fail');
      }
      return null;
    });

    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Fix login'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.copy));
    await tester.pumpAndSettle();

    expect(find.text('Copy it manually'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SelectableText),
        matching: find.textContaining('- Added: "Fix login"'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Copied'), findsNothing);
  });

  testWidgets('tapping a row ticks it, and unticking restores "copy all"',
      (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'First'));
    await log.append(event('2', todayAt(10), title: 'Second'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    // The row itself is a tap target, not only its checkbox.
    await tester.tap(find.text('First'));
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [null, false, true]);

    await tester.tap(find.text('First'));
    await tester.pumpAndSettle();
    expect(_checkboxValues(tester), [false, false, false]);

    // Back to no selection, so the day button takes the whole day again.
    await tester.tap(find.byIcon(Icons.copy));
    await tester.pumpAndSettle();
    final text = clipboard.single.arguments['text'] as String;
    expect(text, '''
${ActivityDay.formatDay(todayAt(9))} — 2 changes
- Added: "First"
- Added: "Second"''');
    expect(find.text('Copied today'), findsOneWidget);
  });

  testWidgets('the app-bar copy counts each day by its own ticked rows',
      (tester) async {
    final log = InMemoryActivityLogRepository();
    final yesterday = todayAt(9).subtract(const Duration(days: 1));
    await log.append(event('1', todayAt(9), title: 'Alpha'));
    await log.append(event('2', todayAt(10), title: 'Beta'));
    await log.append(event('3', todayAt(11), title: 'Gamma'));
    await log.append(event('4', yesterday, title: 'Delta'));
    await log.append(event('5', yesterday.add(const Duration(hours: 1)),
        title: 'Epsilon'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    // Today: header, Gamma, Beta, Alpha. Yesterday: header, Epsilon, Delta.
    await tester.tap(find.byType(Checkbox).at(1)); // Gamma
    await tester.tap(find.byType(Checkbox).at(3)); // Alpha
    await tester.tap(find.byType(Checkbox).at(6)); // Delta
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.copy_all));
    await tester.pumpAndSettle();

    expect(clipboard, hasLength(1));
    expect(clipboard.single.arguments['text'], '''
${ActivityDay.formatDay(todayAt(9))} — 2 changes
- Added: "Alpha"
- Added: "Gamma"

${ActivityDay.formatDay(yesterday)} — 1 change
- Added: "Delta"''');
    expect(find.text('Copied 3 changes'), findsOneWidget);
  });

  testWidgets('the ticked rows reach the manual-copy dialog as well',
      (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        throw PlatformException(code: 'copy_fail');
      }
      return null;
    });

    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9), title: 'Kept'));
    await log.append(event('2', todayAt(10), title: 'Dropped'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).at(2)); // Kept
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.copy));
    await tester.pumpAndSettle();

    final shown = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(shown.data, '''
${ActivityDay.formatDay(todayAt(9))} — 1 change
- Added: "Kept"''');
    expect(find.textContaining('Copied'), findsNothing);
  });

  testWidgets('the ticked rows fit a phone screen with long titles',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(9),
        title: 'A rather long node title that has to wrap on a narrow phone',
        path: ['Work', 'Backlog'],
        details: 'Medium → High'));
    await log.append(event('2', todayAt(10), title: 'Short one'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(Checkbox), findsNWidgets(3));

    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(_checkboxValues(tester), [null, true, false]);
  });

  testWidgets('the Today period keeps this morning and drops yesterday',
      (tester) async {
    final log = InMemoryActivityLogRepository();
    await log.append(event('1', todayAt(0), title: 'This morning'));
    await log.append(event('2',
        todayAt(23).subtract(const Duration(days: 1)),
        title: 'Last night'));

    await tester.pumpWidget(screen(log));
    await tester.pumpAndSettle();
    expect(find.text('Last night'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.date_range));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Today').last);
    await tester.pumpAndSettle();

    expect(find.text('This morning'), findsOneWidget);
    expect(find.text('Last night'), findsNothing);
  });

  group('type filter', () {
    Future<InMemoryActivityLogRepository> mixedLog() async {
      final log = InMemoryActivityLogRepository();
      await log.append(event('1', todayAt(9), title: 'Added thing'));
      await log.append(event('2', todayAt(10),
          action: ActivityAction.prioritized, title: 'Bumped thing'));
      await log.append(event('3', todayAt(11),
          action: ActivityAction.prioritized, title: 'Bumped again'));
      await log.append(event('4', todayAt(12),
          action: ActivityAction.deleted, title: 'Gone thing'));
      return log;
    }

    Finder filterCheckbox(String label) =>
        find.widgetWithText(CheckboxListTile, label);

    Future<void> hideInDialog(WidgetTester tester, List<String> labels) async {
      await tester.tap(find.byTooltip(RegExp('^Filter')));
      await tester.pumpAndSettle();
      for (final label in labels) {
        await tester.tap(filterCheckbox(label));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
    }

    testWidgets('the button is there and shows no filter to begin with',
        (tester) async {
      await tester.pumpWidget(screen(await mixedLog()));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.filter_alt_outlined), findsOneWidget);
      expect(find.byIcon(Icons.filter_alt), findsNothing);
      expect(find.byTooltip('Filter by type'), findsOneWidget);
    });

    testWidgets('unticking a type hides its rows and the dialog stays open',
        (tester) async {
      await tester.pumpWidget(screen(await mixedLog()));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.filter_alt_outlined));
      await tester.pumpAndSettle();
      expect(find.text('Show types'), findsOneWidget);
      for (final action in ActivityAction.values) {
        expect(filterCheckbox(action.label), findsOneWidget);
      }

      await tester.tap(filterCheckbox('Re-prioritised'));
      await tester.pumpAndSettle();

      // Still open, so another type can be switched in the same go.
      expect(find.text('Show types'), findsOneWidget);
      expect(
        tester
            .widget<CheckboxListTile>(filterCheckbox('Re-prioritised'))
            .value,
        isFalse,
      );

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(find.text('Bumped thing'), findsNothing);
      expect(find.text('Bumped again'), findsNothing);
      expect(find.text('Added thing'), findsOneWidget);
      expect(find.text('Gone thing'), findsOneWidget);
      expect(find.text('Today · 2 changes'), findsOneWidget);
    });

    testWidgets('the indicator comes on with a filter and goes with Show all',
        (tester) async {
      await tester.pumpWidget(screen(await mixedLog()));
      await tester.pumpAndSettle();

      await hideInDialog(tester, ['Re-prioritised']);

      expect(find.byIcon(Icons.filter_alt), findsOneWidget);
      expect(find.byIcon(Icons.filter_alt_outlined), findsNothing);
      expect(find.byTooltip('Filter on: 1 type hidden'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.filter_alt));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Show all'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.filter_alt_outlined), findsOneWidget);
      expect(find.byTooltip('Filter by type'), findsOneWidget);
      expect(find.text('Bumped thing'), findsOneWidget);
      expect(find.text('Today · 4 changes'), findsOneWidget);
    });

    testWidgets('the copy takes only what the filter leaves', (tester) async {
      await tester.pumpWidget(screen(await mixedLog()));
      await tester.pumpAndSettle();

      await hideInDialog(tester, ['Re-prioritised']);
      await tester.tap(find.byIcon(Icons.copy_all));
      await tester.pumpAndSettle();

      final text = clipboard.single.arguments['text'] as String;
      expect(text, contains('2 changes'));
      expect(text, contains('Added: "Added thing"'));
      expect(text, contains('Deleted: "Gone thing"'));
      expect(text, isNot(contains('Re-prioritised')));
    });

    testWidgets('hiding every type shows the filter-aware empty state',
        (tester) async {
      await tester.pumpWidget(screen(await mixedLog()));
      await tester.pumpAndSettle();

      await hideInDialog(
          tester, [for (final action in ActivityAction.values) action.label]);

      expect(find.textContaining('Nothing matches the filter'), findsOneWidget);
      expect(find.textContaining('Nothing recorded'), findsNothing);
      expect(find.textContaining('Could not load'), findsNothing);

      // Its own Show all brings the rows back.
      await tester.tap(find.widgetWithText(TextButton, 'Show all'));
      await tester.pumpAndSettle();
      expect(find.text('Today · 4 changes'), findsOneWidget);
    });

    testWidgets('the filter is the same after reopening the screen',
        (tester) async {
      final log = await mixedLog();
      final filter = InMemoryActivityFilterRepository();

      await tester.pumpWidget(screen(log, filter: filter));
      await tester.pumpAndSettle();
      await hideInDialog(tester, ['Re-prioritised']);

      // A fresh screen, as after leaving History and coming back.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(screen(log, filter: filter));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.filter_alt), findsOneWidget);
      expect(find.text('Bumped thing'), findsNothing);
      expect(find.text('Added thing'), findsOneWidget);
    });

    testWidgets('the route carries the filter storage across the Navigator',
        (tester) async {
      final log = await mixedLog();
      final filter =
          InMemoryActivityFilterRepository({ActivityAction.prioritized});

      // Provided below the Navigator, like the providers created after
      // sign-in: the pushed page only sees what the route carries over.
      await tester.pumpWidget(MaterialApp(
        home: MultiProvider(
          providers: [
            Provider<ActivityLogRepository>.value(value: log),
            Provider<ActivityFilterRepository>.value(value: filter),
          ],
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  Navigator.of(context).push(ActivityLogScreen.route(context)),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.filter_alt), findsOneWidget);
      expect(find.text('Bumped thing'), findsNothing);
      expect(find.text('Gone thing'), findsOneWidget);
    });
  });

  testWidgets('shows the failure instead of an empty log', (tester) async {
    await tester.pumpWidget(screen(_BrokenLog()));
    await tester.pumpAndSettle();

    expect(find.textContaining('Could not load the history'), findsOneWidget);
  });

  testWidgets('the root screen opens the history and logs what it did',
      (tester) async {
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final repository = InMemoryPriorityNodeRepository();
    final log = InMemoryActivityLogRepository();
    final logger = ActivityLogger(log);
    final vm = NodeTreeViewModel(repository, logger: logger);

    await tester.pumpWidget(MaterialApp(
      home: MultiProvider(
        providers: [
          Provider<PriorityNodeRepository>.value(value: repository),
          Provider<ActivityLogRepository>.value(value: log),
          ChangeNotifierProvider<NodeTreeViewModel>.value(value: vm),
          ChangeNotifierProvider(create: (_) => FilterViewModel()),
        ],
        child: const NodeScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    await vm.addChild(title: 'Fix login', priority: Priority.high);
    await logger.idle;
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.history));
    await tester.pumpAndSettle();

    expect(find.text('History'), findsOneWidget);
    expect(find.text('Fix login'), findsOneWidget);
  });

  testWidgets('no history button when the app runs without a log',
      (tester) async {
    final repository = InMemoryPriorityNodeRepository();

    await tester.pumpWidget(MaterialApp(
      home: MultiProvider(
        providers: [
          Provider<PriorityNodeRepository>.value(value: repository),
          ChangeNotifierProvider(create: (_) => NodeTreeViewModel(repository)),
          ChangeNotifierProvider(create: (_) => FilterViewModel()),
        ],
        child: const NodeScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.history), findsNothing);
  });
}

/// Every checkbox on screen, in build order: a day header then its rows.
List<bool?> _checkboxValues(WidgetTester tester) => tester
    .widgetList<Checkbox>(find.byType(Checkbox))
    .map((c) => c.value)
    .toList();

class _BrokenLog implements ActivityLogRepository {
  @override
  Future<void> append(ActivityEvent event) async => throw Exception('no table');

  @override
  Future<List<ActivityEvent>> recent({
    int limit = 500,
    DateTime? since,
    Set<ActivityAction>? actions,
  }) async =>
      throw Exception('no table');
}
