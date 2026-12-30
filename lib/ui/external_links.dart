import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/strings.dart';

/// Public website origin for legal and support pages.
const siteOrigin = 'https://twotins.app';

/// Privacy policy URL for the current app language.
Uri privacyPolicyUri(S s) =>
    Uri.parse('$siteOrigin${s.webLocalePrefix}/privacy');

/// Support page URL for the current app language.
Uri supportUri(S s) => Uri.parse('$siteOrigin${s.webLocalePrefix}/support');

/// Opens a URL in the external browser. Overridden in tests.
final externalUrlLauncherProvider = Provider<Future<bool> Function(Uri)>(
  (_) => (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
);

/// Opens [url] in the external browser; if launching fails, copies the link
/// and shows a snackbar.
Future<void> openExternalUrl(
  BuildContext context,
  WidgetRef ref,
  Uri url,
) async {
  final s = S.of(context);
  var launched = false;
  try {
    launched = await ref.read(externalUrlLauncherProvider)(url);
  } on Object {
    launched = false;
  }
  if (launched || !context.mounted) return;
  await Clipboard.setData(ClipboardData(text: url.toString()));
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(s.aboutLinkCopied)),
  );
}
