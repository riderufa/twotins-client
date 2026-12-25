import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../chat/messenger.dart';
import '../l10n/strings.dart';
import 'blocked_users_screen.dart';
import 'error_text.dart';
import 'report_screen.dart';

/// A contact: name, whether their key is verified, the safety number, and
/// block / report actions.
class ContactScreen extends ConsumerStatefulWidget {
  const ContactScreen({super.key, required this.peerUserId});
  final String peerUserId;

  @override
  ConsumerState<ContactScreen> createState() => _ContactScreenState();
}

class _ContactScreenState extends ConsumerState<ContactScreen> {
  bool _busy = false;

  Future<void> _toggleBlock(Contact contact, bool currentlyBlocked) async {
    if (_busy) return;
    if (!currentlyBlocked) {
      final ok = await confirmBlockUserDialog(context, contact.displayName);
      if (!ok || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      final m = await ref.read(messengerProvider.future);
      if (currentlyBlocked) {
        await m?.unblockUser(contact.userId);
      } else {
        await m?.blockUser(contact.userId);
      }
    } on Object catch (e) {
      if (mounted) {
        final msg = errorText(S.of(context), e);
        if (msg != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final convId = Conversation.directId(widget.peerUserId);
    final chat = ref.watch(conversationProvider(convId)).value;
    final contact = chat?.contact;
    final verified =
        contact != null && contact.isVerified && !contact.needsConfirmation;
    final isDeleted = contact?.isDeleted ?? false;
    final blockedIds = ref.watch(blockedUserIdsProvider);
    final isBlocked =
        (chat?.isBlocked ?? false) || blockedIds.contains(widget.peerUserId);
    final errorColor = Theme.of(context).colorScheme.error;

    return Scaffold(
      appBar: AppBar(title: Text(s.contactInfo)),
      body: contact == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: [
                ListTile(
                  leading: CircleAvatar(
                    child: Icon(
                      isDeleted
                          ? Icons.person_off_outlined
                          : isBlocked
                              ? Icons.block
                              : Icons.person,
                    ),
                  ),
                  title: Text(contact.displayName,
                      style: Theme.of(context).textTheme.titleLarge),
                  subtitle: isDeleted
                      ? Text(s.accountDeletedLabel)
                      : isBlocked
                          ? Text(s.blockedLabel)
                          : null,
                ),
                if (!isDeleted) ...[
                  ListTile(
                    leading: Icon(
                      verified ? Icons.verified_user : Icons.shield_outlined,
                      color: verified
                          ? Theme.of(context).colorScheme.primary
                          : null,
                    ),
                    title: Text(verified ? s.verified : s.notVerified),
                  ),
                  const Divider(),
                  ListTile(
                    leading: const Icon(Icons.qr_code_2),
                    title: Text(s.safetyNumber),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            SafetyNumberScreen(peerUserId: widget.peerUserId),
                      ),
                    ),
                  ),
                  const Divider(),
                  ListTile(
                    leading: Icon(
                      isBlocked ? Icons.lock_open_outlined : Icons.block,
                      color: isBlocked ? null : errorColor,
                    ),
                    title: Text(
                      isBlocked ? s.unblockUser : s.blockUser,
                      style: isBlocked ? null : TextStyle(color: errorColor),
                    ),
                    enabled: !_busy,
                    onTap: () => _toggleBlock(contact, isBlocked),
                  ),
                  ListTile(
                    leading: Icon(Icons.flag_outlined, color: errorColor),
                    title: Text(
                      s.report,
                      style: TextStyle(color: errorColor),
                    ),
                    enabled: !_busy,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ReportScreen(
                          targetUserId: contact.userId,
                          targetUserName: contact.displayName,
                          conversationId: convId,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

/// The safety number of one contact's key: 60 digits and a QR code, scanning
/// the contact's code, marking the key verified, and rejecting a pending key.
///
/// The code is always for one key: the pending one (a changed key, a
/// conflicting device, or a rejected key) if there is one, else the trusted
/// one ([Contact.shownKey]). Every action confirms exactly what is shown: if
/// the contact changed while the screen was open, nothing is confirmed, the
/// user is told and the screen shows the new state.
class SafetyNumberScreen extends ConsumerStatefulWidget {
  const SafetyNumberScreen({super.key, required this.peerUserId});
  final String peerUserId;

  @override
  ConsumerState<SafetyNumberScreen> createState() => _SafetyNumberScreenState();
}

class _SafetyNumberScreenState extends ConsumerState<SafetyNumberScreen> {
  /// The contact as the screen shows it (what an action confirms).
  Contact? _shown;
  SafetyNumber? _number;
  bool _busy = false;

  void _snack(String? text) {
    if (text == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// Takes [c] as the shown contact; tells the user when its keys changed
  /// while the screen was open.
  void _show(Contact c, Messenger? m) {
    final before = _shown;
    if (before != null && before.sameTrustState(c)) {
      _shown = c;
      return;
    }
    _shown = c;
    try {
      _number = m?.safetyNumber(c);
    } on Object {
      _number = null;
    }
    if (before != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _snack(S.of(context).safetyNumberChanged));
    }
  }

  /// Runs [f] for [seen]: the contact as shown when the user started the
  /// action (before any dialog or scan), never a state that arrived while a
  /// dialog was open, so a key the server swaps in meanwhile is not what the
  /// tap confirms.
  Future<void> _run(Contact? seen,
      Future<void> Function(Messenger m, Contact seen) f) async {
    if (seen == null || _busy) return;
    setState(() => _busy = true);
    try {
      final m = await ref.read(messengerProvider.future);
      if (m != null) await f(m, seen);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _scan() async {
    final seen = _shown;
    final text = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => const _SafetyScanScreen()));
    if (text == null) return;
    await _run(seen, (m, seen) async {
      final r = await m.verifyScanned(seen, text);
      if (!mounted) return;
      final s = S.of(context);
      switch (r) {
        case ScanResult.verified:
          _snack(s.safetyNumberMatch);
        case ScanResult.changed:
          _snack(s.safetyNumberChanged);
        case ScanResult.badCode:
          _snack(s.safetyNumberBadCode);
        case ScanResult.mismatch:
          await showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              icon: Icon(Icons.gpp_bad_outlined,
                  color: Theme.of(context).colorScheme.error),
              title: Text(s.safetyNumber),
              content: Text(s.safetyNumberMismatch),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(MaterialLocalizations.of(context).okButtonLabel),
                ),
              ],
            ),
          );
      }
    });
  }

  Future<bool> _ask(String title, String body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _markVerified() async {
    final s = S.of(context);
    final seen = _shown;
    if (seen == null) return;
    if (!await _ask(s.markVerifiedTitle, s.markVerifiedBody(seen.displayName),
        s.markVerified)) {
      return;
    }
    await _run(seen, (m, seen) async {
      final ok = await m.verifyContact(seen.userId, seen: seen);
      if (mounted) {
        _snack(ok ? S.of(context).verified : S.of(context).safetyNumberChanged);
      }
    });
  }

  Future<void> _reject() async {
    final s = S.of(context);
    final seen = _shown;
    if (seen == null) return;
    if (!await _ask(s.dontTrustTitle, s.dontTrustBody(seen.displayName),
        s.dontTrust)) {
      return;
    }
    await _run(seen, (m, seen) async {
      if (!await m.rejectKeyChange(seen.userId, seen: seen) && mounted) {
        _snack(S.of(context).safetyNumberChanged);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = ref.watch(messengerProvider).value;
    final contact = ref
        .watch(conversationProvider(Conversation.directId(widget.peerUserId)))
        .value
        ?.contact;
    if (contact != null) _show(contact, m);
    final c = _shown;
    final number = _number;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.safetyNumber)),
      body: c == null
          ? const Center(child: CircularProgressIndicator())
          : c.isDeleted
              ? Center(child: Text(s.accountDeletedLabel))
              : number == null
                  ? Center(child: Text(s.noSafetyNumber))
                  : ListView(
                  padding: const EdgeInsets.all(24),
                  children: [
                    if (c.pendingKey != null)
                      Card(
                        color: theme.colorScheme.errorContainer,
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(
                            c.deviceConflict || c.keyChanged
                                ? s.safetyNumberPending
                                : s.safetyNumberRejected,
                            style: TextStyle(
                                color: theme.colorScheme.onErrorContainer),
                          ),
                        ),
                      ),
                    const SizedBox(height: 8),
                    Center(
                      child: Container(
                        color: Colors.white,
                        padding: const EdgeInsets.all(8),
                        child: QrImageView(
                            data: SafetyCode.encode(number.scannable),
                            size: 220),
                      ),
                    ),
                    const SizedBox(height: 16),
                    SelectionArea(
                      child: Wrap(
                        key: const ValueKey('safety-digits'),
                        alignment: WrapAlignment.center,
                        spacing: 16,
                        runSpacing: 8,
                        children: [
                          for (final g in SafetyCode.groups(number.digits))
                            Text(g,
                                style: theme.textTheme.titleLarge?.copyWith(
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                    letterSpacing: 2)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(s.safetyNumberExplainer(c.displayName),
                        style: theme.textTheme.bodyMedium),
                    const SizedBox(height: 16),
                    Row(children: [
                      Icon(
                          c.isVerified && !c.needsConfirmation
                              ? Icons.verified_user
                              : Icons.shield_outlined,
                          color: c.isVerified && !c.needsConfirmation
                              ? theme.colorScheme.primary
                              : null),
                      const SizedBox(width: 8),
                      Text(c.isVerified && !c.needsConfirmation
                          ? s.verified
                          : s.notVerified),
                    ]),
                    const SizedBox(height: 24),
                    FilledButton.icon(
                      onPressed: _busy ? null : _scan,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: Text(s.scanTheirCode),
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _markVerified,
                      icon: const Icon(Icons.verified_user_outlined),
                      label: Text(s.markVerified),
                    ),
                    if (c.deviceConflict || c.keyChanged) ...[
                      const SizedBox(height: 8),
                      TextButton.icon(
                        onPressed: _busy ? null : _reject,
                        icon: const Icon(Icons.block),
                        label: Text(s.dontTrust),
                      ),
                    ],
                  ],
                ),
    );
  }
}

class _SafetyScanScreen extends StatefulWidget {
  const _SafetyScanScreen();

  @override
  State<_SafetyScanScreen> createState() => _SafetyScanScreenState();
}

class _SafetyScanScreenState extends State<_SafetyScanScreen> {
  bool _done = false;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.scanTheirCode)),
      body: MobileScanner(
        onDetect: (capture) {
          if (_done) return;
          for (final b in capture.barcodes) {
            final v = b.rawValue;
            if (v != null && SafetyCode.decode(v) != null) {
              _done = true;
              unawaited(HapticFeedback.selectionClick());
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
