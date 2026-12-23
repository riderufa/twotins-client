import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/ui/about_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';

final _info = PackageInfo(
  appName: 'TwoTins',
  packageName: 'app.twotins.messenger',
  version: '1.2.3',
  buildNumber: '45',
);

const _source =
    'https://github.com/riderufa/twotins-client/tree/v1.2.3%2B45';

Future<void> _pump(WidgetTester tester, {bool infoFails = false}) async {
  await tester.pumpWidget(
    ProviderScope(
      retry: (_, _) => null,
      overrides: [
        packageInfoProvider.overrideWith(
            (_) => infoFails ? throw StateError('no info') : _info),
      ],
      child: MaterialApp(
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        locale: const Locale('en'),
        home: const AboutScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows version, notices and copies the link to the tag',
      (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    await _pump(tester);
    expect(find.text('Version 1.2.3 (45)'), findsOneWidget);
    expect(find.textContaining('© 2026'), findsOneWidget);
    expect(find.textContaining('no warranty'), findsOneWidget);
    await tester.tap(find.text(_source));
    await tester.pumpAndSettle();
    expect(copied, _source);
    expect(find.text('Link copied'), findsOneWidget);
  });

  testWidgets('without package info links to the repository only',
      (tester) async {
    await _pump(tester, infoFails: true);
    expect(find.textContaining('Version'), findsNothing);
    expect(find.text('Source code of this version'), findsNothing);
    expect(find.text('Source code'), findsOneWidget);
    expect(find.text(sourceRepository), findsOneWidget);
  });

  testWidgets('opens the bundled license', (tester) async {
    await _pump(tester);
    await tester.tap(find.text('License'));
    // Loading the assets needs real async.
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();
    expect(find.textContaining('License of the TwoTins client'), findsOneWidget);
  });

  test('parses blocks exactly, skipping Dart packages', () {
    final eq = '=' * 80, dash = '-' * 80;
    final file = 'Intro\n'
        '\n$eq\nRust: a 1.0\nDart: b 2.0\n$dash\n\nText A\n\n$eq\n\nMore A\n$dash\nEnd A\n'
        '\n$eq\nDart: c 3.0\n$dash\n\nText C\n'
        '\n$eq\nAndroid: g:d 4.0\niOS: E 5.0\n$dash\n\nText D\n';
    final entries = parseThirdPartyLicenses(file)
        .cast<LicenseEntryWithLineBreaks>()
        .toList();
    expect(entries.map((e) => e.packages), [
      ['a 1.0'],
      ['g:d 4.0', 'E 5.0'],
    ]);
    expect(entries.map((e) => e.text), [
      'Text A\n\n$eq\n\nMore A\n$dash\nEnd A',
      'Text D',
    ]);
  });

  testWidgets('registers the licenses for the license page', (tester) async {
    registerThirdPartyLicenses();
    addTearDown(LicenseRegistry.reset);
    final names = await tester.runAsync(() async => [
          await for (final e in LicenseRegistry.licenses) ...e.packages,
        ]);
    expect(names, contains(startsWith('libsignal-protocol ')));
  });

  test('every component of THIRD-PARTY-LICENSES.txt is parsed', () {
    final file = File(thirdPartyLicensesAsset).readAsStringSync();
    final entries = parseThirdPartyLicenses(file).toList();
    final names = {for (final e in entries) ...e.packages};
    // The names in the file, without the Dart packages Flutter adds itself.
    final listed = RegExp(r'^(?:Rust|Android|iOS|Bundled): (.+)$',
            multiLine: true)
        .allMatches(file)
        .map((m) => m[1]!)
        .toSet();
    expect(names, listed);
    expect(names, contains(startsWith('libsignal-protocol ')));
    expect(names, contains(startsWith('FMDB ')));
    expect(names, contains(startsWith('androidx.credentials:credentials ')));
    for (final e in entries) {
      expect(e.paragraphs, isNotEmpty, reason: e.packages.first);
      // No block swallowed the next one.
      expect((e as LicenseEntryWithLineBreaks).text,
          isNot(matches(RegExp(r'^(Rust|Dart|Android|iOS|Bundled): ', multiLine: true))),
          reason: e.packages.first);
    }
  });
}
