import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:priority_lists/data/services/network_errors.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('isNetworkError', () {
    test('transport failures count as network errors', () {
      expect(isNetworkError(ClientException('Failed host lookup')), isTrue);
      expect(isNetworkError(AuthRetryableFetchException()), isTrue);
      expect(isNetworkError(TimeoutException('slow')), isTrue);
    });

    test('answers from the server and bugs do not', () {
      expect(
        isNetworkError(const PostgrestException(message: 'denied', code: '42501')),
        isFalse,
      );
      expect(
        isNetworkError(AuthApiException('invalid_grant', statusCode: '400')),
        isFalse,
      );
      expect(isNetworkError(const AuthException('nope')), isFalse);
      expect(isNetworkError(StateError('bug')), isFalse);
      expect(isNetworkError(const FormatException('bad json')), isFalse);
    });
  });

  group('isMissingTableError', () {
    test('only "no such table" from PostgREST or Postgres counts', () {
      expect(
        isMissingTableError(
            const PostgrestException(message: 'not in cache', code: 'PGRST205')),
        isTrue,
      );
      expect(
        isMissingTableError(
            const PostgrestException(message: 'undefined table', code: '42P01')),
        isTrue,
      );
    });

    test('a network error, a refusal or anything else does not', () {
      expect(isMissingTableError(ClientException('Failed host lookup')), isFalse);
      expect(isMissingTableError(TimeoutException('slow')), isFalse);
      expect(
        isMissingTableError(const PostgrestException(message: 'denied', code: '42501')),
        isFalse,
      );
      expect(
        isMissingTableError(const PostgrestException(message: 'gateway')),
        isFalse,
      );
      expect(
        isMissingTableError(const PostgrestException(message: 'down', code: '503')),
        isFalse,
      );
      expect(isMissingTableError(StateError('bug')), isFalse);
    });
  });
}
