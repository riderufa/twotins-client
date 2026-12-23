import 'dart:async';

/// Runs [pass] one at a time and never loses a request for more work.
///
/// [run] marks that there is work and starts a run unless one is going. A run
/// repeats [pass] while [run] was called again during the previous pass, so
/// work that arrived while a pass was busy (a new outbox row, an inbox
/// signal) is picked up without a new outside event. Two or more calls during
/// one pass give exactly one more pass.
///
/// The future returned by [run] completes when no more work is queued, with
/// the results of all passes of the run folded by [combine] (starting from
/// [initial]). If a pass throws, the run stops and every caller waiting on it
/// gets the error; the next [run] starts a new run (no retry loop here: the
/// owner retries on its own timer or on the next event).
///
/// [stopped] (e.g. after dispose) ends the run before the next pass.
class WorkLoop<T> {
  WorkLoop(
    this._pass, {
    required this._initial,
    required this._combine,
    bool Function()? stopped,
  }) : _stopped = stopped ?? _never;

  final Future<T> Function() _pass;
  final T _initial;
  final T Function(T, T) _combine;
  final bool Function() _stopped;

  Future<T>? _running;
  bool _again = false;

  static bool _never() => false;

  /// The run in progress, if any.
  Future<T>? get current => _running;

  /// Requests a pass; completes when the queue of work is empty.
  Future<T> run() {
    _again = true;
    return _running ??= _loop();
  }

  Future<T> _loop() async {
    var total = _initial;
    try {
      // Let the caller's `??=` store this future before anything completes.
      await Future<void>.value();
      while (_again && !_stopped()) {
        _again = false;
        total = _combine(total, await _pass());
      }
      return total;
    } finally {
      // No await between the last check of `_again` and here: a call that
      // came in during the run was seen by the loop. After an error or a
      // stop, a request made during the failed pass is dropped together with
      // the run (its caller gets the error); the next call starts afresh.
      _again = false;
      _running = null;
    }
  }
}
