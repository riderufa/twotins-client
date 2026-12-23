import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The app's lifecycle state (on screen or not), kept current by a
/// [WidgetsBindingObserver] for the life of the [ProviderContainer].
/// Overridden in tests that run without a widgets binding.
final appLifecycleProvider =
    NotifierProvider<AppLifecycle, AppLifecycleState>(AppLifecycle.new);

class AppLifecycle extends Notifier<AppLifecycleState>
    with WidgetsBindingObserver {
  @override
  AppLifecycleState build() {
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    ref.onDispose(() => binding.removeObserver(this));
    // Null before the platform reported a state: the app is starting on
    // screen.
    return binding.lifecycleState ?? AppLifecycleState.resumed;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      this.state = state;
}

/// Creates a periodic timer (replaced in tests for deterministic timing).
typedef PeriodicTimerFactory = Timer Function(
    Duration duration, void Function(Timer) callback);

/// What the account does when the app comes back to the screen and while it
/// stays there (Ф-22). Built by `messengerProvider`, fed with lifecycle
/// changes and disposed with it (sign-out).
///
/// - Back on screen ([AppLifecycleState.resumed] after the app was hidden or
///   paused): [onResumed] (fetch the inbox, send the outbox, reconnect the
///   event channel now, check prekeys) and the key timer starts.
/// - [AppLifecycleState.inactive] and back (a system dialog, Control Center,
///   a Face ID prompt: the app stayed visible): only the key timer stops and
///   starts again.
/// - Leaving the screen (paused, hidden, inactive): the key timer stops;
///   nothing new is started, work in progress finishes.
/// - On screen: [onKeyTimer] every [keyCheckEvery].
class ForegroundSync {
  ForegroundSync({
    required AppLifecycleState initial,
    required this.onResumed,
    required this.onKeyTimer,
    required this.keyCheckEvery,
    this._createTimer = Timer.periodic,
  })  : _state = initial,
        // Started off screen (e.g. woken in the background): coming on
        // screen later is a return.
        _wasHidden = _offScreen(initial) {
    // At start the caller catches up on its own; only the timer starts.
    if (initial == AppLifecycleState.resumed) _startTimer();
  }

  static bool _offScreen(AppLifecycleState s) =>
      s == AppLifecycleState.hidden ||
      s == AppLifecycleState.paused ||
      s == AppLifecycleState.detached;

  final void Function() onResumed;
  final void Function() onKeyTimer;
  final Duration keyCheckEvery;
  final PeriodicTimerFactory _createTimer;

  AppLifecycleState _state;
  bool _wasHidden;
  Timer? _timer;
  bool _disposed = false;

  bool get foreground => _state == AppLifecycleState.resumed;

  /// Whether the key timer is running (for tests).
  bool get timerActive => _timer?.isActive ?? false;

  void onLifecycle(AppLifecycleState next) {
    if (_disposed || next == _state) return;
    final wasForeground = foreground;
    _state = next;
    if (_offScreen(next)) _wasHidden = true;
    if (foreground && !wasForeground) {
      _startTimer();
      if (_wasHidden) {
        _wasHidden = false;
        onResumed();
      }
    } else if (!foreground) {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = _createTimer(keyCheckEvery, (_) {
      if (!_disposed && foreground) onKeyTimer();
    });
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}

/// The single rule for read receipts: messages count as read only while the
/// user can see them, i.e. the app is on screen ([AppLifecycleState.resumed],
/// not merely inactive behind a system dialog) and the chat's route is the
/// top one, and only when there is something unread.
bool shouldMarkRead({
  required AppLifecycleState lifecycle,
  required bool routeIsCurrent,
  required bool hasUnread,
}) =>
    hasUnread && routeIsCurrent && lifecycle == AppLifecycleState.resumed;
