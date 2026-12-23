// Lost passkey (Ф-37): the sign-in screen explains where the passkey lives and
// that a lost one means a new account; signup on a used email asks to confirm
// creating a new account.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/passkeys.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/l10n/strings_ru.dart';
import 'package:messenger/ui/welcome_screen.dart';
import 'package:messenger/ui/widgets.dart';

class _Script {
  Object? signInError;
  int signIns = 0;
  bool emailInUse = false;
  Object? createError;
  final created = <(String, String, bool)>[];
}

class _FakeAuth extends AuthController {
  _FakeAuth(this.script);
  final _Script script;

  @override
  AuthState build() => const AuthState(AuthStage.signedOut);

  @override
  Future<void> signIn() async {
    script.signIns++;
    final e = script.signInError;
    if (e != null) throw e;
  }

  @override
  Future<EmailAttempt> startEmail(String email) async =>
      EmailAttempt('a1', DateTime.utc(2030));

  @override
  Future<EmailVerification> verifyCode(String attemptId, String code) async =>
      EmailVerification('rt', emailInUse: script.emailInUse);

  @override
  Future<void> createAccount(String registrationToken, String name,
      {bool moveEmail = false}) async {
    script.created.add((registrationToken, name, moveEmail));
    final e = script.createError;
    if (e != null) throw e;
  }
}

Widget _app(_Script script,
        {Locale locale = const Locale('en'),
        TargetPlatform platform = TargetPlatform.android}) =>
    ProviderScope(
      overrides: [authProvider.overrideWith(() => _FakeAuth(script))],
      child: MaterialApp(
        theme: ThemeData(platform: platform),
        locale: locale,
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        home: const WelcomeScreen(),
      ),
    );

void main() {
  const en = StringsEn();
  const ru = StringsRu();
  late _Script script;

  setUp(() => script = _Script());

  /// A small phone: long texts must wrap, not overflow.
  void smallScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  group('sign-in without a passkey', () {
    testWidgets('no passkey on the phone: where it lives, try again, create',
        (tester) async {
      smallScreen(tester);
      script.signInError = PasskeyException(PasskeyFailure.noCredentials);
      await tester.pumpWidget(_app(script));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('passkey-help')), findsNothing);

      await tapText(tester, en.signInWithPasskey);
      expect(find.text(en.errPasskeyNoCredentials), findsOneWidget);
      expect(find.text(en.signInHelpTitle), findsOneWidget);
      expect(find.text(en.signInHelpWhereGoogle), findsOneWidget);
      expect(find.text(en.signInHelpOtherDevice), findsOneWidget);
      expect(find.text(en.signInHelpLost), findsOneWidget);
      expect(find.text(en.signInWithPasskey), findsNothing);
      expect(find.text(en.createAccount), findsOneWidget);

      script.signInError = null;
      await tapText(tester, en.signInTryAgain);
      expect(script.signIns, 2);
    });

    testWidgets('cancelled dialog: the help without an error', (tester) async {
      script.signInError = PasskeyException(PasskeyFailure.cancelled);
      await tester.pumpWidget(_app(script, platform: TargetPlatform.iOS));
      await tester.pumpAndSettle();
      await tapText(tester, en.signInWithPasskey);
      expect(find.text(en.signInHelpWhereApple), findsOneWidget);
      expect(find.text(en.signInHelpLost), findsOneWidget);
      expect(find.text(en.signInTryAgain), findsOneWidget);
      expect(find.byType(ErrorBanner), findsNothing);
    });

    testWidgets('a passkey the server rejects: the help and the error',
        (tester) async {
      script.signInError = ApiException(401, 'passkey_invalid');
      await tester.pumpWidget(_app(script));
      await tester.pumpAndSettle();
      await tapText(tester, en.signInWithPasskey);
      expect(find.text(en.errPasskeyInvalid), findsOneWidget);
      expect(find.text(en.signInHelpTitle), findsOneWidget);
      expect(find.text(en.signInTryAgain), findsOneWidget);
    });

    testWidgets('expired sign-in check: only the error, no passkey help',
        (tester) async {
      script.signInError = ApiException(400, 'ceremony_invalid');
      await tester.pumpWidget(_app(script));
      await tester.pumpAndSettle();
      await tapText(tester, en.signInWithPasskey);
      expect(find.text(en.errCeremonyInvalid), findsOneWidget);
      expect(find.byKey(const ValueKey('passkey-help')), findsNothing);
      expect(find.text(en.signInHelpTitle), findsNothing);
      expect(find.text(en.signInWithPasskey), findsOneWidget);
    });

    testWidgets('no network: only the error, no passkey help', (tester) async {
      script.signInError = NetworkException(Exception('offline'));
      await tester.pumpWidget(_app(script));
      await tester.pumpAndSettle();
      await tapText(tester, en.signInWithPasskey);
      expect(find.text(en.errNetwork), findsOneWidget);
      expect(find.text(en.signInHelpTitle), findsNothing);
      expect(find.text(en.signInWithPasskey), findsOneWidget);
    });

    testWidgets('Russian texts fit a small screen', (tester) async {
      smallScreen(tester);
      script.signInError = PasskeyException(PasskeyFailure.noCredentials);
      await tester.pumpWidget(_app(script, locale: const Locale('ru')));
      await tester.pumpAndSettle();
      await tapText(tester, ru.signInWithPasskey);
      expect(find.text(ru.signInHelpWhereGoogle), findsOneWidget);
      expect(find.text(ru.signInHelpLost), findsOneWidget);
      expect(find.text(ru.signInTryAgain), findsOneWidget);
      expect(find.text(ru.createAccount), findsOneWidget);
    });
  });

  group('signup on a used email', () {
    Future<void> reachConfirmation(WidgetTester tester, S s,
        {Locale locale = const Locale('en')}) async {
      script.emailInUse = true;
      await tester.pumpWidget(_app(script, locale: locale));
      await tester.pumpAndSettle();
      await tapText(tester, s.createAccount);
      await tester.enterText(find.byType(TextField), 'alice@example.com');
      await tapText(tester, s.getCode);
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pumpAndSettle();
    }

    /// Unmounts the screens, which stops the resend timer.
    Future<void> done(WidgetTester tester) =>
        tester.pumpWidget(const SizedBox());

    testWidgets('the confirmation explains and offers three choices',
        (tester) async {
      smallScreen(tester);
      await reachConfirmation(tester, en);
      expect(find.text(en.emailInUseTitle), findsOneWidget);
      expect(find.text(en.emailInUseBody), findsOneWidget);
      expect(find.text(en.signInWithPasskey), findsOneWidget);
      expect(find.text(en.emailInUseCreateNew), findsOneWidget);
      expect(find.text(en.cancel), findsOneWidget);
      expect(script.created, isEmpty);
      await done(tester);
    });

    testWidgets('"Create new account" continues with the same token',
        (tester) async {
      await reachConfirmation(tester, en);
      await tapText(tester, en.emailInUseCreateNew);
      expect(find.text(en.nameTitle), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Alice');
      await tapText(tester, en.createPasskey);
      expect(script.created, [('rt', 'Alice', true)]);
      await done(tester);
    });

    testWidgets('"Sign in with passkey" goes back and signs in',
        (tester) async {
      await reachConfirmation(tester, en);
      await tapText(tester, en.signInWithPasskey);
      expect(find.text(en.emailInUseTitle), findsNothing);
      expect(find.text(en.tagline), findsOneWidget);
      expect(script.signIns, 1);
      expect(script.created, isEmpty);
      await done(tester);
    });

    testWidgets('"Cancel" goes back without signing in or creating',
        (tester) async {
      await reachConfirmation(tester, en);
      await tapText(tester, en.cancel);
      expect(find.text(en.tagline), findsOneWidget);
      expect(script.signIns, 0);
      expect(script.created, isEmpty);
      await done(tester);
    });

    testWidgets('a free email skips the confirmation', (tester) async {
      await tester.pumpWidget(_app(script));
      await tester.pumpAndSettle();
      await tapText(tester, en.createAccount);
      await tester.enterText(find.byType(TextField), 'bob@example.com');
      await tapText(tester, en.getCode);
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pumpAndSettle();
      expect(find.text(en.emailInUseTitle), findsNothing);
      expect(find.text(en.nameTitle), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Bob');
      await tapText(tester, en.createPasskey);
      expect(script.created, [('rt', 'Bob', false)]);
      await done(tester);
    });

    testWidgets('email taken meanwhile: explained, back to the email step',
        (tester) async {
      await reachConfirmation(tester, en);
      await tapText(tester, en.emailInUseCreateNew);
      script.createError = ApiException(409, 'account_exists');
      await tester.enterText(find.byType(TextField), 'Alice');
      await tapText(tester, en.createPasskey);
      expect(find.text(en.errAccountExists), findsOneWidget);
      expect(find.text(en.emailTitle), findsOneWidget);
      await done(tester);
    });

    testWidgets('Russian confirmation fits a small screen', (tester) async {
      smallScreen(tester);
      await reachConfirmation(tester, ru, locale: const Locale('ru'));
      expect(find.text(ru.emailInUseBody), findsOneWidget);
      expect(find.text(ru.emailInUseCreateNew), findsOneWidget);
      expect(find.text(ru.cancel), findsOneWidget);
      await done(tester);
    });
  });
}
