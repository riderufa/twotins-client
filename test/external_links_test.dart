import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/l10n/strings_ru.dart';
import 'package:messenger/ui/about_screen.dart';
import 'package:messenger/ui/external_links.dart';
import 'package:messenger/ui/signup_screen.dart';
import 'package:messenger/ui/welcome_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';

class _IdleAuth extends AuthController {
  @override
  AuthState build() => const AuthState(AuthStage.signedOut);
}

final _info = PackageInfo(
  appName: 'TwoTins',
  packageName: 'app.twotins.messenger',
  version: '1.0.0',
  buildNumber: '1',
);

Widget _wrap({
  required Widget home,
  required Future<bool> Function(Uri) launcher,
  Locale locale = const Locale('en'),
  double textScale = 1.0,
}) =>
    ProviderScope(
      overrides: [
        authProvider.overrideWith(_IdleAuth.new),
        packageInfoProvider.overrideWith((_) => _info),
        externalUrlLauncherProvider.overrideWithValue(launcher),
      ],
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: home,
      ),
    );

void _smallPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 568);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  const en = StringsEn();
  const ru = StringsRu();

  Future<String?> captureClipboard(
    WidgetTester tester,
    Future<void> Function() action,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });
    await action();
    return copied;
  }

  group('AboutScreen links', () {
    for (final (locale, s, expectedPrivacy, expectedSupport) in [
      (
        const Locale('en'),
        en as S,
        'https://twotins.app/privacy',
        'https://twotins.app/support',
      ),
      (
        const Locale('ru'),
        ru as S,
        'https://twotins.app/ru/privacy',
        'https://twotins.app/ru/support',
      ),
    ]) {
      testWidgets('opens localized privacy and support URLs ($locale)',
          (tester) async {
        final opened = <Uri>[];
        await tester.pumpWidget(_wrap(
          home: const AboutScreen(),
          locale: locale,
          launcher: (uri) async {
            opened.add(uri);
            return true;
          },
        ));
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.text(s.privacyPolicy));
        await tester.tap(find.text(s.privacyPolicy));
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.text(s.support));
        await tester.tap(find.text(s.support));
        await tester.pumpAndSettle();

        expect(opened.map((u) => u.toString()),
            [expectedPrivacy, expectedSupport]);
      });
    }

    testWidgets('copies URL and shows snackbar when launch returns false',
        (tester) async {
      final copied = await captureClipboard(tester, () async {
        await tester.pumpWidget(_wrap(
          home: const AboutScreen(),
          launcher: (_) async => false,
        ));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(en.privacyPolicy));
        await tester.tap(find.text(en.privacyPolicy));
        await tester.pumpAndSettle();
      });

      expect(copied, 'https://twotins.app/privacy');
      expect(find.text(en.aboutLinkCopied), findsOneWidget);
    });

    testWidgets('copies URL and shows snackbar when launch throws',
        (tester) async {
      final copied = await captureClipboard(tester, () async {
        await tester.pumpWidget(_wrap(
          home: const AboutScreen(),
          locale: const Locale('ru'),
          launcher: (_) async => throw PlatformException(code: 'failed'),
        ));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(ru.support));
        await tester.tap(find.text(ru.support));
        await tester.pumpAndSettle();
      });

      expect(copied, 'https://twotins.app/ru/support');
      expect(find.text(ru.aboutLinkCopied), findsOneWidget);
    });
  });

  group('WelcomeScreen links', () {
    for (final (locale, s, expectedPrivacy, expectedSupport) in [
      (
        const Locale('en'),
        en as S,
        'https://twotins.app/privacy',
        'https://twotins.app/support',
      ),
      (
        const Locale('ru'),
        ru as S,
        'https://twotins.app/ru/privacy',
        'https://twotins.app/ru/support',
      ),
    ]) {
      testWidgets('shows and opens privacy and support links ($locale)',
          (tester) async {
        final opened = <Uri>[];
        await tester.pumpWidget(_wrap(
          home: const WelcomeScreen(),
          locale: locale,
          launcher: (uri) async {
            opened.add(uri);
            return true;
          },
        ));
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.text(s.privacyPolicy));
        await tester.tap(find.text(s.privacyPolicy));
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.text(s.support));
        await tester.tap(find.text(s.support));
        await tester.pumpAndSettle();

        expect(opened.map((u) => u.toString()),
            [expectedPrivacy, expectedSupport]);
      });

      testWidgets('does not overflow on small iPhone with large font ($locale)',
          (tester) async {
        _smallPhone(tester);
        await tester.pumpWidget(_wrap(
          home: const WelcomeScreen(),
          locale: locale,
          textScale: 2.0,
          launcher: (_) async => true,
        ));
        await tester.pumpAndSettle();
        expect(find.text(s.privacyPolicy), findsOneWidget);
        expect(find.text(s.support), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('copies URL on launch failure', (tester) async {
      final copied = await captureClipboard(tester, () async {
        await tester.pumpWidget(_wrap(
          home: const WelcomeScreen(),
          launcher: (_) async => false,
        ));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(en.support));
        await tester.tap(find.text(en.support));
        await tester.pumpAndSettle();
      });

      expect(copied, 'https://twotins.app/support');
      expect(find.text(en.aboutLinkCopied), findsOneWidget);
    });
  });

  group('SignupScreen email step privacy link', () {
    for (final (locale, s, expectedPrivacy) in [
      (const Locale('en'), en as S, 'https://twotins.app/privacy'),
      (const Locale('ru'), ru as S, 'https://twotins.app/ru/privacy'),
    ]) {
      testWidgets('shows and opens privacy link without checkbox ($locale)',
          (tester) async {
        final opened = <Uri>[];
        await tester.pumpWidget(_wrap(
          home: const SignupScreen(),
          locale: locale,
          launcher: (uri) async {
            opened.add(uri);
            return true;
          },
        ));
        await tester.pumpAndSettle();

        expect(find.byType(Checkbox), findsNothing);
        await tester.ensureVisible(find.text(s.privacyPolicy));
        await tester.tap(find.text(s.privacyPolicy));
        await tester.pumpAndSettle();

        expect(opened.map((u) => u.toString()), [expectedPrivacy]);
      });

      testWidgets('does not overflow on small iPhone with large font ($locale)',
          (tester) async {
        _smallPhone(tester);
        await tester.pumpWidget(_wrap(
          home: const SignupScreen(),
          locale: locale,
          textScale: 2.0,
          launcher: (_) async => true,
        ));
        await tester.pumpAndSettle();
        expect(find.text(s.privacyPolicy), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('copies URL on launch failure', (tester) async {
      final copied = await captureClipboard(tester, () async {
        await tester.pumpWidget(_wrap(
          home: const SignupScreen(),
          locale: const Locale('ru'),
          launcher: (_) async => false,
        ));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(ru.privacyPolicy));
        await tester.tap(find.text(ru.privacyPolicy));
        await tester.pumpAndSettle();
      });

      expect(copied, 'https://twotins.app/ru/privacy');
      expect(find.text(ru.aboutLinkCopied), findsOneWidget);
    });
  });
}
