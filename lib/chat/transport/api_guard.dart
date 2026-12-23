import '../../api/api_client.dart';

/// Runs server calls and signs out when the session is gone for good
/// (`refresh_reused`, `session_revoked`, …); the error still reaches the caller.
class ApiGuard {
  const ApiGuard(this.onSessionLost);
  final Future<void> Function()? onSessionLost;

  Future<T> call<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on ApiException catch (e) {
      if (e.isSessionTerminal) await onSessionLost?.call();
      rethrow;
    }
  }
}
