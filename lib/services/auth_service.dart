import 'dart:async';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:jwt_decoder/jwt_decoder.dart';
import '../config/app_config.dart';
import 'api_client.dart';
import 'mediapipe_service.dart';

class AuthService extends ChangeNotifier {
  /// The single AuthService created by Provider. ApiClient uses this to
  /// ask for a fresh token when a request comes back 401 (expired).
  static AuthService? instance;

  // Plain Dio (no auto-retry) for login/register/logout/renew/password.
  // The connect timeout stops a call from hanging when there is no network.
  final Dio _plainDio =
      Dio(BaseOptions(connectTimeout: const Duration(seconds: 8)));
  // Dio with automatic "renew token and retry once" for logged-in calls.
  late final Dio _authedDio = ApiClient.create();

  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  // Change AppConfig.apiHost in lib/config/app_config.dart to switch
  // between web (127.0.0.1) and phone (LAN IP) testing.
  static String get baseUrl => '${AppConfig.apiHost}/api/auth';

  static const _accessKey = 'access_token';
  static const _refreshKey = 'refresh_token';

  String? _accessToken;
  // Lives 30 days on the server and is renewed with every refresh, so the
  // user stays logged in until they press Logout.
  String? _refreshToken;
  String? _userRole;
  String? _userName;
  String? _userEmail;
  bool _isLoading = false;

  Timer? _renewTimer;
  Future<bool>? _renewInFlight;

  String? get accessToken => _accessToken;
  String? get userRole => _userRole;
  String? get userName => _userName;
  String? get userEmail => _userEmail;
  bool get isLoading => _isLoading;
  bool get isLoggedIn => _accessToken != null;
  bool get isAdmin => _userRole == 'Admin';

  /// Completes when the saved login has been read (and refreshed if needed).
  /// The splash screen waits for this before choosing Home or Login.
  late final Future<void> ready;

  AuthService() {
    instance = this;
    ready = _loadToken();
  }

  @override
  void dispose() {
    _renewTimer?.cancel();
    if (identical(instance, this)) instance = null;
    super.dispose();
  }

  Future<void> _loadToken() async {
    try {
      final stored = await _storage.read(key: _accessKey);
      final refresh = await _storage.read(key: _refreshKey);
      final refreshOk = refresh != null && !JwtDecoder.isExpired(refresh);
      _refreshToken = refreshOk ? refresh : null;

      if (stored != null && !JwtDecoder.isExpired(stored)) {
        _useToken(stored);
      } else if (refreshOk) {
        // The 8-hour access token ran out while the app was closed:
        // get a new one with the refresh token.
        _accessToken = stored;
        final result = await _refresh();
        if (result == _RefreshResult.rejected) {
          await _clearSession();
        } else if (stored != null) {
          // ok, or no network: stay logged in. With no network the old
          // token is kept and ApiClient refreshes it on the next request.
          _useToken(_accessToken!);
        } else if (result == _RefreshResult.ok) {
          _useToken(_accessToken!);
        } else {
          _accessToken = null;
        }
      } else {
        // Nothing usable is left: go to Login.
        await _clearSession();
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[auth] could not load the saved login: $e');
      _accessToken = null;
    }
  }

  void _useToken(String token) {
    _accessToken = token;
    _extractUserInfo(token);
    _startRenewTimer();
    notifyListeners();
  }

  /// Forgets the login on this phone (memory and secure storage).
  Future<void> _clearSession() async {
    _renewTimer?.cancel();
    _accessToken = null;
    _refreshToken = null;
    _userRole = null;
    _userName = null;
    _userEmail = null;
    await _storage.delete(key: _accessKey);
    await _storage.delete(key: _refreshKey);
  }

  void _extractUserInfo(String token) {
    try {
      Map<String, dynamic> decoded = JwtDecoder.decode(token);
      _userRole = decoded['role'] ?? 'User';
      _userName = decoded['name'] ?? 'User';
      _userEmail = decoded['email'] ?? '';
    } catch (e) {
      _userRole = 'User';
    }
  }

  // ───────────────────────── token renewal ─────────────────────────

  /// Checks once a minute; when the token has under 10 minutes left,
  /// quietly swaps it for a fresh one. Keeps the session alive for as
  /// long as the app is open.
  void _startRenewTimer() {
    _renewTimer?.cancel();
    _renewTimer = Timer.periodic(const Duration(minutes: 1), (_) async {
      final token = _accessToken;
      if (token == null) return;
      try {
        if (JwtDecoder.getRemainingTime(token) < const Duration(minutes: 10)) {
          await renewToken();
        }
      } catch (_) {}
    });
  }

  /// Gets a fresh access token: with the refresh token if there is one
  /// (works even after the access token has expired), otherwise with the
  /// old /renew call (logins saved before refresh tokens were stored).
  /// Safe to call from several places at once — they share one request.
  /// ApiClient calls this when a request comes back 401.
  Future<bool> renewToken() {
    if (_accessToken == null && _refreshToken == null) return Future.value(false);
    return _renewInFlight ??= _doRenew().whenComplete(() => _renewInFlight = null);
  }

  Future<bool> _doRenew() async {
    if (_refreshToken != null) {
      final result = await _refresh();
      if (result == _RefreshResult.ok) {
        _extractUserInfo(_accessToken!);
        notifyListeners();
        return true;
      }
      if (result == _RefreshResult.rejected) {
        // Logged out elsewhere, password reset, or account turned off:
        // stop trying, and the next app start goes to Login.
        _renewTimer?.cancel();
        _refreshToken = null;
        await _storage.delete(key: _accessKey);
        await _storage.delete(key: _refreshKey);
      }
      return false;
    }
    try {
      final response = await _plainDio.post(
        '$baseUrl/renew',
        options: Options(headers: {'Authorization': 'Bearer $_accessToken'}),
      );
      final newToken = response.data['access_token'] as String?;
      if (response.statusCode == 200 && newToken != null) {
        _accessToken = newToken;
        await _storage.write(key: _accessKey, value: newToken);
        _extractUserInfo(newToken);
        notifyListeners();
        return true;
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 401 || e.response?.statusCode == 403) {
        // Token is really dead (expired / account disabled) — stop trying.
        _renewTimer?.cancel();
      }
    } catch (_) {}
    return false;
  }

  /// POST /api/auth/refresh with the refresh token. On success both tokens
  /// are replaced (the server slides the 30 days forward) and saved.
  Future<_RefreshResult> _refresh() async {
    final refresh = _refreshToken;
    if (refresh == null) return _RefreshResult.rejected;
    try {
      final response = await _plainDio.post(
        '$baseUrl/refresh',
        options: Options(headers: {'Authorization': 'Bearer $refresh'}),
      );
      final data = response.data;
      final newAccess = data is Map ? data['access_token'] as String? : null;
      final newRefresh = data is Map ? data['refresh_token'] as String? : null;
      if (response.statusCode == 200 && newAccess != null) {
        _accessToken = newAccess;
        await _storage.write(key: _accessKey, value: newAccess);
        if (newRefresh != null) {
          _refreshToken = newRefresh;
          await _storage.write(key: _refreshKey, value: newRefresh);
        }
        return _RefreshResult.ok;
      }
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403 || code == 422) return _RefreshResult.rejected;
      return _RefreshResult.noNetwork; // no answer, or a server error
    } catch (_) {}
    return _RefreshResult.noNetwork;
  }

  // ───────────────────────── login / register ─────────────────────────

  Future<Map<String, dynamic>> login(String email, String password) async {
    _isLoading = true;
    notifyListeners();

    try {
      final response = await _plainDio.post(
        '$baseUrl/login',
        data: {'email': email, 'password': password},
      );

      if (response.statusCode == 200) {
        _accessToken = response.data['access_token'];
        await _storage.write(key: _accessKey, value: _accessToken);
        _refreshToken = response.data['refresh_token'] as String?;
        if (_refreshToken != null) {
          await _storage.write(key: _refreshKey, value: _refreshToken);
        }
        _extractUserInfo(_accessToken!);
        _startRenewTimer();
        _isLoading = false;
        notifyListeners();
        return {'success': true, 'role': _userRole};
      }
    } on DioException catch (e) {
      _isLoading = false;
      notifyListeners();
      if (e.response?.statusCode == 401) {
        return {'success': false, 'message': 'Invalid email or password'};
      } else if (e.response?.statusCode == 403) {
        final data = e.response?.data;
        if (data is Map && data['verification_required'] == true) {
          return {
            'success': false,
            'message': 'Please verify your email first',
            'verification_required': true,
            if (data['email'] != null) 'email': data['email'].toString(),
          };
        }
        // e.g. a deactivated account: show the server's own words
        return {
          'success': false,
          'message': (data is Map && data['message'] != null)
              ? data['message'].toString()
              : 'Please verify your email first',
        };
      } else if (e.response?.statusCode == 429) {
        // too many tries: the server says how long to wait
        final data = e.response?.data;
        return {
          'success': false,
          'message': (data is Map && data['message'] != null)
              ? data['message'].toString()
              : 'Too many tries. Please wait and try again.',
        };
      }
      return {'success': false, 'message': 'Cannot connect to server'};
    }

    _isLoading = false;
    notifyListeners();
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// [adminCode] is only sent when [role] is 'Admin'. The server checks it;
  /// the app never knows the real code.
  Future<Map<String, dynamic>> register(
      String name, String email, String password, String role,
      {String? adminCode}) async {
    _isLoading = true;
    notifyListeners();

    try {
      final response = await _plainDio.post(
        '$baseUrl/register',
        data: {
          'name': name,
          'email': email,
          'password': password,
          'role': role,
          if (role == 'Admin') 'admin_code': adminCode ?? '',
        },
      );

      _isLoading = false;
      notifyListeners();

      if (response.statusCode == 201) {
        final data = response.data;
        return {
          'success': true,
          'verification_required':
              data is Map && data['verification_required'] == true,
          'email': data is Map ? data['email']?.toString() : null,
        };
      }
    } on DioException catch (e) {
      _isLoading = false;
      notifyListeners();
      final code = e.response?.statusCode;
      if (code == 400 || code == 403 || code == 429) {
        final body = e.response?.data;
        return {
          'success': false,
          'message': (body is Map ? body['message'] : null) ?? 'Registration failed'
        };
      }
      return {'success': false, 'message': 'Cannot connect to server'};
    }

    _isLoading = false;
    notifyListeners();
    return {'success': false, 'message': 'Something went wrong'};
  }

  Future<void> logout() async {
    _renewTimer?.cancel();
    // Cancel both tokens on the server (each goes on the blocklist).
    for (final token in [_accessToken, _refreshToken]) {
      if (token == null) continue;
      try {
        await _plainDio.post(
          '$baseUrl/logout',
          options: Options(headers: {'Authorization': 'Bearer $token'}),
        );
      } catch (e) {
        // Even if logout API fails, clear local tokens
      }
    }

    await _clearSession();
    MediaPipeService.resetShared(); // camera off, kept detector thrown away
    notifyListeners();
  }

  // ───────────────────────── password reset ─────────────────────────

  /// Step 1: asks the server to e-mail a 6-digit code.
  Future<Map<String, dynamic>> forgotPassword(String email) async {
    try {
      final response = await _plainDio.post(
        '$baseUrl/password/forgot',
        data: {'email': email},
      );
      if (response.statusCode == 200) {
        return {'success': true};
      }
    } on DioException catch (e) {
      final data = e.response?.data;
      if (data is Map && data['error'] != null) {
        return {'success': false, 'message': data['error'].toString()};
      }
      return {'success': false, 'message': 'Cannot connect to server'};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  /// Step 2: checks the code and sets the new password.
  Future<Map<String, dynamic>> resetPassword({
    required String email,
    required String code,
    required String newPassword,
  }) async {
    try {
      final response = await _plainDio.post(
        '$baseUrl/password/reset',
        data: {'email': email, 'code': code, 'new_password': newPassword},
      );
      if (response.statusCode == 200) {
        return {'success': true};
      }
    } on DioException catch (e) {
      final data = e.response?.data;
      if (data is Map && data['details'] is Map) {
        // Validation problem (e.g. password too short) — show the first reason.
        final details = data['details'] as Map;
        final first = details.values.first;
        final text = first is List && first.isNotEmpty ? first.first : first;
        return {'success': false, 'message': text.toString()};
      }
      if (data is Map && data['error'] != null) {
        return {'success': false, 'message': data['error'].toString()};
      }
      return {'success': false, 'message': 'Cannot connect to server'};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }

  // ───────────────────────── profile ─────────────────────────

  Future<Map<String, dynamic>> updateProfile(String name) async {
    try {
      final response = await _authedDio.put(
        '$baseUrl/profile',
        data: {'name': name},
        options: Options(
          headers: {'Authorization': 'Bearer $_accessToken'},
        ),
      );
      if (response.statusCode == 200) {
        _userName = name;
        notifyListeners();
        return {'success': true};
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        return {
          'success': false,
          'message': 'Session expired, please log in again'
        };
      }
      return {'success': false, 'message': 'Cannot connect to server'};
    }
    return {'success': false, 'message': 'Something went wrong'};
  }
}

/// Outcome of one refresh call.
///   ok        - new tokens saved
///   rejected  - the server refused the refresh token (log in again)
///   noNetwork - no answer from the server; keep the login and retry later
enum _RefreshResult { ok, rejected, noNetwork }
