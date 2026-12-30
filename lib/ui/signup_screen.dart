import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../auth/auth_controller.dart';
import '../auth/passkeys.dart';
import '../l10n/strings.dart';
import 'error_text.dart';
import 'external_links.dart';
import 'widgets.dart';

enum _Step { email, code, emailInUse, name }

/// Email → 6-digit code → display name → passkey. When the account is created
/// the auth stage changes and the app root pops this screen.
///
/// If the email already has an account, the user is told that it opens only
/// with its passkey and confirms creating a new account instead (the email
/// moves to it). Popping with `true` asks the welcome screen to sign in.
class SignupScreen extends ConsumerStatefulWidget {
  const SignupScreen({super.key});

  @override
  ConsumerState<SignupScreen> createState() => _SignupScreenState();
}

class _SignupScreenState extends ConsumerState<SignupScreen> {
  final _email = TextEditingController();
  final _code = TextEditingController();
  final _name = TextEditingController();

  _Step _step = _Step.email;
  EmailAttempt? _attempt;
  String? _registrationToken;

  /// The user confirmed creating a new account on a used email.
  bool _moveEmail = false;
  bool _busy = false;
  String? _error;

  Timer? _resendTimer;
  int _resendIn = 0;

  AuthController get _auth => ref.read(authProvider.notifier);

  @override
  void dispose() {
    _resendTimer?.cancel();
    _email.dispose();
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(S.of(context), e);
        switch (e.code) {
          case 'code_expired' ||
                'code_attempts_exceeded' ||
                'attempt_not_found' ||
                'attempt_already_used':
            _code.clear();
          case 'registration_token_invalid' || 'account_exists':
            // The 15-minute token expired, or another new account took the
            // email after the code was checked: confirm the email again.
            _registrationToken = null;
            _code.clear();
            _step = _Step.email;
        }
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = errorText(S.of(context), e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _startResendTimer() {
    _resendTimer?.cancel();
    setState(() => _resendIn = 60);
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || _resendIn <= 1) {
        t.cancel();
        if (mounted) setState(() => _resendIn = 0);
        return;
      }
      setState(() => _resendIn--);
    });
  }

  Future<void> _sendCode() => _run(() async {
        final email = _email.text.trim();
        if (!_looksLikeEmail(email)) {
          throw ApiException(400, 'validation_failed');
        }
        final attempt = await _auth.startEmail(email);
        if (!mounted) return;
        setState(() {
          _attempt = attempt;
          _code.clear();
          _step = _Step.code;
        });
        _startResendTimer();
      });

  Future<void> _verify() => _run(() async {
        final code = _code.text.trim();
        if (code.length != 6) return;
        final verified = await _auth.verifyCode(_attempt!.attemptId, code);
        if (!mounted) return;
        setState(() {
          _registrationToken = verified.registrationToken;
          _moveEmail = false;
          _step = verified.emailInUse ? _Step.emailInUse : _Step.name;
        });
      });

  Future<void> _createAccount() => _run(() async {
        final name = _name.text.trim();
        if (name.isEmpty) return;
        try {
          await _auth.createAccount(_registrationToken!, name,
              moveEmail: _moveEmail);
        } on PasskeyException catch (e) {
          // Closing the system dialog is not an error; the same token works again.
          if (e.failure != PasskeyFailure.cancelled) rethrow;
        }
      });

  /// Closes the signup and asks the welcome screen to sign in.
  void _signInInstead() => Navigator.of(context).pop(true);

  /// Confirmed: create a new account on the used email with the same token.
  void _createNewAccount() => setState(() {
        _error = null;
        _moveEmail = true;
        _step = _Step.name;
      });

  void _back() {
    if (_busy) return;
    if (_step == _Step.email) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _error = null;
      switch (_step) {
        case _Step.email:
          break;
        case _Step.code:
          _step = _Step.email;
        case _Step.emailInUse || _Step.name:
          // Going back past a used code makes no sense: restart from the email.
          _registrationToken = null;
          _step = _Step.email;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final s = S.of(context);
    return PopScope(
      canPop: _step == _Step.email && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: AuthScaffold(
        title: s.signupTitle,
        onBack: _back,
        children: [
          ...switch (_step) {
            _Step.email => _emailStep(s, text),
            _Step.code => _codeStep(s, text),
            _Step.emailInUse => _emailInUseStep(s, text),
            _Step.name => _nameStep(s, text),
          },
          if (_error != null) ErrorBanner(_error!),
        ],
      ),
    );
  }

  List<Widget> _emailStep(S s, TextTheme text) => [
        Text(s.emailTitle, style: text.titleLarge),
        const SizedBox(height: 8),
        Text(s.emailExplainer),
        const SizedBox(height: 24),
        TextField(
          controller: _email,
          autofocus: true,
          keyboardType: TextInputType.emailAddress,
          autofillHints: const [AutofillHints.email],
          autocorrect: false,
          textInputAction: TextInputAction.done,
          maxLength: 254,
          decoration: InputDecoration(
            labelText: s.emailLabel,
            border: OutlineInputBorder(),
            counterText: '',
          ),
          onSubmitted: (_) => _sendCode(),
        ),
        const SizedBox(height: 24),
        BusyButton(label: s.getCode, busy: _busy, onPressed: _sendCode),
        const SizedBox(height: 12),
        Center(
          child: TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
              visualDensity: VisualDensity.compact,
            ),
            onPressed: () => openExternalUrl(context, ref, privacyPolicyUri(s)),
            child: Text(s.privacyPolicy, textAlign: TextAlign.center),
          ),
        ),
      ];

  List<Widget> _codeStep(S s, TextTheme text) => [
        Text(s.codeTitle, style: text.titleLarge),
        const SizedBox(height: 8),
        Text(s.codeSentTo(_email.text.trim())),
        const SizedBox(height: 24),
        TextField(
          controller: _code,
          autofocus: true,
          keyboardType: TextInputType.number,
          autofillHints: const [AutofillHints.oneTimeCode],
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(6),
          ],
          textAlign: TextAlign.center,
          style: text.headlineSmall?.copyWith(letterSpacing: 8),
          decoration: const InputDecoration(border: OutlineInputBorder()),
          onChanged: (v) {
            if (v.length == 6) _verify();
          },
        ),
        const SizedBox(height: 24),
        BusyButton(label: s.continueLabel, busy: _busy, onPressed: _verify),
        const SizedBox(height: 8),
        TextButton(
          onPressed: _busy || _resendIn > 0 ? null : _sendCode,
          child: Text(
              _resendIn > 0 ? s.resendIn(_resendIn) : s.resendCode),
        ),
      ];

  List<Widget> _emailInUseStep(S s, TextTheme text) => [
        Text(s.emailInUseTitle, style: text.titleLarge),
        const SizedBox(height: 8),
        Text(s.emailInUseBody),
        const SizedBox(height: 24),
        FilledButton(
          style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52)),
          onPressed: _signInInstead,
          child: Text(s.signInWithPasskey),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(52)),
          onPressed: _createNewAccount,
          child: Text(s.emailInUseCreateNew),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
      ];

  List<Widget> _nameStep(S s, TextTheme text) => [
        Text(s.nameTitle, style: text.titleLarge),
        const SizedBox(height: 8),
        Text(s.nameExplainer),
        const SizedBox(height: 24),
        TextField(
          controller: _name,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          autofillHints: const [AutofillHints.name],
          maxLength: 64,
          decoration: InputDecoration(
            labelText: s.nameLabel,
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _createAccount(),
        ),
        const SizedBox(height: 16),
        Text(s.passkeyExplainer),
        const SizedBox(height: 24),
        BusyButton(
          label: s.createPasskey,
          busy: _busy,
          onPressed: _createAccount,
        ),
      ];
}

bool _looksLikeEmail(String s) =>
    s.length <= 254 && RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(s);
