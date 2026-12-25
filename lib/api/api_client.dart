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
    this.onSessionLost,
  })  : _http = httpClient ?? http.Client(),
        _now = clock ?? DateTime.now;

  final String baseUrl;
  final Duration timeout;
  final String clientVersion;
  final void Function()? onUpdateRequired;

  /// Called when the server definitively rejects the active session
  /// (`session_revoked`, `refresh_reused`, `refresh_invalid`, …) while
  /// [preserveSessionOn401] is `false`. Not called on explicit sign-out,
  /// account switch, or stale requests from a previous session.
  final void Function(String userId, String sessionId)? onSessionLost;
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

  /// Returns an [ApiClient] view whose authenticated requests and token
  /// lookups are bound to [userId]. When the active session belongs to another
  /// account (or is signed out), calls fail locally with
  /// [SessionReplacedException(hasSession: false)] without touching the network
  /// or mutating the other account's session.
  ApiClient forAccount(String userId) {
    if (userId.isEmpty) {
      throw ArgumentError.value(userId, 'userId', 'must not be empty');
    }
    return _ScopedApiClient(this, userId);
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
  Future<String> freshAccessToken() => _freshAccessToken();

  Future<String> _freshAccessToken({String? expectedUserId}) async {
    final t = await _fresh(expectedUserId: expectedUserId);
    if (expectedUserId != null && _tokens?.userId != expectedUserId) {
      throw SessionReplacedException(hasSession: false);
    }
    return t.accessToken;
  }

  bool _hasSessionFor(String? expectedUserId) => expectedUserId == null
      ? _tokens != null
      : _tokens?.userId == expectedUserId;

  Future<SessionTokens> _fresh({String? expectedUserId}) async {
    final t = _tokens;
    if (t == null) {
      if (expectedUserId != null) {
        throw SessionReplacedException(hasSession: false);
      }
      throw ApiException(401, 'unauthorized', fromServer: false);
    }
    if (expectedUserId != null && t.userId != expectedUserId) {
      throw SessionReplacedException(hasSession: false);
    }
    if (t.accessExpiresAt.isBefore(_now().add(const Duration(seconds: 30)))) {
      return _refresh(expectedUserId: expectedUserId);
    }
    return t;
  }

  Future<Map<String, dynamic>> _authed(String method, String path,
      {Object? body, String? expectedUserId}) async {
    var t = await _fresh(expectedUserId: expectedUserId);
    final epoch = _sessionEpoch;
    try {
      final res = await _send(method, path, body: body, auth: t.accessToken);
      if (expectedUserId != null && _tokens?.userId != expectedUserId) {
        throw SessionReplacedException(hasSession: false);
      }
      return res;
    } on ApiException catch (e) {
      final cur = _tokens;
      if (expectedUserId != null && cur?.userId != expectedUserId) {
        throw SessionReplacedException(hasSession: false);
      }
      if (e.code == 'session_expired') {
        if (cur == null || _sessionEpoch != epoch) {
          throw SessionReplacedException(
              hasSession: _hasSessionFor(expectedUserId));
        }
        // Another request already rotated this session while our request was
        // in flight: retry once with the current token without refreshing again.
        final next = identical(cur, t)
            ? await _refresh(expectedUserId: expectedUserId)
            : cur;
        return _sendRetry(method, path, body, next.accessToken, epoch,
            expectedUserId: expectedUserId);
      }
      if (e.status == 401 && e.fromServer && e.code == 'unauthorized') {
        // If this same session rotated (or is mid-rotation) while our request
        // was in flight, the server rejects the old access token with
        // `unauthorized`: wait for the rotation if in flight and retry once.
        if (cur != null && _sessionEpoch == epoch) {
          if (!identical(cur, t)) {
            return _sendRetry(method, path, body, cur.accessToken, epoch,
                expectedUserId: expectedUserId);
          }
          final inFlight = _refreshing;
          if (inFlight != null && identical(_refreshingFor, t)) {
            final next = await _joinRefresh(inFlight, expectedUserId);
            return _sendRetry(method, path, body, next.accessToken, epoch,
                expectedUserId: expectedUserId);
          }
        }
      }
      if (e.status == 401 && (cur == null || _sessionEpoch != epoch)) {
        throw SessionReplacedException(
            hasSession: _hasSessionFor(expectedUserId));
      }
      if (e.fromServer &&
          e.isSessionTerminal &&
          !preserveSessionOn401 &&
          cur != null &&
          _sessionEpoch == epoch) {
        onSessionLost?.call(cur.userId, cur.sessionId);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _sendRetry(
    String method,
    String path,
    Object? body,
    String accessToken,
    int epoch, {
    String? expectedUserId,
  }) async {
    if (expectedUserId != null && _tokens?.userId != expectedUserId) {
      throw SessionReplacedException(hasSession: false);
    }
    try {
      final res = await _send(method, path, body: body, auth: accessToken);
      if (expectedUserId != null && _tokens?.userId != expectedUserId) {
        throw SessionReplacedException(hasSession: false);
      }
      return res;
    } on ApiException catch (e) {
      if (expectedUserId != null && _tokens?.userId != expectedUserId) {
        throw SessionReplacedException(hasSession: false);
      }
      final cur = _tokens;
      if (e.status == 401 && (cur == null || _sessionEpoch != epoch)) {
        throw SessionReplacedException(
            hasSession: _hasSessionFor(expectedUserId));
      }
      if (e.fromServer &&
          e.isSessionTerminal &&
          !preserveSessionOn401 &&
          cur != null &&
          _sessionEpoch == epoch) {
        onSessionLost?.call(cur.userId, cur.sessionId);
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
  Future<SessionTokens> refresh() => _refresh();

  Future<SessionTokens> _refresh({String? expectedUserId}) {
    final current = _tokens;
    if (current == null) {
      if (expectedUserId != null) {
        return Future.error(SessionReplacedException(hasSession: false));
      }
      return Future.error(ApiException(401, 'unauthorized', fromServer: false));
    }
    if (expectedUserId != null && current.userId != expectedUserId) {
      return Future.error(SessionReplacedException(hasSession: false));
    }
    if (_refreshing != null && identical(_refreshingFor, current)) {
      return _joinRefresh(_refreshing!, expectedUserId);
    }
    final epoch = _sessionEpoch;
    late final Future<SessionTokens> run;
    run = _doRefresh(current, epoch, expectedUserId: expectedUserId)
        .whenComplete(() {
      if (identical(_refreshing, run)) {
        _refreshing = null;
        _refreshingFor = null;
      }
    });
    _refreshing = run;
    _refreshingFor = current;
    return run;
  }

  /// Joins an in-flight refresh [inFlight] and normalizes [SessionReplacedException]
  /// (or a post-completion account switch) against [expectedUserId] so a scoped
  /// caller never receives `hasSession: true` after switching to another account.
  Future<SessionTokens> _joinRefresh(
    Future<SessionTokens> inFlight,
    String? expectedUserId,
  ) async {
    if (expectedUserId == null) return inFlight;
    try {
      final next = await inFlight;
      if (_tokens?.userId != expectedUserId) {
        throw SessionReplacedException(hasSession: false);
      }
      return next;
    } on SessionReplacedException {
      throw SessionReplacedException(hasSession: _hasSessionFor(expectedUserId));
    }
  }

  Future<SessionTokens> _doRefresh(SessionTokens current, int epoch,
      {String? expectedUserId}) async {
    try {
      final j = await _send('POST', '/v1/session/refresh',
          body: {'refresh_token': current.refreshToken}, auth: null);
      if (_sessionEpoch != epoch || !identical(_tokens, current)) {
        throw SessionReplacedException(
            hasSession: _hasSessionFor(expectedUserId));
      }
      final next = SessionTokens.fromJson(j, sessionId: current.sessionId);
      // Persist rotated tokens BEFORE first use while keeping `_refreshing`
      // active so concurrent requests wait instead of sending a duplicate
      // refresh with `current.refreshToken`.
      await _onTokens(next);
      if (_sessionEpoch != epoch || !identical(_tokens, current)) {
        throw SessionReplacedException(
            hasSession: _hasSessionFor(expectedUserId));
      }
      _tokens = next;
      return next;
    } on ApiException catch (e) {
      if (_sessionEpoch != epoch || !identical(_tokens, current)) {
        throw SessionReplacedException(
            hasSession: _hasSessionFor(expectedUserId));
      }
      if (e.status == 401 && !preserveSessionOn401) {
        try {
          await setSession(null);
        } on Object {
          // Storage write failed; still clear in-memory tokens if no newer
          // session took over so onSessionLost can transition out of chats.
          if (identical(_tokens, current)) {
            restore(null);
          }
        }
        if (_tokens == null) {
          onSessionLost?.call(current.userId, current.sessionId);
        }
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

/// Account-bound view over an [ApiClient]. Every authenticated request,
/// token refresh, and access-token lookup verifies that the active session
/// belongs to [_userId] both before sending and when the response arrives.
class _ScopedApiClient implements ApiClient {
  _ScopedApiClient(this._parent, this._userId);

  final ApiClient _parent;
  final String _userId;

  @override
  String get baseUrl => _parent.baseUrl;

  @override
  Duration get timeout => _parent.timeout;

  @override
  String get clientVersion => _parent.clientVersion;

  @override
  void Function()? get onUpdateRequired => _parent.onUpdateRequired;

  @override
  void Function(String userId, String sessionId)? get onSessionLost =>
      _parent.onSessionLost;

  @override
  http.Client get httpClient => _parent.httpClient;

  @override
  bool get preserveSessionOn401 => _parent.preserveSessionOn401;

  @override
  set preserveSessionOn401(bool value) => _parent.preserveSessionOn401 = value;

  @override
  SessionTokens? get tokens {
    final t = _parent.tokens;
    return t != null && t.userId == _userId ? t : null;
  }

  @override
  ApiClient forAccount(String userId) =>
      userId == _userId ? this : _parent.forAccount(userId);

  @override
  void restore(SessionTokens? tokens) => _parent.restore(tokens);

  @override
  Future<void> setSession(SessionTokens? tokens) => _parent.setSession(tokens);

  @override
  Future<Map<String, dynamic>> post(String path, [Object? body]) =>
      _parent.post(path, body);

  @override
  Future<Map<String, dynamic>> authGet(String path) =>
      _parent._authed('GET', path, expectedUserId: _userId);

  @override
  Future<Map<String, dynamic>> authPost(String path, [Object? body]) =>
      _parent._authed('POST', path,
          body: body ?? const {}, expectedUserId: _userId);

  @override
  Future<Map<String, dynamic>> authPut(String path, Object body) =>
      _parent._authed('PUT', path, body: body, expectedUserId: _userId);

  @override
  Future<Map<String, dynamic>> authDelete(String path) =>
      _parent._authed('DELETE', path, expectedUserId: _userId);

  @override
  Future<Map<String, dynamic>> authPatch(String path, Object body) =>
      _parent._authed('PATCH', path, body: body, expectedUserId: _userId);

  @override
  Future<void> logout() => _parent.logout();

  @override
  Future<void> logoutToken(String accessToken) =>
      _parent.logoutToken(accessToken);

  @override
  Future<String> freshAccessToken() =>
      _parent._freshAccessToken(expectedUserId: _userId);

  @override
  Future<SessionTokens> refresh() => _parent._refresh(expectedUserId: _userId);

  @override
  TokenSink get _onTokens => _parent._onTokens;

  @override
  http.Client get _http => _parent._http;

  @override
  DateTime Function() get _now => _parent._now;

  @override
  SessionTokens? get _tokens => _parent._tokens;

  @override
  set _tokens(SessionTokens? value) => _parent._tokens = value;

  @override
  Future<SessionTokens>? get _refreshing => _parent._refreshing;

  @override
  set _refreshing(Future<SessionTokens>? value) => _parent._refreshing = value;

  @override
  SessionTokens? get _refreshingFor => _parent._refreshingFor;

  @override
  set _refreshingFor(SessionTokens? value) => _parent._refreshingFor = value;

  @override
  int get _sessionEpoch => _parent._sessionEpoch;

  @override
  set _sessionEpoch(int value) => _parent._sessionEpoch = value;

  @override
  bool _hasSessionFor(String? expectedUserId) =>
      _parent._hasSessionFor(expectedUserId);

  @override
  Future<String> _freshAccessToken({String? expectedUserId}) =>
      _parent._freshAccessToken(expectedUserId: expectedUserId ?? _userId);

  @override
  Future<SessionTokens> _fresh({String? expectedUserId}) =>
      _parent._fresh(expectedUserId: expectedUserId ?? _userId);

  @override
  Future<Map<String, dynamic>> _authed(String method, String path,
          {Object? body, String? expectedUserId}) =>
      _parent._authed(method, path,
          body: body, expectedUserId: expectedUserId ?? _userId);

  @override
  Future<Map<String, dynamic>> _sendRetry(
          String method, String path, Object? body, String accessToken, int epoch,
          {String? expectedUserId}) =>
      _parent._sendRetry(method, path, body, accessToken, epoch,
          expectedUserId: expectedUserId ?? _userId);

  @override
  Future<SessionTokens> _refresh({String? expectedUserId}) =>
      _parent._refresh(expectedUserId: expectedUserId ?? _userId);

  @override
  Future<SessionTokens> _joinRefresh(
          Future<SessionTokens> inFlight, String? expectedUserId) =>
      _parent._joinRefresh(inFlight, expectedUserId ?? _userId);

  @override
  Future<SessionTokens> _doRefresh(SessionTokens current, int epoch,
          {String? expectedUserId}) =>
      _parent._doRefresh(current, epoch,
          expectedUserId: expectedUserId ?? _userId);

  @override
  Future<Map<String, dynamic>> _send(String method, String path,
          {Object? body, String? auth}) =>
      _parent._send(method, path, body: body, auth: auth);
}
