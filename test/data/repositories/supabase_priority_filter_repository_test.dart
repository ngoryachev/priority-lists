import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/supabase_view_state_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const userId = '11111111-1111-1111-1111-111111111111';
const otherId = '22222222-2222-2222-2222-222222222222';

/// What the repository puts on the wire: a real client with a made-up session,
/// talking to a stub on the loopback interface.
void main() {
  late HttpServer server;
  late SupabaseClient client;
  late SupabasePriorityFilterRepository repository;
  late List<({String method, Uri uri, String body, String? prefer})> requests;

  /// The rows a read answers with, or null for PostgREST's answer to a column
  /// it does not know.
  List<Map<String, Object?>>? rows;

  setUp(() async {
    requests = [];
    rows = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add((
        method: request.method,
        uri: request.uri,
        body: await utf8.decodeStream(request),
        prefer: request.headers.value('prefer'),
      ));
      final response = request.response;
      final answer = rows;
      response.headers.contentType = ContentType.json;
      if (answer == null) {
        response
          ..statusCode = 400
          ..write(jsonEncode({
            'code': '42703',
            'message': 'column priority_filter does not exist',
          }));
      } else if (request.method == 'GET') {
        response.write(jsonEncode(answer));
      } else {
        response.statusCode = 201;
      }
      await response.close();
    });
    client = SupabaseClient(
      'http://127.0.0.1:${server.port}',
      'anon-key',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
    );
    String part(Object value) =>
        base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
    final expiry = DateTime.now().add(const Duration(hours: 1));
    await client.auth.recoverSession(
      jsonEncode({
        'access_token': [
          part({'alg': 'HS256', 'typ': 'JWT'}),
          part({
            'sub': userId,
            'exp': expiry.millisecondsSinceEpoch ~/ 1000,
          }),
          part('signature'),
        ].join('.'),
        'expires_in': 3600,
        'refresh_token': 'refresh',
        'token_type': 'bearer',
        'user': {
          'id': userId,
          'app_metadata': <String, Object?>{},
          'user_metadata': <String, Object?>{},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      }),
    );
    repository = SupabasePriorityFilterRepository(client);
  });

  tearDown(() async {
    await client.dispose();
    await server.close(force: true);
  });

  test('a read asks for its own column of its own row only', () async {
    rows = [
      {'priority_filter': 2},
    ];
    expect(await repository.load(userId), 2);

    final request = requests.single;
    expect(request.method, 'GET');
    expect(request.uri.path, '/rest/v1/user_view_state');
    expect(request.uri.queryParameters['select'], 'priority_filter');
    expect(request.uri.queryParameters['user_id'], 'eq.$userId');
  });

  test('a write carries its own column only', () async {
    await repository.save(userId, 3);

    final request = requests.single;
    expect(request.method, 'POST');
    expect(request.uri.path, '/rest/v1/user_view_state');
    expect(request.prefer, contains('resolution=merge-duplicates'));
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    expect(body.keys, unorderedEquals([
      'user_id',
      'priority_filter',
      'updated_at',
    ]));
    expect(body['user_id'], userId);
    expect(body['priority_filter'], 3);
  });

  test('another account is neither read nor written', () async {
    rows = [
      {'priority_filter': 1},
    ];
    expect(await repository.load(otherId), isNull);
    await repository.save(otherId, 1);
    expect(requests, isEmpty);
  });

  test('a missing row and a value that is no level read as null', () async {
    expect(await repository.load(userId), isNull);
    for (final bad in <Object?>[null, 0, 5, -1, 2.5, '2', true]) {
      rows = [
        {'priority_filter': bad},
      ];
      expect(await repository.load(userId), isNull, reason: '$bad');
    }
  });

  test('a column that does not exist yet fails only these requests', () async {
    rows = null;
    await expectLater(
      repository.load(userId),
      throwsA(isA<PostgrestException>()),
    );
    await expectLater(
      repository.save(userId, 1),
      throwsA(isA<PostgrestException>()),
    );

    // The position does not ask for it.
    rows = [
      {'last_node_id': 'node'},
    ];
    requests.clear();
    final pointer = await SupabaseLastNodeRepository(client).load();
    expect(pointer?.nodeId, 'node');
    expect(requests.single.uri.queryParameters['select'], 'last_node_id');
  });
}
