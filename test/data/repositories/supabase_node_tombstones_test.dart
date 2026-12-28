import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/repositories/supabase_priority_node_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const userId = '11111111-1111-1111-1111-111111111111';

/// How the repository reads `node_tombstones`: a real client with a made-up
/// session, talking to a stub on the loopback interface.
void main() {
  late HttpServer server;
  late SupabaseClient client;
  late SupabasePriorityNodeRepository repository;
  late List<Uri> requests;

  /// What the stub answers: a status and a JSON body.
  late int status;
  late Object body;

  setUp(() async {
    requests = [];
    status = 200;
    body = <Object?>[];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri);
      await utf8.decodeStream(request);
      request.response
        ..headers.contentType = ContentType.json
        ..statusCode = status
        ..write(jsonEncode(body));
      await request.response.close();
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
          part({'sub': userId, 'exp': expiry.millisecondsSinceEpoch ~/ 1000}),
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
    repository = SupabasePriorityNodeRepository(client);
  });

  tearDown(() async {
    await client.dispose();
    await server.close(force: true);
  });

  test('reads the id and parent of the signed-in user\'s tombstones', () async {
    body = [
      {'node_id': 'gone', 'parent_id': 'root'},
      {'node_id': 'top', 'parent_id': null},
    ];
    expect(await repository.getTombstones(), {'gone': 'root', 'top': null});

    final request = requests.single;
    expect(request.path, '/rest/v1/node_tombstones');
    expect(request.queryParameters['select'], 'node_id,parent_id');
    expect(request.queryParameters['user_id'], 'eq.$userId');
  });

  test('a server without the table (PGRST205 or 42P01) has none', () async {
    status = 404;
    body = {'code': 'PGRST205', 'message': 'Could not find the table'};
    expect(await repository.getTombstones(), isEmpty);

    status = 404;
    body = {'code': '42P01', 'message': 'relation does not exist'};
    expect(await repository.getTombstones(), isEmpty);
  });

  test('any other refusal is thrown, not read as "none"', () async {
    status = 401;
    body = {'code': '42501', 'message': 'permission denied'};
    await expectLater(
      repository.getTombstones(),
      throwsA(isA<PostgrestException>()
          .having((e) => e.code, 'code', '42501')),
    );

    status = 503;
    body = {'message': 'unavailable'};
    await expectLater(
      repository.getTombstones(),
      throwsA(isA<PostgrestException>()),
    );
  });

  test('a network failure is thrown as such', () async {
    await server.close(force: true);
    await expectLater(
      repository.getTombstones(),
      throwsA(isA<ClientException>()),
    );
  });

  test('the row mapping', () {
    expect(
      SupabasePriorityNodeRepository.tombstonesFromRows([
        {'node_id': 'a', 'parent_id': 'b', 'user_id': userId},
        {'node_id': 'b', 'parent_id': null},
      ]),
      {'a': 'b', 'b': null},
    );
    expect(SupabasePriorityNodeRepository.tombstonesFromRows([]), isEmpty);
  });
}
