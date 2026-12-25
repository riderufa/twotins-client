import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../chat/messenger.dart';
import '../l10n/strings.dart';
import 'blocked_users_screen.dart';
import 'error_text.dart';
import 'widgets.dart';

/// Limits text input to [maxRunes] Unicode code points without splitting
/// surrogate pairs or grapheme clusters.
class UnicodeLengthLimitingFormatter extends TextInputFormatter {
  const UnicodeLengthLimitingFormatter(this.maxRunes);
  final int maxRunes;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (newValue.text.runes.length <= maxRunes) return newValue;
    final truncated = truncateUnicode(newValue.text, maxRunes).text;
    final offset = newValue.selection.extentOffset.clamp(0, truncated.length);
    return TextEditingValue(
      text: truncated,
      selection: TextSelection.collapsed(offset: offset),
    );
  }
}

enum _ReportStep { compose, preview, sent }

/// Abuse report flow: select reason, optional comment, optional messages
/// (up to 10), review the exact payload in a preview, and submit idempotently.
///
/// Report contents are kept only in ephemeral widget state and are never logged
/// or stored in the local database.
class ReportScreen extends ConsumerStatefulWidget {
  const ReportScreen({
    super.key,
    this.targetUserId,
    this.targetUserName,
    this.targetGroupId,
    this.targetGroupName,
    this.conversationId,
    this.initialMessage,
  }) : assert(targetUserId != null || targetGroupId != null);

  final String? targetUserId;
  final String? targetUserName;
  final String? targetGroupId;
  final String? targetGroupName;
  final String? conversationId;
  final ChatMessage? initialMessage;

  @override
  ConsumerState<ReportScreen> createState() => _ReportScreenState();
}

class _ReportScreenState extends ConsumerState<ReportScreen> {
  final _comment = TextEditingController();
  ReportReason _reason = ReportReason.spam;
  _ReportStep _step = _ReportStep.compose;

  /// Available reportable messages loaded from [widget.conversationId].
  List<ChatMessage> _available = const [];
  Map<String, String> _senderNames = const {};
  bool _loadingMessages = false;

  /// Selected message IDs in selection order.
  final List<String> _selectedIds = [];
  final Map<String, ChatMessage> _messagesById = {};

  /// Cached submission for idempotent retry: reused as long as the canonical
  /// content is unchanged; replaced with a fresh `client_report_id` on edits.
  ReportSubmission? _submission;
  bool _submitting = false;
  bool _blocking = false;
  bool _blockedAfterReport = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialMessage;
    if (initial != null &&
        !initial.outgoing &&
        initial.status == MessageStatus.received &&
        initial.body.isNotEmpty &&
        isValidReportMessageId(initial.id)) {
      final senderId = initial.senderUserId ?? widget.targetUserId;
      if (senderId != null) {
        _messagesById[initial.id] = initial;
        _selectedIds.add(initial.id);
      }
    }
    _loadMessages();
  }

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  Future<void> _loadMessages() async {
    final convId = widget.conversationId;
    if (convId == null) return;
    setState(() => _loadingMessages = true);
    try {
      final m = await ref.read(messengerProvider.future);
      if (m == null || !mounted) return;
      final list = (await m.repo.reportableMessages(
        convId,
        senderUserId: widget.targetUserId,
      ))
          .where((msg) => isValidReportMessageId(msg.id))
          .toList();
      final names = <String, String>{};
      if (widget.targetUserId != null &&
          (widget.targetUserName?.isNotEmpty ?? false)) {
        names[widget.targetUserId!] = widget.targetUserName!;
      }
      if (widget.targetGroupId != null) {
        for (final member in await m.repo.groupMembers(widget.targetGroupId!)) {
          if (member.displayName.isNotEmpty) {
            names[member.userId] = member.displayName;
          }
        }
      }
      for (final c in await m.repo.contacts()) {
        if (c.displayName.isNotEmpty) {
          names.putIfAbsent(c.userId, () => c.displayName);
        }
      }
      if (!mounted) return;
      setState(() {
        _available = list;
        _senderNames = names;
        for (final msg in list) {
          _messagesById[msg.id] = msg;
        }
      });
    } finally {
      if (mounted) setState(() => _loadingMessages = false);
    }
  }

  String _reasonLabel(S s, ReportReason r) => switch (r) {
        ReportReason.spam => s.reportReasonSpam,
        ReportReason.harassment => s.reportReasonHarassment,
        ReportReason.violence => s.reportReasonViolence,
        ReportReason.sexualContent => s.reportReasonSexualContent,
        ReportReason.childSafety => s.reportReasonChildSafety,
        ReportReason.otherIllegal => s.reportReasonOtherIllegal,
        ReportReason.other => s.reportReasonOther,
      };

  String _nameForSender(S s, String senderUserId) {
    final name = _senderNames[senderUserId];
    if (name != null && name.isNotEmpty) return name;
    if (senderUserId == widget.targetUserId &&
        (widget.targetUserName?.isNotEmpty ?? false)) {
      return widget.targetUserName!;
    }
    return s.unknownMember;
  }

  ReportSubmission _buildSubmission(S s) {
    final items = <ReportMessageItem>[];
    for (final id in _selectedIds) {
      final msg = _messagesById[id];
      if (msg == null) continue;
      final senderId = msg.senderUserId ?? widget.targetUserId;
      if (senderId == null) continue;
      items.add(ReportMessageItem.fromChatMessage(
        msg,
        senderUserId: senderId,
        senderName: _nameForSender(s, senderId),
      ));
    }
    final next = ReportSubmission.create(
      targetUserId: widget.targetUserId,
      targetGroupId: widget.targetGroupId,
      reason: _reason,
      comment: _comment.text,
      messages: items,
      previous: _submission,
    );
    _submission = next;
    return next;
  }

  void _openPreview() {
    final s = S.of(context);
    _buildSubmission(s);
    setState(() {
      _error = null;
      _step = _ReportStep.preview;
    });
  }

  void _backToCompose() {
    if (_submitting) return;
    setState(() {
      _error = null;
      _step = _ReportStep.compose;
    });
  }

  String _reportErrorText(S s, Object e) {
    if (e is ApiException && e.code == 'rate_limited') {
      return s.errReportRateLimited;
    }
    return errorText(s, e) ?? s.errUnknown;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final s = S.of(context);
    final submission = _buildSubmission(s);
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final m = await ref.read(messengerProvider.future);
      if (m == null) return;
      await m.submitReport(submission);
      if (!mounted) return;
      setState(() => _step = _ReportStep.sent);
    } on Object catch (e) {
      if (mounted) {
        setState(() => _error = _reportErrorText(S.of(context), e));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _blockTarget() async {
    final targetId = widget.targetUserId;
    if (targetId == null || _blocking) return;
    final s = S.of(context);
    final name = (widget.targetUserName?.isNotEmpty ?? false)
        ? widget.targetUserName!
        : s.unknownMember;
    if (!await confirmBlockUserDialog(context, name)) return;
    if (!mounted) return;
    setState(() {
      _blocking = true;
      _error = null;
    });
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.blockUser(targetId);
      if (mounted) setState(() => _blockedAfterReport = true);
    } on Object catch (e) {
      if (mounted) {
        setState(() => _error = errorText(S.of(context), e));
      }
    } finally {
      if (mounted) setState(() => _blocking = false);
    }
  }

  Future<void> _pickMessages() async {
    final s = S.of(context);
    final initial = List<String>.from(_selectedIds);
    final picked = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _MessagePickerSheet(
        messages: _available,
        initialSelected: initial,
        nameForSender: (uid) => _nameForSender(s, uid),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _selectedIds
        ..clear()
        ..addAll(picked);
    });
  }

  String _screenTitle(S s) {
    if (_step == _ReportStep.preview) return s.reportPreviewTitle;
    if (_step == _ReportStep.sent) return s.reportSentTitle;
    if (widget.initialMessage != null) return s.reportMessageTitle;
    if (widget.targetUserId != null) return s.reportUserTitle;
    return s.reportGroupTitle;
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final blockedIds = ref.watch(blockedUserIdsProvider);
    final isTargetBlocked = widget.targetUserId != null &&
        (_blockedAfterReport || blockedIds.contains(widget.targetUserId));

    return PopScope(
      canPop: !_submitting && _step != _ReportStep.preview,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _step == _ReportStep.preview && !_submitting) {
          _backToCompose();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_screenTitle(s)),
          leading: _step == _ReportStep.preview
              ? IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: _submitting ? null : _backToCompose,
                )
              : null,
        ),
        body: switch (_step) {
          _ReportStep.compose => _buildCompose(context, s),
          _ReportStep.preview => _buildPreview(context, s),
          _ReportStep.sent => _buildSent(context, s, isTargetBlocked),
        },
      ),
    );
  }

  Widget _buildCompose(BuildContext context, S s) {
    final theme = Theme.of(context);
    final commentRunes = _comment.text.runes.length;
    return ListView(
      key: const ValueKey('report-compose'),
      padding: const EdgeInsets.all(16),
      children: [
        Text(s.reportReasonTitle, style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        RadioGroup<ReportReason>(
          groupValue: _reason,
          onChanged: (v) {
            if (v != null) setState(() => _reason = v);
          },
          child: Column(
            children: [
              for (final r in ReportReason.values)
                RadioListTile<ReportReason>(
                  value: r,
                  title: Text(_reasonLabel(s, r)),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _comment,
          minLines: 2,
          maxLines: 5,
          inputFormatters: const [
            UnicodeLengthLimitingFormatter(maxReportCommentChars),
          ],
          decoration: InputDecoration(
            labelText: s.reportCommentLabel,
            hintText: s.reportCommentHint,
            border: const OutlineInputBorder(),
            counterText: '$commentRunes / $maxReportCommentChars',
          ),
          onChanged: (_) => setState(() {}),
        ),
        if (widget.conversationId != null) ...[
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(s.reportMessagesTitle,
                        style: theme.textTheme.titleSmall),
                    Text(
                      s.reportMessagesSelectedCount(
                          _selectedIds.length, maxReportMessages),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              OutlinedButton(
                onPressed: _loadingMessages || _available.isEmpty
                    ? null
                    : _pickMessages,
                child: Text(s.reportAddMessages),
              ),
            ],
          ),
          if (!_loadingMessages && _available.isEmpty && _selectedIds.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                s.reportNoMessagesAvailable,
                style: theme.textTheme.bodySmall,
              ),
            ),
          for (final id in _selectedIds)
            if (_messagesById[id] case final msg?)
              Card(
                margin: const EdgeInsets.only(top: 8),
                child: ListTile(
                  title: Text(
                    msg.body,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${_nameForSender(s, msg.senderUserId ?? widget.targetUserId ?? '')} · '
                    '${_formatTimestamp(context, msg.sentAt)}',
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => setState(() => _selectedIds.remove(id)),
                  ),
                ),
              ),
        ],
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            s.reportDisclosure,
            style: theme.textTheme.bodySmall,
          ),
        ),
        const SizedBox(height: 20),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(52),
          ),
          onPressed: _openPreview,
          child: Text(s.reportPreviewAction),
        ),
      ],
    );
  }

  Widget _buildPreview(BuildContext context, S s) {
    final theme = Theme.of(context);
    final submission = _submission ?? _buildSubmission(s);
    final targetUserDisplay = widget.targetUserId == null
        ? null
        : ((widget.targetUserName?.isNotEmpty ?? false)
            ? widget.targetUserName!
            : s.unknownMember);
    final targetGroupDisplay = widget.targetGroupId == null
        ? null
        : ((widget.targetGroupName?.isNotEmpty ?? false)
            ? widget.targetGroupName!
            : s.groupNameDefault);

    return ListView(
      key: const ValueKey('report-preview'),
      padding: const EdgeInsets.all(16),
      children: [
        if (targetUserDisplay != null)
          _PreviewRow(
            label: s.reportPreviewTarget,
            value: targetUserDisplay,
          ),
        if (targetGroupDisplay != null)
          _PreviewRow(
            label: s.reportPreviewGroup,
            value: targetGroupDisplay,
          ),
        _PreviewRow(
          label: s.reportPreviewReason,
          value: _reasonLabel(s, submission.reason),
        ),
        if (submission.comment.isNotEmpty)
          _PreviewRow(
            label: s.reportPreviewComment,
            value: submission.comment,
          ),
        const SizedBox(height: 12),
        Text(s.reportPreviewMessages, style: theme.textTheme.titleSmall),
        const SizedBox(height: 6),
        if (submission.messages.isEmpty)
          Text(s.reportPreviewNoMessages, style: theme.textTheme.bodyMedium)
        else
          for (final msg in submission.messages)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${msg.senderName} · ${_formatTimestamp(context, msg.sentAt)}',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(msg.text),
                    if (msg.truncated) ...[
                      const SizedBox(height: 4),
                      Text(
                        s.reportMessageTruncated,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            s.reportDisclosure,
            style: theme.textTheme.bodySmall,
          ),
        ),
        if (_error != null) ErrorBanner(_error!),
        const SizedBox(height: 20),
        BusyButton(
          label: s.reportSubmitAction,
          busy: _submitting,
          onPressed: _submit,
        ),
        const SizedBox(height: 8),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
          ),
          onPressed: _submitting ? null : _backToCompose,
          child: Text(s.reportEditAction),
        ),
      ],
    );
  }

  Widget _buildSent(BuildContext context, S s, bool isTargetBlocked) {
    final theme = Theme.of(context);
    final targetName = (widget.targetUserName?.isNotEmpty ?? false)
        ? widget.targetUserName!
        : s.unknownMember;
    return ListView(
      key: const ValueKey('report-sent'),
      padding: const EdgeInsets.all(24),
      children: [
        Icon(
          Icons.check_circle_outline,
          size: 56,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Text(
          s.reportSentTitle,
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineSmall,
        ),
        const SizedBox(height: 8),
        Text(
          s.reportSentBody,
          textAlign: TextAlign.center,
        ),
        if (_error != null) ErrorBanner(_error!),
        if (widget.targetUserId != null && _blockedAfterReport) ...[
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.block, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 6),
              Text(s.blockedLabel, style: theme.textTheme.bodyMedium),
            ],
          ),
        ] else if (widget.targetUserId != null && !isTargetBlocked) ...[
          const SizedBox(height: 24),
          Text(
            s.reportOfferBlock(targetName),
            textAlign: TextAlign.center,
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
              foregroundColor: theme.colorScheme.error,
            ),
            onPressed: _blocking ? null : _blockTarget,
            icon: const Icon(Icons.block),
            label: Text(s.blockUser),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(52),
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.done),
        ),
      ],
    );
  }
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.labelMedium),
          const SizedBox(height: 2),
          Text(value, style: theme.textTheme.bodyLarge),
        ],
      ),
    );
  }
}

class _MessagePickerSheet extends StatefulWidget {
  const _MessagePickerSheet({
    required this.messages,
    required this.initialSelected,
    required this.nameForSender,
  });

  final List<ChatMessage> messages;
  final List<String> initialSelected;
  final String Function(String senderUserId) nameForSender;

  @override
  State<_MessagePickerSheet> createState() => _MessagePickerSheetState();
}

class _MessagePickerSheetState extends State<_MessagePickerSheet> {
  late final List<String> _selected = List<String>.from(widget.initialSelected);

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final atLimit = _selected.length >= maxReportMessages;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.75,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.reportAddMessages,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(
                          atLimit
                              ? s.reportMessagesLimitReached
                              : s.reportMessagesSelectedCount(
                                  _selected.length, maxReportMessages),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(_selected),
                    child: Text(s.done),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView.builder(
                itemCount: widget.messages.length,
                itemBuilder: (context, i) {
                  final msg = widget.messages[i];
                  final checked = _selected.contains(msg.id);
                  final senderId = msg.senderUserId ?? '';
                  return CheckboxListTile(
                    value: checked,
                    onChanged: !checked && atLimit
                        ? null
                        : (v) => setState(() {
                              if (v == true) {
                                _selected.add(msg.id);
                              } else {
                                _selected.remove(msg.id);
                              }
                            }),
                    title: Text(
                      msg.body,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${widget.nameForSender(senderId)} · '
                      '${_formatTimestamp(context, msg.sentAt)}',
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _formatTimestamp(BuildContext context, DateTime dt) {
  final loc = MaterialLocalizations.of(context);
  final local = dt.toLocal();
  final date = loc.formatShortMonthDay(local);
  final time = loc.formatTimeOfDay(TimeOfDay.fromDateTime(local));
  return '$date, $time';
}
