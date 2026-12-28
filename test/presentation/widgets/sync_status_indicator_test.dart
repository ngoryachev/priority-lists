import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/outbox_store.dart';
import 'package:priority_lists/data/services/sync_service.dart';
import 'package:priority_lists/presentation/widgets/sync_status_indicator.dart';
import 'package:provider/provider.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  var dbCount = 0;

  Widget host(SyncService? sync) => MaterialApp(
        home: Provider<SyncService?>.value(
          value: sync,
          child: Scaffold(
            appBar: AppBar(actions: const [SyncStatusIndicator()]),
          ),
        ),
      );

  final stateIcons = [
    Icons.cloud_off,
    Icons.sync,
    Icons.cloud_upload_outlined,
  ];

  void expectOnly(IconData? icon) {
    for (final i in stateIcons) {
      expect(find.byIcon(i), i == icon ? findsOneWidget : findsNothing,
          reason: '$i');
    }
  }

  testWidgets('without a sync service nothing is shown', (tester) async {
    await tester.pumpWidget(host(null));
    expectOnly(null);
  });

  testWidgets('one icon per state, none when everything is sent',
      (tester) async {
    final remote = FakeRemote();
    final scheduler = FakeScheduler();
    late Database db;
    late SyncService sync;
    await tester.runAsync(() async {
      db = await databaseFactoryMemory
          .openDatabase('indicator_${dbCount++}.db');
      sync = fakeSync(db, remote: remote, scheduler: scheduler);
      await sync.start();
      await sync.whenIdle();
    });
    addTearDown(() async {
      sync.dispose();
      await tester.runAsync(db.close);
    });

    await tester.pumpWidget(host(sync));
    expectOnly(null);

    sync.reportRefresh(reachable: false);
    await tester.pump();
    expectOnly(Icons.cloud_off);
    expect(find.byTooltip('Offline — changes saved on this device'),
        findsOneWidget);

    // Back online (a refresh got through): syncing shows while sending.
    await tester.runAsync(() async {
      sync.reportRefresh(reachable: true);
      await sync.whenIdle();
    });
    await tester.pump();
    expectOnly(null);

    final hold = Completer<void>();
    remote.holdWrite = hold;
    await tester.runAsync(() async {
      await sync.enqueue(SaveNodeOp(node('a')));
      await pumpEventQueue();
    });
    await tester.pump();
    expectOnly(Icons.sync);

    // Refused for good: unsent, with the count in the tooltip.
    remote.rejectWrites = true;
    await tester.runAsync(() async {
      hold.complete();
      await sync.whenIdle();
      for (var i = 0; i < 2; i++) {
        scheduler.fireAll();
        await sync.whenIdle();
      }
    });
    await tester.pump();
    expectOnly(Icons.cloud_upload_outlined);
    expect(find.byTooltip('Changes not yet sent (1 refused by the server)'),
        findsOneWidget);
  });
}
