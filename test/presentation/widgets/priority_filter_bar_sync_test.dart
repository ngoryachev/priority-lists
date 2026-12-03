import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/app.dart';
import 'package:priority_lists/data/repositories/in_memory_priority_node_repository.dart';
import 'package:priority_lists/data/services/auth_service.dart';
import 'package:priority_lists/domain/repositories/priority_filter_repository.dart';
import 'package:priority_lists/presentation/screens/login_screen.dart';
import 'package:priority_lists/presentation/view_models/filter_view_model.dart';
import 'package:priority_lists/presentation/widgets/priority_filter_bar.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _Store implements PriorityFilterRepository {
  final Map<String, int> values;
  final List<(String, int)> saves = [];
  Completer<int?>? heldLoad;

  _Store([Map<String, int>? values]) : values = {...?values};

  @override
  Future<int?> load(String userId) async =>
      heldLoad == null ? values[userId] : await heldLoad!.future;

  @override
  Future<void> save(String userId, int level) async {
    saves.add((userId, level));
    values[userId] = level;
  }
}

/// No session, so the gate stays on the login screen and needs no live client;
/// [user] is who the stores are asked about.
class _Auth implements AuthService {
  String? user;

  @override
  User? get currentUser => switch (user) {
    null => null,
    final id => User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2026-01-01T00:00:00Z',
    ),
  };

  @override
  bool get isAuthenticated => false;

  @override
  Stream<AuthState> get authStateChanges => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

void main() {
  testWidgets('tapping the active button during a read is a choice', (
    tester,
  ) async {
    final server = _Store()..heldLoad = Completer<int?>();
    final filter = FilterViewModel(
      remote: server,
      currentUserId: () => 'alice',
    );
    addTearDown(filter.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<FilterViewModel>.value(
        value: filter,
        child: const MaterialApp(home: Scaffold(body: PriorityFilterBar())),
      ),
    );
    unawaited(filter.reload());
    await tester.pump();

    await tester.tap(find.byTooltip('Show All'));
    server.heldLoad!.complete(1);
    await tester.pumpAndSettle();

    expect(filter.level, 4);
    expect(server.saves, [('alice', 4)]);
  });

  testWidgets('the app wires the server, the device copy and the account', (
    tester,
  ) async {
    final auth = _Auth();
    final server = _Store({'alice': 1});
    final local = _Store({'bob': 3});
    await tester.pumpWidget(
      PriorityListsApp(
        localRepository: InMemoryPriorityNodeRepository(),
        authService: auth,
        priorityFilterRepository: server,
        priorityFilterCache: local,
      ),
    );
    final filter = tester
        .element(find.byType(LoginScreen))
        .read<FilterViewModel>();

    // Read from the server, copied to the device and not echoed back.
    auth.user = 'alice';
    await filter.reload();
    await filter.idle;
    expect(filter.level, 1);
    expect(local.saves, [('alice', 1)]);
    expect(server.saves, isEmpty);

    // The same instance serves whoever signs in next.
    auth.user = 'bob';
    expect(filter.level, 4);
    await filter.reload();
    expect(filter.level, 3);

    filter.setLevel(2);
    await filter.idle;
    expect(server.values, {'alice': 1, 'bob': 2});
    expect(local.values, {'alice': 1, 'bob': 2});
  });
}
