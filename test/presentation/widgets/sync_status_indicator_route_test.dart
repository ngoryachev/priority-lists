import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/domain/repositories/activity_log_repository.dart';
import 'package:priority_lists/presentation/screens/activity_log_screen.dart';
import 'package:provider/provider.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

/// The indicator must survive a Navigator push: the pushed route sits above
/// the signed-in subtree's providers, so it has to carry the sync service.
void main() {
  testWidgets('the History route carries the sync service to its indicator',
      (tester) async {
    late Database db;
    late SyncService sync;
    await tester.runAsync(() async {
      db = await databaseFactoryMemory.openDatabase('indicator_route.db');
      sync = fakeSync(db, remote: FakeRemote());
    });
    addTearDown(() async {
      sync.dispose();
      await tester.runAsync(db.close);
    });

    await tester.pumpWidget(MaterialApp(
      home: MultiProvider(
        providers: [
          Provider<ActivityLogRepository>.value(value: FakeLogRemote()),
          Provider<SyncService?>.value(value: sync),
        ],
        child: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  Navigator.of(context).push(ActivityLogScreen.route(context)),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));

    sync.reportRefresh(reachable: false);
    await tester.tap(find.text('open'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.text('History'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_off), findsOneWidget);
  });
}
