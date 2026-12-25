import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/services.dart';

import '../api/api_client.dart';
import '../util/work_loop.dart';

/// A platform push token registered with the server.
class PushToken {
  const PushToken(this.platform, this.token);

  /// `'fcm'` (Android) or `'apns'` (iOS).
  final String platform;
  final String token;

  @override
  bool operator ==(Object other) =>
      other is PushToken && other.platform == platform && other.token == token;

  @override
  int get hashCode => Object.hash(platform, token);
}

/// Platform bridge for FCM (Android) and APNs (iOS).
///
/// Push notifications are content-free ("New message"): tapping or receiving
/// one only emits [onInboxSignal] so the app fetches and decrypts the inbox.
abstract class PushGateway {
  const PushGateway();

  Future<PushToken?> getToken();
  Stream<PushToken> get onTokenRefresh;
  Stream<void> get onInboxSignal;

  /// Requests OS notification permission if needed. Returns whether
  /// notifications are allowed. Never throws.
  Future<bool> requestPermission() async => true;

  /// Returns whether OS notifications are currently allowed without prompting.
  /// Never throws.
  Future<bool> areNotificationsEnabled() async => true;

  /// Releases resources (e.g. stream subscriptions).
  Future<void> dispose() async {}

  /// Enables or disables automatic push SDK initialization (used on Android to
  /// avoid contacting Google before sign-in). Never throws.
  Future<void> setAutoInitEnabled(bool enabled) async {}

  /// Dismisses any delivered OS notifications shown by this app. Never throws.
  Future<void> clearNotifications() async {}
}

/// Selects the platform [PushGateway]: FCM on Android, native MethodChannel
/// (APNs) on iOS, no-op elsewhere.
PushGateway createPushGateway({
  required TargetPlatform platform,
  bool isWeb = false,
  FcmClient? fcmClient,
}) {
  if (isWeb) return const NoopPushGateway();
  return switch (platform) {
    TargetPlatform.android => FcmPushGateway(client: fcmClient),
    TargetPlatform.iOS => PlatformPushGateway(),
    _ => const NoopPushGateway(),
  };
}

/// Thin wrapper over [FirebaseMessaging] so [FcmPushGateway] can be tested
/// with a fake in unit tests without initializing Firebase.
abstract class FcmClient {
  Future<String?> getToken();
  Future<void> setAutoInitEnabled(bool enabled);
  Stream<String> get onTokenRefresh;
  Stream<Map<String, dynamic>> get onMessage;
  Stream<Map<String, dynamic>> get onMessageOpenedApp;
  Future<Map<String, dynamic>?> getInitialMessage();
  Future<AuthorizationStatus> requestPermission();
  Future<AuthorizationStatus> getAuthorizationStatus();
}

class _FirebaseMessagingClient implements FcmClient {
  const _FirebaseMessagingClient();

  FirebaseMessaging get _messaging => FirebaseMessaging.instance;

  // firebase_messaging 17.2.0 deprecated getToken/onTokenRefresh in favor of
  // opt-in FID registration; the backend sends via FCM HTTP v1 tokens.
  @override
  // ignore: deprecated_member_use
  Future<String?> getToken() => _messaging.getToken();

  @override
  Future<void> setAutoInitEnabled(bool enabled) =>
      _messaging.setAutoInitEnabled(enabled);

  @override
  // ignore: deprecated_member_use
  Stream<String> get onTokenRefresh => _messaging.onTokenRefresh;

  @override
  Stream<Map<String, dynamic>> get onMessage =>
      FirebaseMessaging.onMessage.map((m) => m.data);

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedApp =>
      FirebaseMessaging.onMessageOpenedApp.map((m) => m.data);

  @override
  Future<Map<String, dynamic>?> getInitialMessage() async =>
      (await _messaging.getInitialMessage())?.data;

  @override
  Future<AuthorizationStatus> requestPermission() async =>
      (await _messaging.requestPermission()).authorizationStatus;

  @override
  Future<AuthorizationStatus> getAuthorizationStatus() async =>
      (await _messaging.getNotificationSettings()).authorizationStatus;
}

/// Android push gateway backed by Firebase Cloud Messaging (`firebase_messaging`).
///
/// Foreground messages (`onMessage`), notification taps from background
/// (`onMessageOpenedApp`), and cold-start notification taps (`getInitialMessage`)
/// emit [onInboxSignal] only when `data['type'] == 'inbox'`. Foreground system
/// notifications are not shown because messages arrive over WebSocket.
class FcmPushGateway extends PushGateway {
  FcmPushGateway({FcmClient? client, MethodChannel? channel})
      : _client = client ?? const _FirebaseMessagingClient(),
        _channel = channel ?? const MethodChannel('app.twotins.messenger/push') {
    _signals = StreamController<void>.broadcast(onListen: _ensureStarted);
  }

  final FcmClient _client;
  final MethodChannel _channel;
  late final StreamController<void> _signals;
  final _refreshes = StreamController<PushToken>.broadcast();
  StreamSubscription<String>? _refreshSub;
  StreamSubscription<Map<String, dynamic>>? _messageSub;
  StreamSubscription<Map<String, dynamic>>? _openedSub;
  bool _started = false;
  bool _disposed = false;

  void _ensureStarted() {
    if (_started || _disposed) return;
    _started = true;
    try {
      _messageSub = _client.onMessage.listen(
        _handleData,
        onError: (Object _) {},
      );
      _openedSub = _client.onMessageOpenedApp.listen(
        _handleData,
        onError: (Object _) {},
      );
      unawaited(_checkInitialMessage());
    } on Object {
      // Firebase may be unavailable (e.g. unit tests without Firebase init).
    }
  }

  void _ensureRefreshSub() {
    if (_refreshSub != null || _disposed) return;
    try {
      _refreshSub = _client.onTokenRefresh.listen(
        (token) {
          if (token.isNotEmpty && !_disposed) {
            _refreshes.add(PushToken('fcm', token));
          }
        },
        onError: (Object _) {},
      );
    } on Object {
      // Firebase may be unavailable.
    }
  }

  Future<void> _checkInitialMessage() async {
    try {
      final data = await _client.getInitialMessage();
      if (data != null && !_disposed) {
        _handleData(data);
      }
    } on Object {
      // Best-effort; catchUp() also fetches inbox on startup.
    }
  }

  void _handleData(Map<String, dynamic> data) {
    if (!_disposed && data['type'] == 'inbox') {
      _signals.add(null);
    }
  }

  @override
  Future<PushToken?> getToken() async {
    if (_disposed) return null;
    try {
      final token = await _client.getToken();
      if (token == null || token.isEmpty) return null;
      return PushToken('fcm', token);
    } on Object {
      return null;
    }
  }

  @override
  Stream<PushToken> get onTokenRefresh {
    _ensureRefreshSub();
    return _refreshes.stream;
  }

  @override
  Stream<void> get onInboxSignal => _signals.stream;

  static bool _isAllowed(AuthorizationStatus status) =>
      status == AuthorizationStatus.authorized ||
      status == AuthorizationStatus.provisional;

  @override
  Future<bool> requestPermission() async {
    if (_disposed) return false;
    try {
      return _isAllowed(await _client.requestPermission());
    } on Object {
      return false;
    }
  }

  @override
  Future<bool> areNotificationsEnabled() async {
    if (_disposed) return false;
    try {
      return _isAllowed(await _client.getAuthorizationStatus());
    } on Object {
      return true;
    }
  }

  @override
  Future<void> setAutoInitEnabled(bool enabled) async {
    if (_disposed) return;
    try {
      await _client.setAutoInitEnabled(enabled);
    } on Object {
      // Best-effort.
    }
  }

  @override
  Future<void> clearNotifications() async {
    try {
      await _channel.invokeMethod<void>('clearNotifications');
    } on Object {
      // Best-effort; native handler may not be registered in tests.
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _refreshSub?.cancel();
    await _messageSub?.cancel();
    await _openedSub?.cancel();
    await _refreshes.close();
    await _signals.close();
  }
}

/// Native MethodChannel push gateway (used on iOS for direct APNs).
/// Gracefully returns null when native APNs glue is not present.
class PlatformPushGateway extends PushGateway {
  PlatformPushGateway([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('app.twotins.messenger/push') {
    _channel.setMethodCallHandler(_handleCall);
  }

  final MethodChannel _channel;
  final _refreshes = StreamController<PushToken>.broadcast();
  final _signals = StreamController<void>.broadcast();

  @override
  Future<bool> requestPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestPermission') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> areNotificationsEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('areNotificationsEnabled') ?? true;
    } on MissingPluginException {
      return true;
    } on PlatformException {
      return true;
    }
  }

  Future<void> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onTokenRefresh':
        final args = (call.arguments as Map).cast<String, dynamic>();
        final platform = args['platform'] as String?;
        final token = args['token'] as String?;
        if (platform != null && token != null && token.isNotEmpty) {
          _refreshes.add(PushToken(platform, token));
        }
      case 'onInboxSignal':
        _signals.add(null);
    }
  }

  @override
  Future<PushToken?> getToken() async {
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('getToken');
      if (res == null) return null;
      final platform = res['platform'] as String?;
      final token = res['token'] as String?;
      if (platform == null || token == null || token.isEmpty) return null;
      return PushToken(platform, token);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Stream<PushToken> get onTokenRefresh => _refreshes.stream;

  @override
  Stream<void> get onInboxSignal => _signals.stream;

  @override
  Future<void> clearNotifications() async {
    try {
      await _channel.invokeMethod<void>('clearNotifications');
    } on Object {
      // Best-effort.
    }
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _refreshes.close();
    await _signals.close();
  }
}

class NoopPushGateway extends PushGateway {
  const NoopPushGateway();

  @override
  Future<PushToken?> getToken() async => null;

  @override
  Stream<PushToken> get onTokenRefresh => const Stream.empty();

  @override
  Stream<void> get onInboxSignal => const Stream.empty();
}

/// Keeps the device's push token registered with the server and wakes up inbox
/// sync when a push notification arrives.
class PushManager {
  PushManager({
    required this.api,
    required this.gateway,
    required this.onInboxSignal,
    this.onSessionLost,
    this.wasPermissionAsked,
    this.markPermissionAsked,
  });

  final ApiClient api;
  final PushGateway gateway;
  final Future<void> Function() onInboxSignal;
  final Future<void> Function()? onSessionLost;
  final Future<bool> Function()? wasPermissionAsked;
  final Future<void> Function()? markPermissionAsked;

  StreamSubscription<PushToken>? _refreshSub;
  StreamSubscription<void>? _signalSub;
  PushToken? _registered;
  PushToken? _desired;
  late final _syncing = WorkLoop<void>(_syncLoop,
      initial: null,
      combine: (_, _) {},
      stopped: () => _stopped || _disabled);
  bool _disabled = false;
  bool _stopped = false;

  Future<void> start() async {
    _disabled = false;
    _refreshSub = gateway.onTokenRefresh.listen((t) {
      if (!_stopped && !_disabled) unawaited(register(t));
    });
    _signalSub = gateway.onInboxSignal.listen((_) {
      unawaited(onInboxSignal());
    });
    var asked = false;
    try {
      asked = await wasPermissionAsked?.call() ?? false;
    } on Object {
      // Best-effort; fall through and ask once.
    }
    if (!asked) {
      try {
        await gateway.requestPermission();
      } on Object {
        // Denying or failing permission must not break push setup or the app.
      }
      // Mark only after the prompt returned (with any answer or an error): if
      // the app is killed while the system dialog is open, ask again next time.
      try {
        await markPermissionAsked?.call();
      } on Object {
        // Best-effort.
      }
    }
    if (_stopped || _disabled) return;
    await ensureRegistered();
  }

  /// Registers the latest desired or platform push token if not yet registered.
  /// Safe to call concurrently or again after reconnecting from offline.
  /// Never throws.
  Future<void> ensureRegistered() {
    if (_stopped || _disabled) return Future<void>.value();
    return _sync();
  }

  Future<void> register(PushToken token) {
    _disabled = false;
    _desired = token;
    return _sync();
  }

  /// One run at a time; a token that arrives while a run is finishing (after
  /// its last look at [_desired]) makes it run again instead of waiting for
  /// the next reconnect.
  Future<void> _sync() => _syncing.run();

  Future<void> _syncLoop() async {
    while (!_stopped && !_disabled) {
      var target = _desired;
      if (target == null && _registered == null) {
        try {
          await gateway.setAutoInitEnabled(true);
          if (_stopped || _disabled) return;
          target = await gateway.getToken();
          if (_stopped || _disabled) return;
          _desired ??= target;
        } on Object {
          return;
        }
      }
      target = _desired;
      if (target == null || target == _registered) return;
      try {
        await api.authPut('/v1/devices/push-token', {
          'platform': target.platform,
          'token': target.token,
        });
        if (_stopped || _disabled || _desired == null) return;
        _registered = target;
      } on ApiException catch (e) {
        if (e.isSessionTerminal) {
          try {
            await onSessionLost?.call();
          } on Object {
            // Never propagate out of background push registration.
          }
        }
        return;
      } on Object {
        // Transient network error; retried on reconnect via ensureRegistered().
        return;
      }
    }
  }

  Future<void> unregister() async {
    _disabled = true;
    _registered = null;
    _desired = null;
    final running = _syncing.current;
    if (running != null) await running;
    try {
      await api.authDelete('/v1/devices/push-token');
    } on Object {
      // Best-effort; /v1/session/logout also clears the token server-side.
    }
  }

  Future<void> stop() async {
    _stopped = true;
    await _refreshSub?.cancel();
    await _signalSub?.cancel();
  }
}
