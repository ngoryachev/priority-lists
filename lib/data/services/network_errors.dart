import 'dart:async';

import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthRetryableFetchException, PostgrestException;

/// Whether [error] means "the server could not be reached" rather than "the
/// server said no".
///
/// - [ClientException]: the transport failed (no network, DNS, connection
///   refused or reset). PostgREST and the http client raise it as is; on
///   native `SocketException` reaches callers wrapped in it.
/// - [AuthRetryableFetchException]: gotrue's wrapper for the same failure,
///   raised when an expired access token cannot be refreshed before a request.
/// - [TimeoutException]: a request this app gave up on.
///
/// Everything else (a 4xx/5xx answer, a parse error, a bug) is not a network
/// error and keeps its usual handling.
bool isNetworkError(Object error) =>
    error is ClientException ||
    error is AuthRetryableFetchException ||
    error is TimeoutException;

/// Whether [error] is PostgREST's or Postgres' "this table does not exist":
/// `PGRST205` (not in PostgREST's schema cache) or `42P01` (undefined
/// table). A server without a newer migration answers a read of its table
/// this way; nothing else means that.
bool isMissingTableError(Object error) =>
    error is PostgrestException &&
    (error.code == 'PGRST205' || error.code == '42P01');
