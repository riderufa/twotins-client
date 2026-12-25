import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../auth/auth_controller.dart';
import '../l10n/strings.dart';
import 'error_text.dart';
import 'widgets.dart';

/// Explains what permanent account deletion does, asks for a short confirmation
/// dialog, and then requests fresh passkey confirmation via [AuthController].
class DeleteAccountScreen extends ConsumerStatefulWidget {
  const DeleteAccountScreen({super.key});

  @override
  ConsumerState<DeleteAccountScreen> createState() =>
      _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends ConsumerState<DeleteAccountScreen> {
  bool _busy = false;
  String? _error;

  Future<void> _confirmAndDelete() async {
    if (_busy) return;
    final s = S.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.deleteAccountConfirmTitle),
        content: Text(s.deleteAccountConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              s.deleteAccountConfirmAction,
              style: TextStyle(color: Theme.of(ctx).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(authProvider.notifier).deleteAccount();
    } on Object catch (e) {
      if (mounted) {
        setState(() => _error = errorText(S.of(context), e));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: Text(s.deleteAccountTitle),
          automaticallyImplyLeading: !_busy,
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  Icon(Icons.delete_forever_outlined,
                      size: 48, color: scheme.error),
                  const SizedBox(height: 16),
                  Text(s.deleteAccountIntro, style: theme.textTheme.titleMedium),
                  const SizedBox(height: 12),
                  _Bullet(s.deleteAccountPermanent),
                  _Bullet(s.deleteAccountPeersKeepHistory),
                  _Bullet(s.deleteAccountGroupsTransfer),
                  _Bullet(s.deleteAccountEmailFreed),
                  _Bullet(s.deleteAccountPasskeyManual),
                  if (_error != null) ErrorBanner(_error!),
                  const SizedBox(height: 24),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                      backgroundColor: scheme.error,
                      foregroundColor: scheme.onError,
                    ),
                    onPressed: _busy ? null : _confirmAndDelete,
                    child: _busy
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: scheme.onError,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(s.deleteAccountProgress),
                            ],
                          )
                        : Text(s.deleteAccountAction),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Bullet extends StatelessWidget {
  const _Bullet(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 8, top: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [const Text('•  '), Expanded(child: Text(text))],
        ),
      );
}
