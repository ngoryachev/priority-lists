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
}
