import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../data/services/auth_service.dart';

class AuthViewModel extends ChangeNotifier {
  final AuthService _authService;
  StreamSubscription<AuthState>? _authSubscription;

  bool _isAuthenticated;
  bool _isLoading = false;
  String? _error;

  /// Who is signed in follows the client's session, not the events about it.
  ///
  /// Offline with an expired access token, gotrue keeps the stored session
  /// and reports the failed refresh as an error on [AuthService.authStateChanges]
  /// (`AuthRetryableFetchException`); only an explicit sign-out or a refresh
  /// the server definitively rejected removes the session and emits
  /// `signedOut`. So errors are ignored here — a network failure must never
  /// send the user to the login screen — and the state is re-read from the
  /// client on every event.
  AuthViewModel(this._authService)
      : _isAuthenticated = _authService.isAuthenticated {
    _authSubscription = _authService.authStateChanges.listen(
      (_) {
        _isAuthenticated = _authService.isAuthenticated;
        notifyListeners();
      },
      onError: (Object _) {},
    );
  }

  bool get isAuthenticated => _isAuthenticated;
  bool get isLoading => _isLoading;
  String? get error => _error;

  Future<bool> signIn(String email, String password) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      await _authService.signIn(email: email, password: password);
      _isLoading = false;
      notifyListeners();
      return true;
    } on AuthException catch (e) {
      _error = e.message;
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<bool> signUp(String email, String password) async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      await _authService.signUp(email: email, password: password);
      _isLoading = false;
      notifyListeners();
      return true;
    } on AuthException catch (e) {
      _error = e.message;
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<void> signOut() async {
    await _authService.signOut();
  }

  void clearError() {
    _error = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}
