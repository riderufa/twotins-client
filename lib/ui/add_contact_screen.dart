import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../chat/chat_providers.dart';
import '../chat/messenger.dart';
import '../l10n/strings.dart';
import 'error_text.dart';
import 'widgets.dart';

/// Shows this user's invite (QR + share) and redeems someone else's
/// (scan or paste). Pops with the new contact.
class AddContactScreen extends ConsumerStatefulWidget {
  const AddContactScreen({super.key});

  @override
  ConsumerState<AddContactScreen> createState() => _AddContactScreenState();
}

class _AddContactScreenState extends ConsumerState<AddContactScreen> {
  final _code = TextEditingController();
  Invite? _invite;
  bool _creating = false;
  bool _redeeming = false;
  String? _inviteError;
  String? _redeemError;

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    setState(() {
      _creating = true;
      _inviteError = null;
    });
    try {
      final m = await ref.read(messengerProvider.future);
      final invite = await m!.createInvite();
      if (mounted) setState(() => _invite = invite);
    } on Object catch (e) {
      if (mounted) setState(() => _inviteError = errorText(S.of(context), e));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _share() async {
    final invite = _invite;
    if (invite == null) return;
    await SharePlus.instance.share(
        ShareParams(text: S.of(context).shareInviteText(invite.code)));
  }

  Future<void> _redeem(String text) async {
    final s = S.of(context);
    final token = InviteCode.parse(text);
    if (token == null) {
      setState(() => _redeemError = s.errInviteInvalid);
      return;
    }
    setState(() {
      _redeeming = true;
      _redeemError = null;
    });
    try {
      final m = await ref.read(messengerProvider.future);
      final contact = await m!.redeemInvite(token);
      if (mounted) Navigator.of(context).pop(contact);
    } on Object catch (e) {
      if (mounted) setState(() => _redeemError = errorText(s, e));
    } finally {
      if (mounted) setState(() => _redeeming = false);
    }
  }

  Future<void> _scan() async {
    final text = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _ScanScreen()),
    );
    if (text != null && mounted) await _redeem(text);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final textTheme = Theme.of(context).textTheme;
    final invite = _invite;
    return AuthScaffold(
      title: s.addContact,
      onBack: () => Navigator.of(context).pop(),
      children: [
        Text(s.yourInvite, style: textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(s.inviteExplainer),
        const SizedBox(height: 16),
        if (invite == null)
          BusyButton(label: s.createInvite, busy: _creating, onPressed: _create)
        else ...[
          Center(
            child: Container(
              color: Colors.white,
              padding: const EdgeInsets.all(12),
              child: QrImageView(data: invite.code, size: 220),
            ),
          ),
          const SizedBox(height: 12),
          SelectableText(invite.code, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _share,
            icon: const Icon(Icons.share),
            label: Text(s.shareInvite),
          ),
        ],
        if (_inviteError != null) ErrorBanner(_inviteError!),
        const SizedBox(height: 32),
        const Divider(),
        const SizedBox(height: 16),
        Text(s.haveInvite, style: textTheme.titleMedium),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: _redeeming ? null : _scan,
          icon: const Icon(Icons.qr_code_scanner),
          label: Text(s.scanQr),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _code,
          autocorrect: false,
          minLines: 1,
          maxLines: 3,
          decoration: InputDecoration(
            labelText: s.pasteInvite,
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        BusyButton(
          label: s.add,
          busy: _redeeming,
          onPressed: () => _redeem(_code.text),
        ),
        if (_redeemError != null) ErrorBanner(_redeemError!),
      ],
    );
  }
}

class _ScanScreen extends StatefulWidget {
  const _ScanScreen();

  @override
  State<_ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<_ScanScreen> {
  bool _done = false;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.scanQr)),
      body: MobileScanner(
        onDetect: (capture) {
          if (_done) return;
          for (final b in capture.barcodes) {
            final v = b.rawValue;
            if (v != null && InviteCode.parse(v) != null) {
              _done = true;
              Navigator.of(context).pop(v);
              return;
            }
          }
        },
        errorBuilder: (context, error) => Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Text(s.errCamera, textAlign: TextAlign.center),
          ),
        ),
      ),
    );
  }
}
