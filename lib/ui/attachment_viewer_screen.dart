import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../chat/attachments/image_safety.dart';
import '../chat/attachments/open_policy.dart';
import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../chat/messenger.dart';
import '../l10n/strings.dart';
import 'error_text.dart';

/// Full-screen viewer for a locally available image or video attachment.
///
/// Plaintext exists only in the ephemeral preview cache while this screen is
/// open and is deleted in [dispose].
class AttachmentViewerScreen extends ConsumerStatefulWidget {
  const AttachmentViewerScreen({super.key, required this.attachment});
  final AttachmentRecord attachment;

  @override
  ConsumerState<AttachmentViewerScreen> createState() =>
      _AttachmentViewerScreenState();
}

class _AttachmentViewerScreenState
    extends ConsumerState<AttachmentViewerScreen> {
  Messenger? _messenger;
  File? _previewFile;
  VideoPlayerController? _video;
  ImageDimensionCheck? _imageCheck;
  String? _error;
  bool _loading = true;
  bool _decodeFailed = false;
  bool _exportedExternally = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final m = await ref.read(messengerProvider.future);
      _messenger = m;
      if (m == null) {
        if (mounted) setState(() => _loading = false);
        return;
      }
      final file = await m.decryptAttachmentToPreview(
        widget.attachment.messageId,
        useSanitizedName: true,
      );
      if (!mounted) {
        await m.deletePreviewFile(file.path);
        return;
      }
      if (widget.attachment.kind == AttachmentKind.video) {
        final ctrl = VideoPlayerController.file(file);
        try {
          await ctrl.initialize();
          if (!mounted) {
            await ctrl.dispose();
            await m.deletePreviewFile(file.path);
            return;
          }
          _previewFile = file;
          _video = ctrl;
          await ctrl.play();
        } on Object {
          await ctrl.dispose();
          if (!mounted) {
            await m.deletePreviewFile(file.path);
            return;
          }
          _previewFile = file;
          _decodeFailed = true;
        }
      } else {
        // Inspect header dimensions BEFORE decoding pixels to block
        // decompression bombs (e.g. 2048x60000 PNGs).
        final check = await ImageSafety.inspect(file.path);
        if (!mounted) {
          await m.deletePreviewFile(file.path);
          return;
        }
        _previewFile = file;
        _imageCheck = check;
        if (!check.safe) {
          _decodeFailed = true;
        }
      }
      if (mounted) setState(() => _loading = false);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _error =
              errorText(S.of(context), e) ?? S.of(context).attachmentOpenFailed;
          _loading = false;
        });
      }
    }
  }

  @override
  void dispose() {
    final m = _messenger ?? ref.read(messengerProvider).value;
    final v = _video;
    _video = null;
    final path = _previewFile?.path;
    _previewFile = null;
    // If the user handed this preview file to an external app via Share or
    // Open-in, keep it until next cold start (or 24 h TTL) so Android targets
    // can finish reading it after share() returns.
    final shouldDeleteNow = !_exportedExternally;
    unawaited(() async {
      await v?.dispose();
      if (shouldDeleteNow && path != null) {
        await m?.deletePreviewFile(path);
      }
    }());
    super.dispose();
  }

  Future<void> _export() async {
    final file = _previewFile;
    if (file == null) return;
    _exportedExternally = true;
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, name: widget.attachment.displayName)],
      ),
    );
  }

  Future<void> _openIn() async {
    final file = _previewFile;
    if (file == null) return;
    final mime = AttachmentOpenPolicy.safeOpenMime(widget.attachment.displayName);
    if (mime == null) {
      await _export();
      return;
    }
    _exportedExternally = true;
    await OpenFilex.open(file.path, type: mime);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final att = widget.attachment;
    return Scaffold(
      appBar: AppBar(
        title: Text(att.displayName, overflow: TextOverflow.ellipsis),
        actions: [
          if (_previewFile != null) ...[
            if (AttachmentOpenPolicy.canOpenExternally(att.displayName))
              IconButton(
                tooltip: s.attachmentOpenIn,
                icon: const Icon(Icons.open_in_new),
                onPressed: _openIn,
              ),
            IconButton(
              tooltip: s.attachmentShareExport,
              icon: const Icon(Icons.share_outlined),
              onPressed: _export,
            ),
          ],
        ],
      ),
      body: Center(
        child: _loading
            ? const CircularProgressIndicator()
            : _error != null
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(_error!, textAlign: TextAlign.center),
                  )
                : _decodeFailed || _previewFile == null
                    ? _DecodeFallback(
                        onExport: _export,
                        onOpenIn: AttachmentOpenPolicy.canOpenExternally(
                                att.displayName)
                            ? _openIn
                            : null,
                      )
                    : att.kind == AttachmentKind.video && _video != null
                        ? _VideoBody(controller: _video!)
                        : InteractiveViewer(
                            child: Image.file(
                              _previewFile!,
                              // Bound BOTH width and height preserving aspect ratio.
                              cacheWidth: _imageCheck?.cacheWidth,
                              cacheHeight: _imageCheck?.cacheHeight,
                              errorBuilder: (_, _, _) => _DecodeFallback(
                                onExport: _export,
                                onOpenIn:
                                    AttachmentOpenPolicy.canOpenExternally(
                                            att.displayName)
                                        ? _openIn
                                        : null,
                              ),
                            ),
                          ),
      ),
    );
  }
}

class _DecodeFallback extends StatelessWidget {
  const _DecodeFallback({required this.onExport, this.onOpenIn});
  final VoidCallback onExport;
  final VoidCallback? onOpenIn;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image_outlined, size: 48),
          const SizedBox(height: 12),
          Text(s.attachmentOpenFailed, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            children: [
              if (onOpenIn != null)
                OutlinedButton.icon(
                  onPressed: onOpenIn,
                  icon: const Icon(Icons.open_in_new),
                  label: Text(s.attachmentOpenIn),
                ),
              FilledButton.icon(
                onPressed: onExport,
                icon: const Icon(Icons.share_outlined),
                label: Text(s.attachmentShareExport),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _VideoBody extends StatefulWidget {
  const _VideoBody({required this.controller});
  final VideoPlayerController controller;

  @override
  State<_VideoBody> createState() => _VideoBodyState();
}

class _VideoBodyState extends State<_VideoBody> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_tick);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_tick);
    super.dispose();
  }

  void _tick() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final playing = c.value.isPlaying;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: AspectRatio(
            aspectRatio: c.value.aspectRatio > 0 ? c.value.aspectRatio : 16 / 9,
            child: VideoPlayer(c),
          ),
        ),
        VideoProgressIndicator(c, allowScrubbing: true),
        IconButton(
          iconSize: 40,
          icon: Icon(playing ? Icons.pause_circle : Icons.play_circle),
          onPressed: () => playing ? c.pause() : c.play(),
        ),
      ],
    );
  }
}
