import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException, Response;
import 'package:http/testing.dart';
import 'package:priority_lists/data/services/auth_service.dart';
import 'package:priority_lists/presentation/view_models/auth_view_model.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// An auth service whose session and events the test drives by hand.
class _FakeAuthService implements AuthService {
  final StreamController<AuthState> events =
      StreamController<AuthState>.broadcast();
  User? user;

  _FakeAuthService(this.user);

  @override
  User? get currentUser => user;

  @override
  bool get isAuthenticated => user != null;

  @override
  Stream<AuthState> get authStateChanges => events.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _user = User(
  id: 'user-1',
  appMetadata: {},
  userMetadata: {},
  aud: 'authenticated',
  createdAt: '2026-01-01T00:00:00Z',
);

/// A stored session whose access token expired an hour ago, as found on disk
/// when the app is opened after a while.
String _expiredSessionJson() {
  String part(Map<String, Object?> json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  final exp = DateTime.now()
          .subtract(const Duration(hours: 1))
          .millisecondsSinceEpoch ~/
      1000;
  final accessToken = [
    part({'alg': 'HS256', 'typ': 'JWT'}),
    part({'sub': _user.id, 'exp': exp, 'role': 'authenticated'}),
    'signature',
  ].join('.');
  return jsonEncode({
    'access_token': accessToken,
    'expires_in': 3600,
    'refresh_token': 'refresh-token',
    'token_type': 'bearer',
    'user': _user.toJson(),
  });
}

void main() {
  group('with a scripted auth stream', () {
    test('an error event keeps the user signed in', () async {
      final auth = _FakeAuthService(_user);
      final vm = AuthViewModel(auth);
      addTearDown(vm.dispose);

      auth.events.addError(AuthRetryableFetchException(message: 'offline'));
      await Future<void>.delayed(Duration.zero);

      expect(vm.isAuthenticated, isTrue);
    });

    test('signedOut, with the session gone, signs the user out', () async {
      final auth = _FakeAuthService(_user);
      final vm = AuthViewModel(auth);
      addTearDown(vm.dispose);

      auth.user = null;
      auth.events.add(const AuthState(AuthChangeEvent.signedOut, null));
      await Future<void>.delayed(Duration.zero);

      expect(vm.isAuthenticated, isFalse);
    });
  });

  /// The real gotrue client, as supabase_flutter drives it at startup:
  /// `setInitialSession` with the stored session, then `recoverSession`,
  /// which tries to refresh the expired token.
  group('a real Supabase client starting with an expired stored session', () {
    Future<
        ({
          SupabaseClient client,
          AuthViewModel vm,
          List<AuthChangeEvent> events,
        })> start(MockClient http) async {
      final client = SupabaseClient(
        'https://project.supabase.test',
        'anon-key',
        httpClient: http,
        authOptions: const AuthClientOptions(
          authFlowType: AuthFlowType.implicit,
        ),
      );
      final events = <AuthChangeEvent>[];
      client.auth.onAuthStateChange
          .listen((state) => events.add(state.event), onError: (_) {});
      await client.auth.setInitialSession(_expiredSessionJson());
      final vm = AuthViewModel(AuthService(client));
      return (client: client, vm: vm, events: events);
    }

    Future<Object?> recover(WidgetTester tester, SupabaseClient client) async {
      Object? error;
      var done = false;
      unawaited(client.auth
          .recoverSession(_expiredSessionJson())
          .then<void>((_) {}, onError: (Object e) => error = e)
          .whenComplete(() => done = true));
      // gotrue retries the refresh with backoff for up to ~10 s.
      for (var i = 0; i < 30 && !done; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(done, isTrue, reason: 'the refresh gives up eventually');
      return error;
    }

    Future<void> stop(SupabaseClient client, AuthViewModel vm) async {
      client.auth.stopAutoRefresh();
      vm.dispose();
    }

    testWidgets('no network: the session is kept and the user stays signed in',
        (tester) async {
      var requests = 0;
      final (:client, :vm, :events) = await start(MockClient((request) async {
        requests++;
        throw ClientException('Failed host lookup', request.url);
      }));
      expect(vm.isAuthenticated, isTrue,
          reason: 'the stored session counts before any refresh');

      final error = await recover(tester, client);

      expect(error, isA<AuthRetryableFetchException>());
      expect(requests, greaterThan(1), reason: 'the refresh was retried');
      expect(events, isNot(contains(AuthChangeEvent.signedOut)));
      expect(client.auth.currentUser?.id, _user.id);
      expect(vm.isAuthenticated, isTrue);
      await stop(client, vm);
    });

    testWidgets('a refresh token the server rejects signs the user out',
        (tester) async {
      final (:client, :vm, :events) = await start(MockClient((request) async {
        return Response(
          jsonEncode({
            'error': 'invalid_grant',
            'error_description': 'Invalid Refresh Token: Refresh Token Not Found',
          }),
          400,
          headers: {'content-type': 'application/json'},
        );
      }));
      expect(vm.isAuthenticated, isTrue);

      final error = await recover(tester, client);

      expect(error, isA<AuthException>());
      expect(error, isNot(isA<AuthRetryableFetchException>()));
      expect(events, contains(AuthChangeEvent.signedOut));
      expect(client.auth.currentUser, isNull);
      expect(vm.isAuthenticated, isFalse);
      await stop(client, vm);
    });
  });
}
