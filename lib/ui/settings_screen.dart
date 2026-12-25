import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../chat/chat_providers.dart';
import '../config.dart';
import '../l10n/strings.dart';
import 'about_screen.dart';
import 'blocked_users_screen.dart';
import 'delete_account_screen.dart';
import 'widgets.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = S.of(context);
    final readReceipts = ref.watch(readReceiptsProvider).value ?? true;
    final notificationsEnabled =
        ref.watch(notificationsEnabledProvider).value ?? true;
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsTitle)),
      body: ListView(
        children: [
          if (devPasskeyEnabled)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: DevPasskeyBanner(),
            ),
          if (!notificationsEnabled)
            ListTile(
              leading: Icon(
                Icons.notifications_off_outlined,
                color: Theme.of(context).colorScheme.error,
              ),
              title: Text(s.notificationsDisabledTitle),
              subtitle: Text(s.notificationsDisabledExplainer),
            ),
          SwitchListTile(
            title: Text(s.readReceiptsTitle),
            subtitle: Text(s.readReceiptsExplainer),
            value: readReceipts,
            onChanged: (value) async {
              final m = await ref.read(messengerProvider.future);
              await m?.setReadReceiptsEnabled(value);
            },
          ),
          ListTile(
            title: Text(s.blockedUsersTitle),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const BlockedUsersScreen(),
              ),
            ),
          ),
          ListTile(
            title: Text(s.aboutTitle),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const AboutScreen()),
            ),
          ),
          const Divider(),
          ListTile(
            title: Text(
              s.deleteAccountTitle,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            trailing: Icon(
              Icons.chevron_right,
              color: Theme.of(context).colorScheme.error,
            ),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const DeleteAccountScreen(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
