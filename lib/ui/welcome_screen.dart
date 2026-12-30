import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../auth/auth_controller.dart';
import '../auth/passkeys.dart';
import '../config.dart';
import '../l10n/strings.dart';
import 'error_text.dart';
import 'external_links.dart';
import 'signup_screen.dart';
import 'widgets.dart';

class WelcomeScreen extends ConsumerStatefulWidget {
  const WelcomeScreen({super.key});

  @override
  ConsumerState<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends ConsumerState<WelcomeScreen> {
  bool _busy = false;
  String? _error;

  /// The last sign-in found no passkey, was cancelled or failed: explain where
  /// the passkey lives and that a lost one means a new account.
  bool _passkeyHelp = false;

  Future<void> _signIn() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(authProvider.notifier).signIn();
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _error = errorText(S.of(context), e);
          _passkeyHelp = _passkeyHelp || _offersPasskeyHelp(e);
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signUp() async {
    final signIn = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const SignupScreen()),
    );
    // The user chose to sign in to the existing account: go straight to the
    // passkey sign-in.
    if (signIn == true && mounted) await _signIn();
  }

  @override
  Widget build(BuildContext context) {
    final reason = ref.watch(authProvider.select((s) => s.signedOutReason));
    final text = Theme.of(context).textTheme;
    final s = S.of(context);
    return AuthScaffold(
      children: [
        if (devPasskeyEnabled) ...[
          const DevPasskeyBanner(),
          const SizedBox(height: 16),
        ],
        Icon(Icons.lock_outline,
            size: 56, color: Theme.of(context).colorScheme.primary),
        const SizedBox(height: 16),
        Text(s.appName,
            textAlign: TextAlign.center, style: text.headlineMedium),
        const SizedBox(height: 8),
        Text(
          s.tagline,
          textAlign: TextAlign.center,
          style: text.bodyMedium,
        ),
        if (reason == SignedOutReason.sessionEnded)
          ErrorBanner(s.sessionEnded),
        if (reason == SignedOutReason.accountDeleted)
          Container(
            key: const ValueKey('account-deleted-banner'),
            margin: const EdgeInsets.only(top: 16),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(s.accountDeletedTitle, style: text.titleSmall),
                const SizedBox(height: 4),
                Text(s.accountDeletedPasskeyHint, style: text.bodyMedium),
              ],
            ),
          ),
        if (_passkeyHelp) const _PasskeyHelp(),
        const SizedBox(height: 32),
        BusyButton(
          label: _passkeyHelp ? s.signInTryAgain : s.signInWithPasskey,
          busy: _busy,
          onPressed: _signIn,
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(52)),
          onPressed: _busy ? null : _signUp,
          child: Text(s.createAccount),
        ),
        if (_error != null) ErrorBanner(_error!),
        const SizedBox(height: 24),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 16,
          runSpacing: 4,
          children: [
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
                visualDensity: VisualDensity.compact,
              ),
              onPressed: () =>
                  openExternalUrl(context, ref, privacyPolicyUri(s)),
              child: Text(s.privacyPolicy, textAlign: TextAlign.center),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
                visualDensity: VisualDensity.compact,
              ),
              onPressed: () => openExternalUrl(context, ref, supportUri(s)),
              child: Text(s.support, textAlign: TextAlign.center),
            ),
          ],
        ),
      ],
    );
  }
}

/// Sign-in failures that may mean the passkey is not on this phone. Network,
/// unsupported-device and app-configuration errors are explained by their own
/// text instead.
bool _offersPasskeyHelp(Object e) => switch (e) {
      PasskeyException(:final failure) => switch (failure) {
          PasskeyFailure.cancelled ||
          PasskeyFailure.noCredentials ||
          PasskeyFailure.noProvider ||
          PasskeyFailure.timeout ||
          PasskeyFailure.other =>
            true,
          PasskeyFailure.domainNotAssociated ||
          PasskeyFailure.unsupported =>
            false,
        },
      ApiException(:final code) => code == 'passkey_invalid',
      _ => false,
    };

/// Where the passkey is kept and what to do if it is lost. There is no account
/// recovery: a lost passkey means a new account (the email can be reused).
class _PasskeyHelp extends StatelessWidget {
  const _PasskeyHelp();

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final theme = Theme.of(context);
    final where = switch (theme.platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => s.signInHelpWhereApple,
      TargetPlatform.android => s.signInHelpWhereGoogle,
      _ => s.signInHelpWhereOther,
    };
    return Container(
      key: const ValueKey('passkey-help'),
      margin: const EdgeInsets.only(top: 24),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(s.signInHelpTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(where),
          const SizedBox(height: 8),
          Text(s.signInHelpOtherDevice),
          const SizedBox(height: 8),
          Text(s.signInHelpLost),
        ],
      ),
    );
  }
}
