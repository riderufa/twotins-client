import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../api/api_client.dart';

/// Opens a WebSocket with the given headers. Replaced in tests.
typedef SocketConnector = WebSocketChannel Function(
    Uri uri, Map<String, String> headers);

/// Creates a one-shot timer (replaced in tests for deterministic reconnects).
typedef OneShotTimerFactory = Timer Function(
    Duration duration, void Function() callback);

WebSocketChannel ioSocket(Uri uri, Map<String, String> headers) =>
    IOWebSocketChannel.connect(uri,
        headers: headers, pingInterval: const Duration(seconds: 30));

/// The `/v1/events` signal channel while the app runs. Signals are only hints;
/// [onConnected] runs after every (re)connect so the caller can catch up on
/// whatever it missed while offline.
class EventChannel {
  EventChannel({
    required this.api,
    required this.onConnected,
    required this.onEvent,
    required this.onSessionRevoked,
    this._connect = ioSocket,
    this._createTimer = Timer.new,
  });

  final ApiClient api;
  final Future<void> Function() onConnected;
  final Future<void> Function(String type, Map<String, dynamic> data) onEvent;
  final Future<void> Function() onSessionRevoked;
  final SocketConnector _connect;
  final OneShotTimerFactory _createTimer;

  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnect;
  int _attempt = 0;
  bool _stopped = false;
  bool _opening = false;

  void start() {
    _stopped = false;
    _open();
  }

  /// Connects now if the socket is down (the app came back to the screen):
  /// skips the wait for the reconnect timer and resets its back-off. Does
  /// nothing while connected, while a connection attempt is in progress or
  /// after [stop] / a revoked session. Returns whether it started a
  /// connection (whose [onConnected] then catches up).
  bool reconnectNow() {
    if (_stopped || _socket != null || _opening) return false;
    _reconnect?.cancel();
    _attempt = 0;
    unawaited(_open());
    return true;
  }

  Future<void> stop() async {
    _stopped = true;
    _reconnect?.cancel();
    await _sub?.cancel();
    await _socket?.sink.close();
    _socket = null;
  }

  Future<void> _open() async {
    if (_stopped || _opening || _socket != null) return;
    _opening = true;
    try {
      final token = await api.freshAccessToken();
      final base = Uri.parse(api.baseUrl);
      final uri = base.replace(
        scheme: base.scheme == 'https' ? 'wss' : 'ws',
        path: '/v1/events',
      );
      final socket = _connect(uri, {
        HttpHeaders.authorizationHeader: 'Bearer $token',
        clientVersionHeader: api.clientVersion,
      });
      await socket.ready;
      if (_stopped) {
        await socket.sink.close();
        return;
      }
      _socket = socket;
      _attempt = 0;
      _sub = socket.stream.listen(
        _onFrame,
        onDone: () => _onClosed(socket.closeCode),
        onError: (_) => _onClosed(null),
        cancelOnError: true,
      );
      unawaited(onConnected().catchError((_) {}));
    } on ApiException catch (e) {
      if (e.isSessionTerminal) {
        await onSessionRevoked();
        return;
      }
      _scheduleReconnect();
    } on SessionReplacedException catch (e) {
      if (e.hasSession) _scheduleReconnect();
    } on Object {
      _scheduleReconnect();
    } finally {
      _opening = false;
    }
  }

  void _onFrame(dynamic frame) {
    if (frame is! String) return;
    final Map<String, dynamic> msg;
    try {
      msg = jsonDecode(frame) as Map<String, dynamic>;
    } on Object {
      return;
    }
    final type = msg['type'] as String? ?? '';
    if (type == 'session_revoked') {
      _stopped = true;
      unawaited(onSessionRevoked());
      return;
    }
    final data = (msg['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    unawaited(onEvent(type, data).catchError((_) {}));
  }

  void _onClosed(int? code) {
    _socket = null;
    if (_stopped) return;
    if (code == 4001) {
      // The server closes with 4001 after session_revoked.
      _stopped = true;
      unawaited(onSessionRevoked());
      return;
    }
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_stopped) return;
    const delays = [1, 2, 5, 10, 30];
    final s = delays[_attempt.clamp(0, delays.length - 1)];
    _attempt++;
    _reconnect?.cancel();
    _reconnect = _createTimer(Duration(seconds: s), _open);
  }
}
