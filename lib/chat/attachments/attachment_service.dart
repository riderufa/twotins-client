import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../../api/api_client.dart';
import '../../crypto/native/api/attachment.dart' as native_att;
import '../chat_repository.dart';
import '../codec/payload_codec.dart';
import '../transport/api_guard.dart';
import 'attachment_storage.dart';

/// Thrown when a selected file exceeds the 100 MiB ciphertext limit (after
/// Padmé padding).
class AttachmentTooLargeException implements Exception {
  const AttachmentTooLargeException(this.ciphertextSize, this.maxSize);
  final int ciphertextSize;
  final int maxSize;

  @override
  String toString() =>
      'AttachmentTooLargeException($ciphertextSize > $maxSize)';
}

/// Thrown when an attachment upload was cancelled by the user.
class AttachmentCancelledException implements Exception {
  const AttachmentCancelledException(this.messageId);
  final String messageId;

  @override
  String toString() => 'AttachmentCancelledException($messageId)';
}

/// Thrown when [AttachmentService] is disposed while an upload is in flight so
/// no further database writes occur after shutdown.
class AttachmentDisposedException implements Exception {
  const AttachmentDisposedException(this.messageId);
  final String messageId;

  @override
  String toString() => 'AttachmentDisposedException($messageId)';
}

/// Thrown when writing a downloaded attachment fails due to local disk I/O
/// (e.g. out of storage space).
class AttachmentDiskSpaceException implements Exception {
  const AttachmentDiskSpaceException(this.cause);
  final Object cause;

  @override
  String toString() => 'AttachmentDiskSpaceException($cause)';
}

/// Thrown when writing or reading an attachment fails due to local disk I/O
/// other than out-of-space (e.g. ENAMETOOLONG, permission error).
class AttachmentIoException implements Exception {
  const AttachmentIoException(this.cause);
  final Object cause;

  @override
  String toString() => 'AttachmentIoException($cause)';
}

/// Thrown when an encrypted attachment fails integrity verification (size,
/// SHA-256 digest, or AEAD authentication).
class AttachmentCorruptedException implements Exception {
  const AttachmentCorruptedException(this.reason);
  final String reason;

  @override
  String toString() => 'AttachmentCorruptedException($reason)';
}

/// Manages local preparation (Padmé + streaming XChaCha20-Poly1305 + EXIF strip),
/// step-resumable uploads (reusing reservation/URL across retries),
/// Range-resumable downloads, integrity verification, ephemeral preview
/// decryption, and file cleanup for E2EE attachments.
class AttachmentService {
  AttachmentService({
    required this.api,
    required this.repo,
    required this.guard,
    required this.storage,
    http.Client? blobClient,
    DateTime Function()? clock,
    Timer Function(Duration, void Function())? timerFactory,
    this.autoDownloadImageMaxBytes = defaultAutoDownloadImageMaxBytes,
    this.retentionSafetyMargin = const Duration(days: 1),
    this.putIdleTimeout = defaultPutIdleTimeout,
    this.putResponseTimeout,
    this.onWriteChunkForTest,
    this.openReadForTest,
  })  : _blobHttp = blobClient ?? api.httpClient,
        _now = clock ?? DateTime.now,
        _timerFactory = timerFactory ?? Timer.new;

  /// Images up to 10 MiB are downloaded automatically; larger images, videos,
  /// and documents are downloaded on user tap.
  static const int defaultAutoDownloadImageMaxBytes = 10 * 1024 * 1024;

  /// Maximum idle time while streaming PUT body bytes or draining the PUT
  /// response body before aborting as a [NetworkException].
  static const Duration defaultPutIdleTimeout = Duration(seconds: 30);

  /// Minimum and maximum timeout while waiting for PUT response headers after
  /// the entire body has been handed to the OS socket buffer.
  static const Duration defaultPutResponseMinTimeout = Duration(seconds: 30);
  static const Duration defaultPutResponseMaxTimeout = Duration(minutes: 3);
  static const int _putResponseBufferCapBytes = 2 * 1024 * 1024;
  static const int _putResponseMinRateBytesPerSec = 10 * 1024;

  /// Computes how long to wait for PUT response headers after the body stream
  /// finishes: `max(30 s, min(ciphertextSize, 2 MiB) / 10 KiB/s)` capped at
  /// 3 minutes. Accounts for up to 2 MiB still sitting in the OS TCP send
  /// buffer on a slow mobile uplink (~10 KiB/s).
  static Duration defaultPutResponseTimeoutFor(int ciphertextSize) {
    final buffered = ciphertextSize < _putResponseBufferCapBytes
        ? ciphertextSize
        : _putResponseBufferCapBytes;
    final seconds = buffered ~/ _putResponseMinRateBytesPerSec;
    if (seconds <= defaultPutResponseMinTimeout.inSeconds) {
      return defaultPutResponseMinTimeout;
    }
    if (seconds >= defaultPutResponseMaxTimeout.inSeconds) {
      return defaultPutResponseMaxTimeout;
    }
    return Duration(seconds: seconds);
  }

  static const int _progressPersistStep = 256 * 1024;
  static const int _maxUploadAttempts = 3;

  final ApiClient api;
  final ChatRepository repo;
  final ApiGuard guard;
  final AttachmentStorage storage;
  final http.Client _blobHttp;
  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _timerFactory;
  final int autoDownloadImageMaxBytes;
  final Duration retentionSafetyMargin;
  final Duration putIdleTimeout;
  final Duration? putResponseTimeout;

  /// Optional test hook invoked on every downloaded chunk before writing to
  /// disk (e.g. to simulate ENOSPC / disk full).
  final void Function(int totalBytesSoFar)? onWriteChunkForTest;

  /// Optional test hook overriding `file.openRead()` during PUT (e.g. to
  /// verify stream cancellation, simulate slow chunked streaming, or inject
  /// `FileSystemException` when running as root in Docker).
  final Stream<List<int>> Function(File file)? openReadForTest;

  static const _uuid = Uuid();

  final _activeUploads = <String, Future<AttachmentRecord>>{};
  final _activeUploadAborts = <String, void Function()>{};
  final _activeDownloads = <String, Future<AttachmentRecord>>{};
  final _cancelledUploads = <String>{};

  bool _disposed = false;

  /// Whether an upload for [messageId] is currently in flight.
  bool isUploading(String messageId) => _activeUploads.containsKey(messageId);

  /// Completes when all currently in-flight uploads have finished (for tests
  /// and orderly shutdown).
  Future<void> waitForActiveUploads() async {
    while (_activeUploads.isNotEmpty) {
      final batch = List<Future<AttachmentRecord>>.of(_activeUploads.values);
      await Future.wait(batch.map((f) => f.then<void>((_) {}, onError: (_) {})));
    }
  }

  /// Atomically moves a non-cancelled failed upload back to `uploading` when
  /// the user taps "Send again". Returns `false` if the attachment is missing,
  /// cancelled, already in `outbox`, or sent/read.
  Future<bool> prepareForManualRetry(String messageId) async {
    var ok = false;
    await repo.write((w) async {
      final rows = await w.t.query(
        'attachments',
        columns: ['conversation_id', 'transfer_state'],
        where: 'message_id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final convId = rows.first['conversation_id'] as String;
      final state = rows.first['transfer_state'] as String;
      if (state == AttachmentTransferState.cancelled.name) return;

      final inOutbox = await w.t.query(
        'outbox',
        columns: ['1'],
        where: 'message_id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (inOutbox.isNotEmpty) return;

      final msgRows = await w.t.query(
        'messages',
        columns: ['status'],
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (msgRows.isEmpty) return;
      final status = msgRows.first['status'] as String;
      if (status == MessageStatus.sent.name ||
          status == MessageStatus.read.name) {
        return;
      }

      final nextTransferState = state == AttachmentTransferState.failed.name
          ? AttachmentTransferState.uploading.name
          : state;
      await w.t.update(
        'attachments',
        {
          'transfer_state': nextTransferState,
          'error_code': null,
        },
        where: 'message_id = ? AND transfer_state != ?',
        whereArgs: [messageId, AttachmentTransferState.cancelled.name],
      );
      if (status == MessageStatus.failed.name) {
        await w.t.update(
          'messages',
          {'status': MessageStatus.uploading.name},
          where: 'id = ? AND status = ?',
          whereArgs: [messageId, MessageStatus.failed.name],
        );
      }
      w.changes.message(convId, messageId);
      ok = true;
    });
    return ok;
  }

  /// Whether [att] still needs to be uploaded (or re-uploaded because its
  /// server retention window is about to expire) before encrypting its
  /// envelope.
  bool needsUpload(AttachmentRecord att) =>
      att.attachmentId == null ||
      att.attachmentExpiresAt == null ||
      _now().isAfter(
          att.attachmentExpiresAt!.subtract(retentionSafetyMargin)) ||
      (att.transferState != AttachmentTransferState.committed &&
          att.transferState != AttachmentTransferState.done);

  void dispose() {
    _disposed = true;
    for (final abort in List<void Function()>.of(_activeUploadAborts.values)) {
      abort();
    }
  }

  /// Clears ephemeral decrypted preview files and removes orphaned ciphertext
  /// files not referenced in the database (strictly ignoring files younger than
  /// [orphanMinAge], default 1 hour, so concurrent transfers are never touched).
  Future<void> startupCleanup({
    Duration orphanMinAge = AttachmentStorage.defaultOrphanMinAge,
  }) async {
    await storage.clearPreviewCache();
    final referenced = await repo.allLocalAttachmentPaths();
    await storage.cleanOrphanFiles(
      referenced,
      minAge: orphanMinAge,
      clock: _now,
    );
  }

  /// Encrypts [sourcePath] into the account's encrypted attachment directory
  /// (stripping EXIF/GPS/XMP metadata for images while preserving Orientation)
  /// and persists the outgoing message in [MessageStatus.uploading] together
  /// with its [AttachmentRecord] (storing only the relative ciphertext filename).
  ///
  /// Throws [AttachmentTooLargeException] before encrypting if the padded
  /// ciphertext would exceed 100 MiB.
  Future<String> prepareOutgoing({
    required String conversationId,
    required String sourcePath,
    required String originalName,
    required String mime,
    required AttachmentKind kind,
    String? caption,
    int? width,
    int? height,
    int? durationMs,
    bool cleanupPickerTempCopy = true,
  }) async {
    final srcFile = File(sourcePath);
    final srcSize = await srcFile.length();
    final expectedCt = PayloadCodec.expectedAttachmentCiphertextSize(srcSize);
    if (expectedCt > PayloadCodec.maxAttachmentCiphertextSize) {
      throw AttachmentTooLargeException(
          expectedCt, PayloadCodec.maxAttachmentCiphertextSize);
    }

    final encName = storage.newCiphertextName();
    final encPath = storage.resolveCiphertextPath(encName);
    final native_att.EncryptedAttachmentInfo info;
    try {
      info = await native_att.encryptAttachmentFile(
        inputPath: sourcePath,
        outputPath: encPath,
        stripImageMetadata: kind == AttachmentKind.image,
        tempDir: storage.previewCacheDir.path,
      );
    } on native_att.AttachmentError catch (e) {
      await storage.deleteCiphertext(encName);
      if (e.kind == native_att.AttachmentErrorKind.tooLarge) {
        throw AttachmentTooLargeException(
            expectedCt, PayloadCodec.maxAttachmentCiphertextSize);
      }
      if (e.kind == native_att.AttachmentErrorKind.diskFull) {
        throw AttachmentDiskSpaceException(e);
      }
      if (e.kind == native_att.AttachmentErrorKind.nameTooLong ||
          e.kind == native_att.AttachmentErrorKind.io) {
        throw AttachmentIoException(e);
      }
      rethrow;
    } catch (_) {
      await storage.deleteCiphertext(encName);
      rethrow;
    }

    if (cleanupPickerTempCopy) {
      await storage.deleteTempPickerCopyIfInCache(sourcePath);
    }

    final messageId = _uuid.v7();
    final now = _now();
    final msg = ChatMessage(
      id: messageId,
      conversationId: conversationId,
      outgoing: true,
      body: caption ?? '',
      sentAt: now,
      status: MessageStatus.uploading,
    );
    final record = AttachmentRecord(
      messageId: messageId,
      conversationId: conversationId,
      outgoing: true,
      key: info.key,
      digest: info.digest,
      size: info.plaintextSize.toInt(),
      paddedSize: info.paddedSize.toInt(),
      ciphertextSize: info.ciphertextSize.toInt(),
      name: originalName.isEmpty ? kind.name : originalName,
      mime: mime.isEmpty ? 'application/octet-stream' : mime,
      kind: kind,
      width: width,
      height: height,
      durationMs: durationMs,
      // Store ONLY the relative filename so iOS container UUID relocations
      // across app updates never lose stored attachments.
      localPath: encName,
      transferState: AttachmentTransferState.uploading,
      bytesTransferred: 0,
      createdAt: now,
    );

    await repo.write((w) async {
      await repo.saveOutgoing(w, msg);
      await repo.saveAttachment(w, record);
    });
    return messageId;
  }

  /// Atomically cancels an in-progress outgoing upload if and only if it is
  /// still in `preparing`/`uploading`/`uploaded`/`failed` and has NOT been
  /// queued into `outbox` or sent. Returns `true` if cancelled.
  Future<bool> cancelUpload(String messageId) async {
    String? pathToDelete;
    var cancelled = false;
    await repo.write((w) async {
      final attRows = await w.t.query(
        'attachments',
        columns: ['conversation_id', 'local_path', 'transfer_state'],
        where: 'message_id = ?',
        whereArgs: [messageId],
      );
      if (attRows.isEmpty) return;
      final convId = attRows.first['conversation_id'] as String;
      final localPath = attRows.first['local_path'] as String?;

      final updated = await w.t.rawUpdate(
        'UPDATE attachments SET transfer_state = ?, error_code = ?, local_path = NULL '
        'WHERE message_id = ? '
        'AND transfer_state IN (?, ?, ?, ?) '
        'AND NOT EXISTS (SELECT 1 FROM outbox WHERE message_id = ?) '
        'AND EXISTS (SELECT 1 FROM messages WHERE id = ? AND status NOT IN (?, ?))',
        [
          AttachmentTransferState.cancelled.name,
          'cancelled',
          messageId,
          AttachmentTransferState.preparing.name,
          AttachmentTransferState.uploading.name,
          AttachmentTransferState.uploaded.name,
          AttachmentTransferState.failed.name,
          messageId,
          messageId,
          MessageStatus.sent.name,
          MessageStatus.read.name,
        ],
      );
      if (updated == 0) return;

      await w.t.update(
        'messages',
        {'status': MessageStatus.failed.name},
        where: 'id = ?',
        whereArgs: [messageId],
      );
      w.changes.message(convId, messageId);
      cancelled = true;
      pathToDelete = localPath;
    });
    if (cancelled) {
      _cancelledUploads.add(messageId);
      _activeUploadAborts[messageId]?.call();
      await storage.deleteCiphertext(pathToDelete);
    }
    return cancelled;
  }

  /// Ensures the outgoing attachment for [messageId] is uploaded and committed
  /// on the server with a non-expired `attachment_id`. If the attachment was
  /// held longer than its 30-day retention (minus [retentionSafetyMargin]),
  /// re-uploads the prepared ciphertext to obtain a fresh `attachment_id`.
  ///
  /// Registers in [_activeUploads] *before* reading the database so concurrent
  /// callers share one upload instead of racing a second 30-day re-upload.
  Future<AttachmentRecord> ensureUploadedForSend(String messageId) {
    final existing = _activeUploads[messageId];
    if (existing != null) return existing;
    final fut = _doEnsureUploadedForSend(messageId).whenComplete(() {
      _activeUploads.remove(messageId);
    });
    _activeUploads[messageId] = fut;
    return fut;
  }

  Future<AttachmentRecord> _doEnsureUploadedForSend(String messageId) async {
    _checkNotDisposed(messageId);
    final att = await repo.attachment(messageId);
    if (att == null) {
      throw StateError('attachment not found for $messageId');
    }
    if (!needsUpload(att)) {
      return att;
    }
    return _doUploadAndCommit(messageId, forceNewUpload: att.attachmentId != null);
  }

  /// Uploads the prepared ciphertext of [messageId] and commits it via
  /// `/complete`, persisting state after each step so it survives restarts,
  /// expired URLs, expired uploads, and lost `/complete` responses.
  Future<AttachmentRecord> uploadAndCommit(
    String messageId, {
    bool forceNewUpload = false,
  }) {
    final existing = _activeUploads[messageId];
    if (existing != null) return existing;
    final fut = _doUploadAndCommit(messageId, forceNewUpload: forceNewUpload)
        .whenComplete(() {
      _activeUploads.remove(messageId);
    });
    _activeUploads[messageId] = fut;
    return fut;
  }

  Future<AttachmentRecord> _doUploadAndCommit(
    String messageId, {
    required bool forceNewUpload,
  }) async {
    _checkNotDisposed(messageId);
    _checkCancelled(messageId);
    var att = await repo.attachment(messageId);
    if (att == null) throw StateError('attachment not found: $messageId');

    if (att.transferState == AttachmentTransferState.cancelled) {
      _cancelledUploads.add(messageId);
      throw AttachmentCancelledException(messageId);
    }

    if (forceNewUpload) {
      // Never reset a freshly committed / already-queued (`done` / in `outbox`)
      // attachment if a concurrent upload already finished.
      if (att.transferState == AttachmentTransferState.done ||
          await repo.isInOutbox(messageId) ||
          !needsUpload(att)) {
        return att;
      }
      await _updateUploadFields(att, {
        'attachment_id': null,
        'attachment_expires_at': null,
        'upload_id': null,
        'upload_url': null,
        'upload_headers': null,
        'url_expires_at': null,
        'upload_expires_at': null,
        'bytes_transferred': 0,
        'error_code': null,
        'transfer_state': AttachmentTransferState.uploading.name,
      });
      att = (await repo.attachment(messageId))!;
    }

    if (att.transferState == AttachmentTransferState.committed ||
        att.transferState == AttachmentTransferState.done) {
      if (att.attachmentId != null) return att;
    }

    final localPath = att.localPath;
    final resolvedPath =
        localPath == null ? null : storage.resolveCiphertextPath(localPath);
    if (resolvedPath == null || !await File(resolvedPath).exists()) {
      await _failUpload(att, 'local_file_missing');
      throw StateError('local ciphertext missing for $messageId');
    }

    // Clear any stale pause `error_code` at the start of an active attempt so
    // the UI displays "Uploading…" (not "Waiting for network…") while transfer
    // is actually running. `transfer_state == uploaded` still preserves the
    // `awaitingComplete` step even after `error_code` is cleared.
    if (att.errorCode != null) {
      await _updateUploadFields(att, {'error_code': null});
      att = (await repo.attachment(messageId))!;
    }

    var current = att;
    var incompleteRetries = 0;
    for (var attempt = 0; attempt < _maxUploadAttempts; attempt++) {
      _checkNotDisposed(messageId);
      _checkCancelled(messageId);
      current = (await repo.attachment(messageId))!;

      // Step 1: Reserve upload if no upload_id yet (or expired).
      if (current.uploadId == null ||
          (current.uploadExpiresAt != null &&
              _now().isAfter(current.uploadExpiresAt!))) {
        try {
          final res = await guard(() => api.authPost('/v1/attachments/uploads', {
                'size': current.ciphertextSize,
              }));
          _checkNotDisposed(messageId);
          _checkCancelled(messageId);
          await _saveUploadReservation(current, res);
          current = (await repo.attachment(messageId))!;
        } on ApiException catch (e) {
          _checkNotDisposed(messageId);
          if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
          await _failUpload(current, e.code);
          rethrow;
        } on NetworkException {
          _checkNotDisposed(messageId);
          await _markUploadNetworkPaused(current, 'network');
          rethrow;
        }
      }

      // Step 2: PUT ciphertext unless already uploaded (awaiting /complete).
      final awaitingComplete =
          current.transferState == AttachmentTransferState.uploaded ||
              current.errorCode == 'complete_pending';
      if (!awaitingComplete) {
        var uploadUrl = current.uploadUrl;
        var uploadHeaders = current.uploadHeaders ?? const <String, String>{};
        final urlExpired = uploadUrl == null ||
            current.urlExpiresAt == null ||
            _now().isAfter(
                current.urlExpiresAt!.subtract(const Duration(seconds: 30)));

        if (urlExpired) {
          final _RefreshOutcome refreshed;
          try {
            refreshed = await _refreshUploadUrl(current);
          } on NetworkException {
            _checkNotDisposed(messageId);
            await _markUploadNetworkPaused(current, 'network');
            rethrow;
          } on ApiException catch (e) {
            _checkNotDisposed(messageId);
            if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
            await _failUpload(current, e.code);
            rethrow;
          }
          _checkNotDisposed(messageId);
          _checkCancelled(messageId);
          if (refreshed == _RefreshOutcome.expired) {
            await _clearUploadReservation(current);
            continue;
          }
          if (refreshed == _RefreshOutcome.alreadyCompleted) {
            await _updateUploadFields(current, {
              'transfer_state': AttachmentTransferState.uploaded.name,
              'error_code': null,
            });
            current = (await repo.attachment(messageId))!;
          } else {
            current = (await repo.attachment(messageId))!;
            uploadUrl = current.uploadUrl;
            uploadHeaders = current.uploadHeaders ?? const <String, String>{};
          }
        }

        if (current.transferState != AttachmentTransferState.uploaded) {
          _checkNotDisposed(messageId);
          _checkCancelled(messageId);
          // PUT always sends the ciphertext from byte 0 (reservation and URL
          // are reused across retries, not byte offset), so reset any stale
          // progress before starting so the progress bar never jumps backward.
          if (current.bytesTransferred != 0) {
            await _updateUploadFields(current, {'bytes_transferred': 0});
            current = (await repo.attachment(messageId))!;
          }
          final int putStatus;
          try {
            putStatus = await _putCiphertext(
              att: current,
              url: uploadUrl!,
              headers: uploadHeaders,
            );
          } on NetworkException {
            _checkNotDisposed(messageId);
            await _markUploadNetworkPaused(current, 'network');
            rethrow;
          } on FileSystemException catch (e) {
            _checkNotDisposed(messageId);
            await _failUpload(current, 'local_file_missing');
            throw AttachmentIoException(e);
          }
          _checkNotDisposed(messageId);
          _checkCancelled(messageId);
          if (putStatus == 403) {
            // Presigned URL expired or rejected by storage: refresh URL and retry.
            final _RefreshOutcome refreshed;
            try {
              refreshed = await _refreshUploadUrl(current);
            } on NetworkException {
              _checkNotDisposed(messageId);
              await _markUploadNetworkPaused(current, 'network');
              rethrow;
            } on ApiException catch (e) {
              _checkNotDisposed(messageId);
              if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
              await _failUpload(current, e.code);
              rethrow;
            }
            _checkNotDisposed(messageId);
            _checkCancelled(messageId);
            if (refreshed == _RefreshOutcome.expired) {
              await _clearUploadReservation(current);
            } else if (refreshed == _RefreshOutcome.alreadyCompleted) {
              await _updateUploadFields(current, {
                'transfer_state': AttachmentTransferState.uploaded.name,
                'error_code': null,
              });
            }
            continue;
          }
          if (putStatus == 410) {
            await _clearUploadReservation(current);
            continue;
          }
          if (putStatus == 413) {
            await _failUpload(current, 'attachment_too_large');
            throw ApiException(413, 'attachment_too_large',
                message: 'storage PUT returned HTTP 413');
          }
          if (putStatus == 507) {
            await _failUpload(current, 'quota_exceeded');
            throw ApiException(507, 'quota_exceeded',
                message: 'storage PUT returned HTTP 507');
          }
          if (putStatus == 408 ||
              putStatus == 429 ||
              putStatus == 500 ||
              putStatus == 502 ||
              putStatus == 503 ||
              putStatus == 504) {
            final code = putStatus == 429 ? 'rate_limited' : 'upload_failed';
            await _failUpload(current, code);
            throw ApiException(putStatus, code,
                message: 'storage PUT returned HTTP $putStatus');
          }
          if (putStatus < 200 || putStatus >= 300) {
            // Other 4xx/5xx from storage (400/404/405/409/411/501/...).
            await _failUpload(current, 'storage_rejected');
            throw ApiException(putStatus, 'storage_rejected',
                message: 'storage PUT returned HTTP $putStatus');
          }
          await _updateUploadFields(current, {
            'transfer_state': AttachmentTransferState.uploaded.name,
            'bytes_transferred': current.ciphertextSize,
            'error_code': null,
          });
          current = (await repo.attachment(messageId))!;
        }
      }

      // Step 3: Complete upload (idempotent).
      _checkNotDisposed(messageId);
      _checkCancelled(messageId);
      try {
        final comp = await guard(() => api.authPost(
            '/v1/attachments/uploads/${current.uploadId}/complete'));
        _checkNotDisposed(messageId);
        _checkCancelled(messageId);
        final attId = comp['attachment_id'] as String;
        final expiresAt = DateTime.parse(comp['expires_at'] as String);
        await _updateUploadFields(current, {
          'attachment_id': attId,
          'attachment_expires_at': expiresAt.millisecondsSinceEpoch,
          'transfer_state': AttachmentTransferState.committed.name,
          'bytes_transferred': current.ciphertextSize,
          'error_code': null,
        });
        _checkNotDisposed(messageId);
        _checkCancelled(messageId);
        return (await repo.attachment(messageId))!;
      } on NetworkException {
        _checkNotDisposed(messageId);
        // PUT already succeeded: preserve complete_pending so retry calls
        // /complete with the same upload_id without re-PUTting.
        await _markUploadNetworkPaused(current, 'complete_pending',
            uploaded: true);
        rethrow;
      } on ApiException catch (e) {
        _checkNotDisposed(messageId);
        if (e.code == 'upload_incomplete') {
          // Storage did not receive the complete object; clear URL & re-PUT
          // at most once within this attempt, otherwise fail immediately.
          await _updateUploadFields(current, {
            'transfer_state': AttachmentTransferState.uploading.name,
            'upload_url': null,
            'url_expires_at': null,
            'bytes_transferred': 0,
            'error_code': null,
          });
          current = (await repo.attachment(messageId))!;
          if (incompleteRetries < 1) {
            incompleteRetries++;
            continue;
          }
          await _failUpload(current, 'upload_incomplete');
          rethrow;
        }
        if (e.code == 'upload_expired' || e.code == 'upload_not_found') {
          await _clearUploadReservation(current);
          continue;
        }
        if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
        await _failUpload(current, e.code);
        rethrow;
      }
    }

    await _failUpload(current, 'upload_failed');
    throw ApiException(500, 'upload_failed',
        message: 'upload did not complete after $_maxUploadAttempts attempts');
  }

  Future<void> _updateUploadFields(
      AttachmentRecord att, Map<String, Object?> fields) async {
    _checkNotDisposed(att.messageId);
    _checkCancelled(att.messageId);
    var updated = 0;
    await repo.write((w) async {
      _checkNotDisposed(att.messageId);
      updated = await w.t.update(
        'attachments',
        fields,
        where: 'message_id = ? AND transfer_state != ?',
        whereArgs: [att.messageId, AttachmentTransferState.cancelled.name],
      );
      if (updated > 0) w.changes.message(att.conversationId, att.messageId);
    });
    if (updated == 0) {
      // Cancelled (or deleted) concurrently in DB before `_cancelledUploads`
      // was updated: abort immediately so we never return a cancelled record.
      _cancelledUploads.add(att.messageId);
      throw AttachmentCancelledException(att.messageId);
    }
  }

  /// Records a network/offline pause (`NetworkException`). Offline attachments
  /// wait indefinitely until connectivity returns.
  Future<void> _markUploadNetworkPaused(
    AttachmentRecord att,
    String errorCode, {
    bool uploaded = false,
  }) =>
      _updateUploadFields(att, {
        'transfer_state': (uploaded
                ? AttachmentTransferState.uploaded
                : AttachmentTransferState.uploading)
            .name,
        'error_code': errorCode,
      });

  Future<void> _saveUploadReservation(
    AttachmentRecord att,
    Map<String, dynamic> res,
  ) async {
    final headers =
        (res['upload_headers'] as Map?)?.cast<String, String>() ?? const {};
    await _updateUploadFields(att, {
      'upload_id': res['upload_id'] as String,
      'upload_url': res['upload_url'] as String,
      'upload_headers': headers.isEmpty ? null : jsonEncode(headers),
      'url_expires_at':
          DateTime.parse(res['url_expires_at'] as String).millisecondsSinceEpoch,
      'upload_expires_at': DateTime.parse(res['upload_expires_at'] as String)
          .millisecondsSinceEpoch,
      'transfer_state': AttachmentTransferState.uploading.name,
      'error_code': null,
    });
  }

  Future<void> _clearUploadReservation(AttachmentRecord att) =>
      _updateUploadFields(att, {
        'upload_id': null,
        'upload_url': null,
        'upload_headers': null,
        'url_expires_at': null,
        'upload_expires_at': null,
        'bytes_transferred': 0,
        'error_code': null,
        'transfer_state': AttachmentTransferState.uploading.name,
      });

  Future<_RefreshOutcome> _refreshUploadUrl(AttachmentRecord att) async {
    try {
      final res = await guard(
          () => api.authPost('/v1/attachments/uploads/${att.uploadId}/url'));
      await _saveUploadReservation(att, res);
      return _RefreshOutcome.refreshed;
    } on ApiException catch (e) {
      if (e.code == 'upload_expired' || e.code == 'upload_not_found') {
        return _RefreshOutcome.expired;
      }
      if (e.code == 'validation_failed' &&
          e.details['reason'] == 'upload already completed') {
        return _RefreshOutcome.alreadyCompleted;
      }
      rethrow;
    }
  }

  static bool _isNetworkOrTransportError(Object err) =>
      err is NetworkException ||
      err is TimeoutException ||
      err is SocketException ||
      err is HttpException ||
      err is TlsException ||
      err is http.ClientException;

  Future<int> _putCiphertext({
    required AttachmentRecord att,
    required String url,
    required Map<String, String> headers,
  }) async {
    final file = File(storage.resolveCiphertextPath(att.localPath!));
    final abortCompleter = Completer<void>();
    final req = http.AbortableStreamedRequest(
      'PUT',
      Uri.parse(url),
      abortTrigger: abortCompleter.future,
    );
    req.contentLength = att.ciphertextSize;
    req.headers.addAll(headers);
    req.headers.putIfAbsent('Content-Type', () => 'application/octet-stream');

    final sendFailed = Completer<Object>();
    StreamSubscription<List<int>>? fileSub;
    late final StreamController<List<int>> bodyBridge;
    var bodyClosed = false;

    Future<void> closeBodyStream() async {
      if (bodyClosed) return;
      bodyClosed = true;
      final sub = fileSub;
      fileSub = null;
      if (sub != null) {
        await sub.cancel().catchError((Object _) {});
      }
      if (!bodyBridge.isClosed) {
        unawaited(bodyBridge.close().catchError((Object _) {}));
      }
    }

    void triggerAbort(Object reason) {
      if (!sendFailed.isCompleted) sendFailed.complete(reason);
      if (!abortCompleter.isCompleted) abortCompleter.complete();
      unawaited(closeBodyStream());
    }

    Timer? idleTimer;
    void startTimer(Duration timeout, String phase) {
      idleTimer?.cancel();
      idleTimer = _timerFactory(timeout, () {
        triggerAbort(TimeoutException(
            'PUT $phase timeout after ${timeout.inSeconds}s'));
      });
    }

    var sent = 0;
    var lastPersisted = 0;

    // Stream the file through a backpressure-preserving bridge controller so
    // large files never buffer unboundedly in RAM while timeout/cancel/dispose
    // can immediately cancel `fileSub` (closing the OS file descriptor) and
    // end `req.sink.addStream(...)` cleanly.
    bodyBridge = StreamController<List<int>>(
      onListen: () {
        if (bodyClosed || sendFailed.isCompleted) {
          unawaited(closeBodyStream());
          return;
        }
        final source = openReadForTest?.call(file) ?? file.openRead();
        fileSub = source.listen(
          (chunk) {
            if (_disposed) {
              triggerAbort(AttachmentDisposedException(att.messageId));
              return;
            }
            if (_cancelledUploads.contains(att.messageId)) {
              triggerAbort(AttachmentCancelledException(att.messageId));
              return;
            }
            if (sendFailed.isCompleted) {
              unawaited(closeBodyStream());
              return;
            }
            if (chunk.isNotEmpty) {
              startTimer(putIdleTimeout, 'idle');
              sent += chunk.length;
              if (sent - lastPersisted >= _progressPersistStep) {
                lastPersisted = sent;
                fileSub?.pause();
                unawaited(_updateUploadFields(att, {'bytes_transferred': sent})
                    .then((_) {
                  if (!bodyClosed && !sendFailed.isCompleted) {
                    if (!bodyBridge.isClosed) bodyBridge.add(chunk);
                    fileSub?.resume();
                  }
                }, onError: (Object err) {
                  triggerAbort(err);
                }));
                return;
              }
            }
            if (!bodyBridge.isClosed) bodyBridge.add(chunk);
          },
          onError: (Object err, StackTrace _) {
            triggerAbort(err);
          },
          onDone: () {
            fileSub = null;
            if (!bodyBridge.isClosed) {
              unawaited(bodyBridge.close().catchError((Object _) {}));
            }
          },
          cancelOnError: true,
        );
      },
      onPause: () => fileSub?.pause(),
      onResume: () => fileSub?.resume(),
      onCancel: () async {
        await closeBodyStream();
      },
    );

    _activeUploadAborts[att.messageId] = () {
      if (_disposed) {
        triggerAbort(AttachmentDisposedException(att.messageId));
      } else {
        triggerAbort(AttachmentCancelledException(att.messageId));
      }
    };

    if (_disposed) {
      _activeUploadAborts.remove(att.messageId);
      throw AttachmentDisposedException(att.messageId);
    }
    if (_cancelledUploads.contains(att.messageId)) {
      _activeUploadAborts.remove(att.messageId);
      throw AttachmentCancelledException(att.messageId);
    }

    final responseFuture = _blobHttp.send(req)..ignore();
    unawaited(responseFuture.then<void>(
      (_) {},
      onError: (Object err) {
        if (!sendFailed.isCompleted) sendFailed.complete(err);
      },
    ));

    void safeCloseSink() {
      try {
        unawaited(req.sink.close().catchError((Object _) {}));
      } on Object {
        // Ignore StateError if `addStream` is still tearing down.
      }
    }

    void drainLateResponse() {
      unawaited(responseFuture
          .then((r) => r.stream.drain<void>())
          .catchError((Object _) {}));
    }

    Never rethrowClassified(Object err) {
      if (err is AttachmentDisposedException) throw err;
      if (err is AttachmentCancelledException) throw err;
      if (err is NetworkException) throw err;
      if (_isNetworkOrTransportError(err)) throw NetworkException(err);
      // Local errors (e.g. FileSystemException, DatabaseException) must NOT be
      // disguised as NetworkException.
      throw err;
    }

    startTimer(putIdleTimeout, 'idle');
    try {
      try {
        final bodyDone = () async {
          await req.sink.addStream(bodyBridge.stream);
          await req.sink.close();
        }();
        // Prevent unhandled error if sendFailed wins the race first.
        unawaited(bodyDone.catchError((Object _) {}));
        final earlyErr = await Future.any<Object?>([
          sendFailed.future,
          bodyDone.then<Object?>((_) => null),
        ]);
        if (earlyErr != null || sendFailed.isCompleted) {
          final err = earlyErr ?? await sendFailed.future;
          if (!abortCompleter.isCompleted) abortCompleter.complete();
          await closeBodyStream();
          safeCloseSink();
          drainLateResponse();
          rethrowClassified(err);
        }
      } on Object catch (e) {
        if (!abortCompleter.isCompleted) abortCompleter.complete();
        await closeBodyStream();
        safeCloseSink();
        drainLateResponse();
        rethrowClassified(e);
      }

      final http.StreamedResponse resp;
      try {
        final responseTimeout = putResponseTimeout ??
            defaultPutResponseTimeoutFor(att.ciphertextSize);
        startTimer(responseTimeout, 'response');
        final outcome = await Future.any<Object>([
          sendFailed.future,
          responseFuture,
        ]);
        if (outcome is! http.StreamedResponse) {
          safeCloseSink();
          drainLateResponse();
          rethrowClassified(outcome);
        }
        resp = outcome;
        startTimer(putIdleTimeout, 'response body');
        final drainDone = resp.stream.drain<void>();
        unawaited(drainDone.catchError((Object _) {}));
        final drainErr = await Future.any<Object?>([
          sendFailed.future,
          drainDone.then<Object?>((_) => null),
        ]);
        if (drainErr != null || sendFailed.isCompleted) {
          rethrowClassified(drainErr ?? await sendFailed.future);
        }
      } on Object catch (e) {
        rethrowClassified(e);
      }
      return resp.statusCode;
    } finally {
      idleTimer?.cancel();
      _activeUploadAborts.remove(att.messageId);
      await closeBodyStream();
    }
  }

  Future<void> _failUpload(
    AttachmentRecord att,
    String errorCode,
  ) async {
    if (_disposed) return;
    await repo.write((w) async {
      if (_disposed) return;
      await w.t.update(
        'attachments',
        {
          'transfer_state': AttachmentTransferState.failed.name,
          'error_code': errorCode,
        },
        where: 'message_id = ? AND transfer_state != ?',
        whereArgs: [att.messageId, AttachmentTransferState.cancelled.name],
      );
      await w.t.update(
        'messages',
        {'status': MessageStatus.failed.name},
        where: 'id = ?',
        whereArgs: [att.messageId],
      );
      w.changes.message(att.conversationId, att.messageId);
    });
  }

  void _checkNotDisposed(String messageId) {
    if (_disposed) {
      throw AttachmentDisposedException(messageId);
    }
  }

  void _checkCancelled(String messageId) {
    if (_cancelledUploads.contains(messageId)) {
      throw AttachmentCancelledException(messageId);
    }
  }

  // ------------------------------------------------------------- download

  /// Triggers an automatic background download for incoming images within
  /// [autoDownloadImageMaxBytes]. Videos and files require explicit user tap.
  void maybeAutoDownload(AttachmentRecord att) {
    if (_disposed) return;
    if (att.outgoing) return;
    if (att.kind != AttachmentKind.image) return;
    if (att.size > autoDownloadImageMaxBytes) return;
    if (att.transferState != AttachmentTransferState.remote) return;
    unawaited(download(att.messageId).catchError((Object _) => att));
  }

  /// Downloads, resumes via HTTP Range, and verifies (size + SHA-256 + AEAD)
  /// an incoming attachment into the encrypted local directory.
  Future<AttachmentRecord> download(String messageId) {
    final existing = _activeDownloads[messageId];
    if (existing != null) return existing;
    final fut = _doDownload(messageId).whenComplete(() {
      _activeDownloads.remove(messageId);
    });
    _activeDownloads[messageId] = fut;
    return fut;
  }

  Future<AttachmentRecord> _doDownload(String messageId) async {
    var att = await repo.attachment(messageId);
    if (att == null) throw StateError('attachment not found: $messageId');

    if (att.transferState == AttachmentTransferState.downloaded &&
        att.localPath != null &&
        await File(storage.resolveCiphertextPath(att.localPath!)).exists()) {
      return att;
    }
    if (att.transferState == AttachmentTransferState.expired ||
        att.transferState == AttachmentTransferState.corrupted) {
      return att;
    }
    final attachmentId = att.attachmentId;
    if (attachmentId == null) {
      throw StateError('incoming attachment missing attachment_id: $messageId');
    }

    final encName = att.localPath != null
        ? storage.resolveCiphertextPath(att.localPath!).split(Platform.pathSeparator).last
        : storage.newCiphertextName();
    final encPath = storage.resolveCiphertextPath(encName);
    final partPath = storage.partPathFor(encName);

    await repo.updateAttachment(
      messageId,
      {
        'local_path': encName,
        'transfer_state': AttachmentTransferState.downloading.name,
        'error_code': null,
      },
      conversationId: att.conversationId,
    );

    final partFile = File(partPath);
    var offset = await partFile.exists() ? await partFile.length() : 0;
    if (offset > att.ciphertextSize) {
      await partFile.delete();
      offset = 0;
    }

    for (var attempt = 0; attempt < 3; attempt++) {
      final Map<String, dynamic> dlResp;
      try {
        dlResp = await guard(
            () => api.authPost('/v1/attachments/$attachmentId/download'));
      } on ApiException catch (e) {
        if (e.code == 'attachment_expired' ||
            e.code == 'attachment_not_found') {
          await storage.deleteCiphertext(encName);
          await repo.updateAttachment(
            messageId,
            {
              'transfer_state': AttachmentTransferState.expired.name,
              'local_path': null,
              'error_code': e.code,
            },
            conversationId: att.conversationId,
          );
          return (await repo.attachment(messageId))!;
        }
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.failed.name,
            'error_code': e.code,
          },
          conversationId: att.conversationId,
        );
        rethrow;
      }

      final downloadUrl = dlResp['download_url'] as String;
      final req = http.Request('GET', Uri.parse(downloadUrl));
      final requestedRange = offset > 0;
      if (requestedRange) {
        req.headers['Range'] = 'bytes=$offset-';
      }

      final http.StreamedResponse resp;
      try {
        resp = await _blobHttp.send(req);
      } on Exception catch (e) {
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.failed.name,
            'bytes_transferred': offset,
            'error_code': 'network',
          },
          conversationId: att.conversationId,
        );
        throw NetworkException(e);
      }

      if (resp.statusCode == 403 || resp.statusCode == 410) {
        await resp.stream.drain<void>();
        // Presigned download URL expired: request a fresh URL and retry.
        continue;
      }
      if (resp.statusCode == 416) {
        await resp.stream.drain<void>();
        // Stored .part offset is out of range: reset and restart from 0.
        if (await partFile.exists()) await partFile.delete();
        offset = 0;
        continue;
      }
      if (resp.statusCode == 404) {
        await resp.stream.drain<void>();
        await storage.deleteCiphertext(encName);
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.expired.name,
            'local_path': null,
            'error_code': 'attachment_not_found',
          },
          conversationId: att.conversationId,
        );
        return (await repo.attachment(messageId))!;
      }
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        await resp.stream.drain<void>();
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.failed.name,
            'bytes_transferred': offset,
            'error_code': 'http_${resp.statusCode}',
          },
          conversationId: att.conversationId,
        );
        throw ApiException(resp.statusCode, 'download_failed',
            message: 'storage GET returned HTTP ${resp.statusCode}');
      }

      // On 206 Partial Content, require a valid Content-Range matching our
      // requested offset. If missing or mismatched, discard .part and fall
      // back to a clean full download from 0 instead of corrupting the file.
      final contentRange = resp.headers['content-range'];
      if (resp.statusCode == 206 &&
          (contentRange == null || !contentRange.startsWith('bytes $offset-'))) {
        await resp.stream.drain<void>();
        if (await partFile.exists()) await partFile.delete();
        offset = 0;
        continue;
      }
      final usedRange = resp.statusCode == 206 && offset > 0;
      if (!usedRange) offset = 0;

      IOSink? sink;
      var received = offset;
      var lastPersisted = offset;
      var rangeCorrupted = false;
      try {
        await partFile.parent.create(recursive: true);
        final outSink = partFile.openWrite(
            mode: usedRange ? FileMode.append : FileMode.write);
        sink = outSink;
        await for (final chunk in resp.stream) {
          if (_disposed) break;
          received += chunk.length;
          onWriteChunkForTest?.call(received);
          // Guard against a malicious server streaming more bytes than expected.
          if (received > att.ciphertextSize) {
            await outSink.close();
            sink = null;
            if (usedRange) {
              rangeCorrupted = true;
              break;
            }
            await storage.deleteCiphertext(encName);
            await _markCorrupted(att, 'size_exceeded');
            throw const AttachmentCorruptedException('size_exceeded');
          }
          outSink.add(chunk);
          if (received - lastPersisted >= _progressPersistStep) {
            lastPersisted = received;
            await repo.updateAttachment(
              messageId,
              {'bytes_transferred': received},
              conversationId: att.conversationId,
            );
          }
        }
        if (sink != null) {
          await outSink.flush();
          await outSink.close();
          sink = null;
        }
      } on AttachmentCorruptedException {
        rethrow;
      } on FileSystemException catch (e) {
        try {
          await sink?.close();
        } on Object {
          // Ignore close error on disk full.
        }
        final actualOnDisk =
            await partFile.exists() ? await partFile.length() : 0;
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.failed.name,
            'bytes_transferred': actualOnDisk,
            'error_code': 'disk_full',
          },
          conversationId: att.conversationId,
        );
        throw AttachmentDiskSpaceException(e);
      } on Exception catch (e) {
        try {
          await sink?.close();
        } on Object {
          // Ignore.
        }
        final actualOnDisk =
            await partFile.exists() ? await partFile.length() : 0;
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.failed.name,
            'bytes_transferred': actualOnDisk,
            'error_code': 'network',
          },
          conversationId: att.conversationId,
        );
        throw NetworkException(e);
      }

      if (rangeCorrupted) {
        // Range resume exceeded expected size: retry once from byte 0 before
        // permanently marking corrupted.
        await storage.deleteCiphertext(encName);
        offset = 0;
        continue;
      }

      // Disposed mid-download: preserve .part and progress so next run resumes,
      // rather than falsely marking the attachment corrupted.
      if (_disposed) {
        final actualOnDisk =
            await partFile.exists() ? await partFile.length() : 0;
        await repo.updateAttachment(
          messageId,
          {
            'transfer_state': AttachmentTransferState.failed.name,
            'bytes_transferred': actualOnDisk,
            'error_code': 'interrupted',
          },
          conversationId: att.conversationId,
        );
        return (await repo.attachment(messageId))!;
      }

      // Check completeness and verify size + SHA-256 + AEAD before marking ready.
      final finalSize = await partFile.length();
      if (finalSize != att.ciphertextSize) {
        await storage.deleteCiphertext(encName);
        if (usedRange) {
          // A failed Range resume retries once from scratch before marking corrupted.
          offset = 0;
          continue;
        }
        await _markCorrupted(att, 'size_mismatch');
        throw const AttachmentCorruptedException('size_mismatch');
      }

      await partFile.rename(encPath);

      try {
        await native_att.verifyAttachmentFile(
          inputPath: encPath,
          key: att.key,
          expectedDigest: att.digest,
          expectedPlaintextSize: BigInt.from(att.size),
        );
      } on native_att.AttachmentError catch (e) {
        await storage.deleteCiphertext(encName);
        if (usedRange) {
          offset = 0;
          continue;
        }
        await _markCorrupted(att, e.kind.name);
        throw AttachmentCorruptedException(e.kind.name);
      }

      await repo.updateAttachment(
        messageId,
        {
          'local_path': encName,
          'transfer_state': AttachmentTransferState.downloaded.name,
          'bytes_transferred': att.ciphertextSize,
          'error_code': null,
        },
        conversationId: att.conversationId,
      );
      return (await repo.attachment(messageId))!;
    }

    await repo.updateAttachment(
      messageId,
      {
        'transfer_state': AttachmentTransferState.failed.name,
        'error_code': 'url_expired',
      },
      conversationId: att.conversationId,
    );
    throw ApiException(403, 'url_expired',
        message: 'download URL expired repeatedly');
  }

  Future<void> _markCorrupted(AttachmentRecord att, String reason) =>
      repo.updateAttachment(
        att.messageId,
        {
          'transfer_state': AttachmentTransferState.corrupted.name,
          'local_path': null,
          'error_code': reason,
        },
        conversationId: att.conversationId,
      );

  // ------------------------------------------------------------- decrypt

  /// Verifies and decrypts the locally stored ciphertext of [messageId] into
  /// a temporary file in [AttachmentStorage.previewCacheDir]. Caller must
  /// delete the file with [storage.deletePreviewFile] when done viewing.
  Future<File> decryptToPreview(
    String messageId, {
    bool useSanitizedName = false,
  }) async {
    final att = await repo.attachment(messageId);
    if (att == null || !att.isReadyLocally || att.localPath == null) {
      throw StateError('attachment not available locally: $messageId');
    }
    final outPath = await storage.newPreviewPath(
      sanitizedFilename: useSanitizedName ? att.name : null,
      kind: att.kind.name,
    );
    try {
      await native_att.decryptAttachmentFile(
        inputPath: storage.resolveCiphertextPath(att.localPath!),
        outputPath: outPath,
        key: att.key,
        expectedDigest: att.digest,
        expectedPlaintextSize: BigInt.from(att.size),
      );
    } on native_att.AttachmentError catch (e) {
      await storage.deletePreviewFile(outPath);
      if (e.kind == native_att.AttachmentErrorKind.diskFull) {
        throw AttachmentDiskSpaceException(e);
      }
      if (e.kind == native_att.AttachmentErrorKind.nameTooLong ||
          e.kind == native_att.AttachmentErrorKind.io) {
        throw AttachmentIoException(e);
      }
      throw AttachmentCorruptedException(e.kind.name);
    } catch (_) {
      await storage.deletePreviewFile(outPath);
      rethrow;
    }
    return File(outPath);
  }

  /// Deletes a message and its local ciphertext file (if any).
  Future<void> deleteMessage(String messageId) async {
    _cancelledUploads.add(messageId);
    final path = await repo.deleteMessage(messageId);
    await storage.deleteCiphertext(path);
  }

  /// Deletes all messages of a conversation and their local ciphertext files.
  Future<void> deleteConversationMessages(String conversationId) async {
    final paths = await repo.deleteConversationMessages(conversationId);
    for (final p in paths) {
      await storage.deleteCiphertext(p);
    }
  }
}

enum _RefreshOutcome { refreshed, expired, alreadyCompleted }
