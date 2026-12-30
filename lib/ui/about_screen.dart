import 'package:flutter/foundation.dart'
    show LicenseEntry, LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../l10n/strings.dart';
import 'external_links.dart';

/// Repository with the source code of every published build.
const sourceRepository = 'https://github.com/riderufa/twotins-client';

/// Files of the repository root that are also bundled as assets (pubspec.yaml).
const licenseAsset = 'LICENSE';
const licenseExceptionAsset = 'LICENSE-EXCEPTION.md';
const thirdPartyLicensesAsset = 'THIRD-PARTY-LICENSES.txt';

final packageInfoProvider =
    FutureProvider<PackageInfo>((_) => PackageInfo.fromPlatform());

/// The source code of exactly this build: the tag `v<version>+<build>` that
/// every published build must have (BUILDING.md).
String sourceUrl(PackageInfo info) =>
    '$sourceRepository/tree/v${info.version}%2B${info.buildNumber}';

/// The license notices the AGPL asks an interactive app to show: copyright,
/// no warranty, the license and where to get the source code.
class AboutScreen extends ConsumerWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = S.of(context);
    final info = ref.watch(packageInfoProvider).value;
    // Null while loading and if the platform does not report it.
    final version =
        info == null ? null : '${info.version} (${info.buildNumber})';
    final source = info == null ? sourceRepository : sourceUrl(info);
    final privacyUrl = privacyPolicyUri(s);
    final supportUrl = supportUri(s);
    return Scaffold(
      appBar: AppBar(title: Text(s.aboutTitle)),
      body: ListView(
        children: [
          ListTile(
            title: Text(s.appName),
            subtitle: version == null ? null : Text(s.aboutVersion(version)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              '© 2026 Garri Gilmanov\n\n${s.aboutLicenseNotice}',
            ),
          ),
          ListTile(
            leading: const Icon(Icons.code),
            title: Text(
                info == null ? s.aboutSourceRepository : s.aboutSourceCode),
            subtitle: Text(source),
            trailing: const Icon(Icons.copy),
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: source));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(s.aboutLinkCopied)),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.gavel_outlined),
            title: Text(s.aboutLicense),
            subtitle: const Text('GNU AGPL v3'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const AppLicenseScreen()),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.library_books_outlined),
            title: Text(s.aboutThirdParty),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => showLicensePage(
              context: context,
              applicationName: s.appName,
              applicationVersion: version,
            ),
          ),
          ListTile(
            leading: const Icon(Icons.privacy_tip_outlined),
            title: Text(s.privacyPolicy),
            subtitle: Text(privacyUrl.toString()),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => openExternalUrl(context, ref, privacyUrl),
          ),
          ListTile(
            leading: const Icon(Icons.help_outline),
            title: Text(s.support),
            subtitle: Text(supportUrl.toString()),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => openExternalUrl(context, ref, supportUrl),
          ),
        ],
      ),
    );
  }
}

/// The app's own license: the app store permission, then the AGPL.
class AppLicenseScreen extends StatefulWidget {
  const AppLicenseScreen({super.key});

  @override
  State<AppLicenseScreen> createState() => _AppLicenseScreenState();
}

class _AppLicenseScreenState extends State<AppLicenseScreen> {
  /// Paragraphs, so that the list builds only the visible ones.
  late final Future<List<String>> _paragraphs = () async {
    final exception = await rootBundle.loadString(licenseExceptionAsset);
    final license = await rootBundle.loadString(licenseAsset);
    return [
      ...exception.trim().split('\n\n'),
      ...license.trim().split('\n\n'),
    ];
  }();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(S.of(context).aboutLicense)),
      body: FutureBuilder(
        future: _paragraphs,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return const Center(child: SelectableText('$sourceRepository/blob/main/$licenseAsset'));
          }
          final paragraphs = snapshot.data ?? const <String>[];
          return SelectionArea(
            child: ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: paragraphs.length,
              itemBuilder: (_, i) => Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(paragraphs[i]),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Adds the licenses Flutter does not know about (Rust crates, native Android
/// and iOS libraries) to [showLicensePage]. Dart packages are already there.
void registerThirdPartyLicenses() {
  LicenseRegistry.addLicense(() async* {
    final text = await rootBundle.loadString(thirdPartyLicensesAsset);
    yield* Stream.fromIterable(parseThirdPartyLicenses(text));
  });
}

/// Parses the output of tool/gen_notices.dart: a line of `=`, one line
/// `<kind>: <component>` per user of the text, a line of `-`, the text.
Iterable<LicenseEntry> parseThirdPartyLicenses(String file) sync* {
  final header = RegExp(
    r'^={80}\n((?:(?:Rust|Dart|Android|iOS|Bundled): .+\n)+)-{80}\n',
    multiLine: true,
  );
  final blocks = header.allMatches(file).toList();
  for (var i = 0; i < blocks.length; i++) {
    final names = [
      for (final line in blocks[i][1]!.trim().split('\n'))
        if (!line.startsWith('Dart: ')) line.substring(line.indexOf(' ') + 1),
    ];
    if (names.isEmpty) continue;
    final end = i + 1 < blocks.length ? blocks[i + 1].start : file.length;
    yield LicenseEntryWithLineBreaks(
      names,
      file.substring(blocks[i].end, end).trim(),
    );
  }
}
