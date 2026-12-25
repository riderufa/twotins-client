import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../auth/auth_controller.dart';
import '../l10n/strings.dart';
import 'delete_account_screen.dart';
import 'error_text.dart';
import 'widgets.dart';

/// Registering this phone's keys after sign-up or sign-in.
class DeviceSetupScreen extends ConsumerWidget {
  const DeviceSetupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(authProvider);
    final auth = ref.read(authProvider.notifier);
    final s = S.of(context);
    final error = st.error == null ? null : errorText(s, st.error!);
    return AuthScaffold(
      children: [
        if (st.busy) ...[
          const Center(child: CircularProgressIndicator()),
          const SizedBox(height: 24),
          Text(s.deviceSetupProgress, textAlign: TextAlign.center),
        ] else ...[
          Text(s.deviceSetupFailed,
              style: Theme.of(context).textTheme.titleLarge),
          if (error != null) ErrorBanner(error),
          const SizedBox(height: 24),
          BusyButton(label: s.retry, onPressed: auth.retryDeviceSetup),
          const SizedBox(height: 8),
          TextButton(onPressed: auth.signOut, child: Text(s.signOut)),
        ],
      ],
    );
  }
}

/// The account already has an active phone. Replacing it is explicit:
/// one device per account, history is not transferred.
class DeviceConflictScreen extends ConsumerWidget {
  const DeviceConflictScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(authProvider);
    final auth = ref.read(authProvider.notifier);
    final s = S.of(context);
    final error = st.error == null ? null : errorText(s, st.error!);
    final text = Theme.of(context).textTheme;
    return AuthScaffold(
      children: [
        Icon(Icons.phonelink_lock,
            size: 48, color: Theme.of(context).colorScheme.primary),
        const SizedBox(height: 16),
        Text(s.conflictTitle, style: text.titleLarge),
        const SizedBox(height: 16),
        Text(s.conflictIntro),
        const SizedBox(height: 8),
        _Bullet(s.conflictOldPhoneSignedOut),
        _Bullet(s.conflictHistoryStays),
        _Bullet(s.conflictUndeliveredLost),
        _Bullet(s.conflictKeyChanged),
        if (error != null) ErrorBanner(error),
        const SizedBox(height: 24),
        BusyButton(
          label: s.conflictConfirm,
          busy: st.busy,
          onPressed: auth.replaceDevice,
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: st.busy ? null : auth.signOut,
          child: Text(s.conflictCancel),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: st.busy
              ? null
              : () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const DeleteAccountScreen(),
                    ),
                  ),
          child: Text(
            s.deleteAccountTitle,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      ],
    );
  }
}

class _Bullet extends StatelessWidget {
  const _Bullet(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 8, top: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [const Text('•  '), Expanded(child: Text(text))],
        ),
      );
}
