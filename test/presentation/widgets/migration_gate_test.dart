import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/services/migration_service.dart';
import 'package:priority_lists/presentation/widgets/auth_gate.dart';

void main() {
  Widget gate(Future<MigrationOutcome> Function() migrate) => MaterialApp(
        home: MigrationGate(
          migrate: migrate,
          builder: (_) => const Text('the app'),
        ),
      );

  testWidgets('a migration skipped offline opens the app, no error screen',
      (tester) async {
    await tester.pumpWidget(
      gate(() async => MigrationOutcome.skippedOffline),
    );
    await tester.pumpAndSettle();

    expect(find.text('the app'), findsOneWidget);
    expect(find.textContaining('Migration error'), findsNothing);
  });

  testWidgets('a finished migration opens the app', (tester) async {
    final done = Completer<MigrationOutcome>();
    await tester.pumpWidget(gate(() => done.future));
    expect(find.text('Syncing data...'), findsOneWidget);

    done.complete(MigrationOutcome.done);
    await tester.pumpAndSettle();
    expect(find.text('the app'), findsOneWidget);
  });

  testWidgets('a migration that failed shows the error screen with Retry',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(gate(() async {
      calls++;
      if (calls == 1) throw StateError('permission denied');
      return MigrationOutcome.done;
    }));
    await tester.pumpAndSettle();

    expect(find.textContaining('Migration error'), findsOneWidget);
    expect(find.text('the app'), findsNothing);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('the app'), findsOneWidget);
    expect(calls, 2);
  });
}
