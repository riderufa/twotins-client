import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../config.dart';

/// Error returned by the API: `{"error": {"code", "message", "details"}}`.
/// Clients branch on [code] only (the server's stable error codes).
class ApiException implements Exception {
  ApiException(
    this.status,
    this.code, {
    this.message = '',
    this.details = const {},
    this.retryAfter,
    this.fromServer = true,
  });

  final int status;
  final String code;
  final String message;
  final Map<String, dynamic> details;
  final Duration? retryAfter;

  /// `true` when this error was returned by the HTTP server; `false` when
  /// synthesized locally by [ApiClient] (e.g. missing session or session
  /// replaced while a refresh was in flight).
  final bool fromServer;

  /// This app version is no longer supported by the server: the user has to
  /// update the app.
  bool get isUpdateRequired => code == 'client_update_required';

  /// The session cannot be continued: sign in with a passkey again.
  bool get isSessionTerminal => const {
        'unauthorized',
        'refresh_invalid',
        'refresh_reused',
        'session_revoked',
      }.contains(code);

  @override
  String toString() => 'ApiException($status, $code: $message)';
}

/// The request did not reach the server or no response came back.
class NetworkException implements Exception {
  NetworkException(this.cause);
  final Object cause;
  @override
  String toString() => 'NetworkException($cause)';
}

/// Thrown when an in-flight authenticated request or token refresh belonged to
/// a session that was closed or replaced (`setSession` / `restore`).
///
/// Extends [NetworkException] so transport, outbox, message, group, and
/// attachment layers treat it as retryable rather than permanently failing
/// pending work, while never matching `ApiException.isSessionTerminal` on the
/// new session. [hasSession] is `true` when another session is now installed
/// (callers may schedule a retry) and `false` when signed out (callers must
/// not spin retry timers).
class SessionReplacedException extends NetworkException {
  SessionReplacedException({required this.hasSession})
      : super('session_replaced');

  final bool hasSession;

  @override
  String toString() => 'SessionReplacedException(hasSession: $hasSession)';
}

/// Whether [error] is a transient network or server error after which a later
/// key-claim or message-send attempt may succeed (offline, 408/429/5xx,
/// `rate_limited`, `internal`, `recipient_queue_full`).
bool isTransientApiError(Object error) =>
    error is NetworkException ||
    (error is ApiException &&
        (error.status == 408 ||
            error.status == 429 ||
            error.status == 500 ||
            error.status == 502 ||
            error.status == 503 ||
            error.status == 504 ||
            const {
              'rate_limited',
              'internal',
              'recipient_queue_full',
            }.contains(error.code)));

class SessionTokens {
  const SessionTokens({
    required this.accessToken,
    required this.accessExpiresAt,
    required this.refreshToken,
    required this.refreshExpiresAt,
    required this.userId,
    required this.deviceId,
    this.sessionId = '',
  });

  static const _uuid = Uuid();

  /// Parses tokens from an API response or persisted JSON.
  ///
  /// Pass [sessionId] when rotating tokens of an existing session so the
  /// client can distinguish same-session rotation from a brand-new session.
  /// When omitted and absent from [j], a fresh local session id is assigned.
  factory SessionTokens.fromJson(
    Map<String, dynamic> j, {
    String? sessionId,
  }) =>
      SessionTokens(
        accessToken: j['access_token'] as String,
        accessExpiresAt: DateTime.parse(j['access_expires_at'] as String),
        refreshToken: j['refresh_token'] as String,
        refreshExpiresAt: DateTime.parse(j['refresh_expires_at'] as String),
        userId: j['user_id'] as String,
        deviceId: j['device_id'] as String?,
        sessionId: sessionId ??
            (j['session_id'] as String?) ??
            _uuid.v4(),
      );

  final String accessToken;
  final DateTime accessExpiresAt;
  final String refreshToken;
  final DateTime refreshExpiresAt;
  final String userId;

  /// `null` until the session is bound to a device (POST /v1/devices or /replace).
  final String? deviceId;

  /// Local identifier shared across token rotations of the same login session
  /// and changed whenever a new session is established.
  final String sessionId;

  SessionTokens withDevice(String id) => SessionTokens(
        accessToken: accessToken,
        accessExpiresAt: accessExpiresAt,
        refreshToken: refreshToken,
        refreshExpiresAt: refreshExpiresAt,
        userId: userId,
        deviceId: id,
        sessionId: sessionId,
      );

  Map<String, dynamic> toJson() => {
        'access_token': accessToken,
        'access_expires_at': accessExpiresAt.toUtc().toIso8601String(),
        'refresh_token': refreshToken,
        'refresh_expires_at': refreshExpiresAt.toUtc().toIso8601String(),
        'user_id': userId,
        'device_id': deviceId,
        if (sessionId.isNotEmpty) 'session_id': sessionId,
      };
}

/// Persists rotated tokens. Must complete before the new access token is used:
/// a refresh token is single-use and presenting an old one revokes the session.
typedef TokenSink = Future<void> Function(SessionTokens? tokens);

/// The header that carries the app version on every request (WebSocket too).
const clientVersionHeader = 'X-Client-Version';

/// Thin JSON client for the Messenger API v1.
///
/// Authenticated calls refresh the access token proactively (shortly before expiry)
/// and once more on `session_expired`. Concurrent refreshes are coalesced into one.
/// Every request carries [clientVersion]; when the server answers
/// `client_update_required`, [onUpdateRequired] is called (and the error thrown).
class ApiClient {
  ApiClient({
    required this.baseUrl,
    required this._onTokens,
    http.Client? httpClient,
    DateTime Function()? clock,
    this.timeout = const Duration(seconds: 20),
    this.clientVersion = appVersion,
    this.onUpdateRequired,
  })  : _http = httpClient ?? http.Client(),
        _now = clock ?? DateTime.now;

  final String baseUrl;
  final Duration timeout;
  final String clientVersion;
  final void Function()? onUpdateRequired;
  final TokenSink _onTokens;
  final http.Client _http;
  final DateTime Function() _now;

  SessionTokens? _tokens;
  Future<SessionTokens>? _refreshing;
  SessionTokens? _refreshingFor;
  int _sessionEpoch = 0;

  /// When true, a 401 response during [refresh] does not clear [_tokens] or
  /// persist `null` to storage. Used while account deletion is in progress or
  /// awaiting outcome verification after a lost response.
  bool preserveSessionOn401 = false;

  SessionTokens? get tokens => _tokens;

  /// Underlying HTTP client (shared with presigned blob upload/download so
  /// tests can mock storage alongside the API).
  http.Client get httpClient => _http;

  /// Installs tokens loaded from storage (no persistence callback).
  void restore(SessionTokens? tokens) {
    if (!identical(_tokens, tokens)) {
      _sessionEpoch++;
      _refreshing = null;
      _refreshingFor = null;
    }
    _tokens = tokens;
  }

  /// Installs tokens for a new session (or clears the session when `null`) and
  /// persists them. Unlike token rotation inside [refresh], this detaches any
  /// in-flight refresh of the previous session.
  Future<void> setSession(SessionTokens? tokens) async {
    final epoch = ++_sessionEpoch;
    _refreshing = null;
    _refreshingFor = null;
    await _onTokens(tokens);
    if (_sessionEpoch == epoch) {
      // Bump again on install so any request that started with the previous
      // tokens while `_onTokens` was awaiting sees a different epoch and never
      // mistakes session replacement for a same-session rotation.
      _sessionEpoch++;
      _tokens = tokens;
    }
  }

  // ---- Unauthenticated ----

  Future<Map<String, dynamic>> post(String path, [Object? body]) =>
      _send('POST', path, body: body ?? const {}, auth: null);

  // ---- Authenticated ----

  Future<Map<String, dynamic>> authGet(String path) => _authed('GET', path);

  Future<Map<String, dynamic>> authPost(String path, [Object? body]) =>
      _authed('POST', path, body: body ?? const {});

  Future<Map<String, dynamic>> authPut(String path, Object body) =>
      _authed('PUT', path, body: body);

  Future<Map<String, dynamic>> authDelete(String path) =>
      _authed('DELETE', path);

  Future<Map<String, dynamic>> authPatch(String path, Object body) =>
      _authed('PATCH', path, body: body);

  /// Revokes the session on the server (best effort) and forgets the tokens.
  Future<void> logout() async {
    final t = _tokens;
    if (t != null) {
      await logoutToken(t.accessToken);
    }
    await setSession(null);
  }

  /// Revokes a specific access token on the server (best effort) without
  /// modifying this client's current session.
  Future<void> logoutToken(String accessToken) async {
    try {
      await _send('POST', '/v1/session/logout', auth: accessToken);
    } on Exception {
      // Best-effort cleanup.
    }
  }

  /// An access token valid for at least 30 more seconds (for the WebSocket).
  Future<String> freshAccessToken() async => (await _fresh()).accessToken;

  Future<SessionTokens> _fresh() async {
    final t = _tokens;
    if (t == null) {
      throw ApiException(401, 'unauthorized', fromServer: false);
    }
    if (t.accessExpiresAt.isBefore(_now().add(const Duration(seconds: 30)))) {
      return refresh();
    }
    return t;
  }

  Future<Map<String, dynamic>> _authed(String method, String path,
      {Object? body}) async {
    var t = await _fresh();
    final epoch = _sessionEpoch;
    try {
      return await _send(method, path, body: body, auth: t.accessToken);
    } on ApiException catch (e) {
      final cur = _tokens;
      if (e.code == 'session_expired') {
        if (cur == null || _sessionEpoch != epoch) {
          throw SessionReplacedException(hasSession: _tokens != null);
        }
        // Another request already rotated this session while our request was
        // in flight: retry once with the current token without refreshing again.
        final next = identical(cur, t) ? await refresh() : cur;
        return _sendRetry(method, path, body, next.accessToken, epoch);
      }
      if (e.status == 401 && e.fromServer && e.code == 'unauthorized') {
        // If this same session rotated (or is mid-rotation) while our request
        // was in flight, the server rejects the old access token with
        // `unauthorized`: wait for the rotation if in flight and retry once.
        if (cur != null && _sessionEpoch == epoch) {
          if (!identical(cur, t)) {
            return _sendRetry(method, path, body, cur.accessToken, epoch);
          }
          final inFlight = _refreshing;
          if (inFlight != null && identical(_refreshingFor, t)) {
            final next = await inFlight;
            return _sendRetry(method, path, body, next.accessToken, epoch);
          }
        }
      }
      if (e.status == 401 && (cur == null || _sessionEpoch != epoch)) {
        throw SessionReplacedException(hasSession: _tokens != null);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _sendRetry(
    String method,
    String path,
    Object? body,
    String accessToken,
    int epoch,
  ) async {
    try {
      return await _send(method, path, body: body, auth: accessToken);
    } on ApiException catch (e) {
      if (e.status == 401 && (_tokens == null || _sessionEpoch != epoch)) {
        throw SessionReplacedException(hasSession: _tokens != null);
      }
      rethrow;
    }
  }

  /// Rotates the tokens of the current session. Terminal failures
  /// (`refresh_reused`, `session_revoked`, …) clear the session (unless
  /// [preserveSessionOn401] is set) and rethrow.
  ///
  /// Concurrent calls for the same session share one in-flight request until
  /// the rotated tokens are both persisted and installed, preventing a second
  /// refresh with the already-rotated token (`refresh_reused`). A new session
  /// installed via [setSession] or [restore] never joins a refresh of the
  /// previous session.
  Future<SessionTokens> refresh() {
    final current = _tokens;
    if (current == null) {
      return Future.error(ApiException(401, 'unauthorized', fromServer: false));
    }
    if (_refreshing != null && identical(_refreshingFor, current)) {
      return _refreshing!;
    }
    final epoch = _sessionEpoch;
    late final Future<SessionTokens> run;
    run = _doRefresh(current, epoch).whenComplete(() {
      if (identical(_refreshing, run)) {
        _refreshing = null;
        _refreshingFor = null;
      }
    });
    _refreshing = run;
    _refreshingFor = current;
    return run;
  }

  Future<SessionTokens> _doRefresh(SessionTokens current, int epoch) async {
    try {
      final j = await _send('POST', '/v1/session/refresh',
          body: {'refresh_token': current.refreshToken}, auth: null);
      if (_sessionEpoch != epoch || !identical(_tokens, current)) {
        throw SessionReplacedException(hasSession: _tokens != null);
      }
      final next = SessionTokens.fromJson(j, sessionId: current.sessionId);
      // Persist rotated tokens BEFORE first use while keeping `_refreshing`
      // active so concurrent requests wait instead of sending a duplicate
      // refresh with `current.refreshToken`.
      await _onTokens(next);
      if (_sessionEpoch != epoch || !identical(_tokens, current)) {
        throw SessionReplacedException(hasSession: _tokens != null);
      }
      _tokens = next;
      return next;
    } on ApiException catch (e) {
      if (_sessionEpoch != epoch || !identical(_tokens, current)) {
        throw SessionReplacedException(hasSession: _tokens != null);
      }
      if (e.status == 401 && !preserveSessionOn401) {
        await setSession(null);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _send(String method, String path,
      {Object? body, String? auth}) async {
    final req = http.Request(method, Uri.parse('$baseUrl$path'));
    req.headers['Accept'] = 'application/json';
    req.headers[clientVersionHeader] = clientVersion;
    if (auth != null) req.headers['Authorization'] = 'Bearer $auth';
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final http.Response res;
    try {
      res = await http.Response.fromStream(
          await _http.send(req).timeout(timeout));
    } on Exception catch (e) {
      throw NetworkException(e);
    }

    final text = utf8.decode(res.bodyBytes);
    Object? decoded;
    if (text.isNotEmpty) {
      try {
        decoded = jsonDecode(text);
      } on FormatException {
        decoded = null;
      }
    }
    if (res.statusCode >= 200 && res.statusCode < 300) {
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    }

    final err = decoded is Map<String, dynamic> ? decoded['error'] : null;
    final retry = int.tryParse(res.headers['retry-after'] ?? '');
    if (err is Map<String, dynamic>) {
      if (err['code'] == 'client_update_required') onUpdateRequired?.call();
      throw ApiException(
        res.statusCode,
        err['code'] as String? ?? 'internal',
        message: err['message'] as String? ?? '',
        details: (err['details'] as Map?)?.cast<String, dynamic>() ?? const {},
        retryAfter: retry == null ? null : Duration(seconds: retry),
      );
    }
    throw ApiException(res.statusCode, 'internal',
        message: 'HTTP ${res.statusCode}');
  }
}
