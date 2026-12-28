import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:saber/data/workers_sync/stroke_merge.dart';
import 'package:saber/data/workers_sync/workers_sync_client.dart';
import 'package:saber/data/workers_sync/workers_sync_models.dart';
import 'package:saber/data/workers_sync/workers_sync_state.dart';

/// Callbacks bridging [WorkersSyncEngine] to the local filesystem
/// so the engine remains decoupled from Flutter widgets and unit-testable.
class WorkersSyncLocalAdapter {
  const WorkersSyncLocalAdapter({
    required this.readBytes,
    required this.writeBytes,
    required this.deleteFile,
    required this.moveFile,
    required this.listAssetKeys,
  });

  final Future<Uint8List?> Function(String relativeNotePath, String assetKey)
  readBytes;
  final Future<void> Function(
    String relativeNotePath,
    String assetKey,
    Uint8List bytes,
  )
  writeBytes;
  final Future<void> Function(String relativeNotePath) deleteFile;
  final Future<void> Function(String fromPath, String toPath) moveFile;
  final Future<List<String>> Function(String relativeNotePath) listAssetKeys;
}

/// Core Phase 1 MVP sync engine:
/// - Serializes all state persistence and push/pull cycles
/// - Drains the persistent offline queue to `sync_server`
/// - Pulls remote changes via global monotonic `cursor`
/// - Exposes status fields for UI indicators (`isSyncing`, `pendingCount`,
///   `lastSyncAtMs`, `lastError`)
class WorkersSyncEngine extends ChangeNotifier {
  WorkersSyncEngine({
    required this.client,
    required this.state,
    required this.stateFile,
    required this.local,
    this.onNotePushed,
    this.onRemoteNoteUpdated,
  });

  static final log = Logger('WorkersSyncEngine');

  final WorkersSyncClient client;
  final WorkersSyncState state;
  final File stateFile;
  final WorkersSyncLocalAdapter local;
  final void Function(String noteId, int version)? onNotePushed;
  final void Function(String path)? onRemoteNoteUpdated;

  bool _isSyncing = false;
  bool _syncRequestedAgain = false;
  bool get isSyncing => _isSyncing;
  int get pendingCount => state.pendingCount;
  int? get lastSyncAtMs => state.lastSyncAtMs;
  String? get lastError => state.lastError;

  Future<void> _persistChain = Future<void>.value();

  /// Serializes writes to [stateFile] so concurrent callers never race on `.tmp`.
  Future<void> persistState() {
    _persistChain = _persistChain.then((_) async {
      try {
        await state.saveToFile(stateFile);
      } catch (e, st) {
        log.warning('Failed to persist workers sync state: $e', e, st);
      }
    });
    return _persistChain;
  }

  /// Extracts the base `.sbn2` path when [relativePath] is a note asset
  /// (e.g. `/math/a.sbn2.0` -> `/math/a.sbn2`, `/math/a.sbn2.p` -> `/math/a.sbn2`).
  static String normalizeNotePath(String relativePath) {
    final assetMatch = RegExp(r'^(.+\.sbn2?)\.[\dp]+$').firstMatch(relativePath);
    if (assetMatch != null) return assetMatch.group(1)!;
    return relativePath;
  }

  Future<void> enqueueLocalWrite(
    String relativePath, {
    List<String> deletedStrokeIds = const [],
  }) async {
    if (!relativePath.endsWith('.sbn2') &&
        !RegExp(r'\.sbn2\.[\dp]+$').hasMatch(relativePath)) {
      return;
    }
    final notePath = normalizeNotePath(relativePath);
    state.enqueueUpsert(path: notePath, deletedStrokeIds: deletedStrokeIds);
    notifyListeners();
    await persistState();
  }

  Future<void> enqueueLocalMove(String fromPath, String toPath) async {
    if (!fromPath.endsWith('.sbn2') || !toPath.endsWith('.sbn2')) return;
    state.enqueueRename(fromPath: fromPath, toPath: toPath);
    notifyListeners();
    await persistState();
  }

  Future<void> enqueueLocalDelete(String relativePath) async {
    if (!relativePath.endsWith('.sbn2')) return;
    state.enqueueDelete(path: relativePath);
    notifyListeners();
    await persistState();
  }

  /// Runs a full push -> pull sync cycle.
  /// If called while already syncing, queues one immediate follow-up cycle
  /// so WebSocket `note_updated` events are never dropped.
  Future<void> syncNow() async {
    if (_isSyncing) {
      _syncRequestedAgain = true;
      return;
    }
    _isSyncing = true;
    notifyListeners();

    try {
      do {
        _syncRequestedAgain = false;
        await _pushPendingOps();
        await _pullRemoteChanges();
      } while (_syncRequestedAgain);
    } catch (e, st) {
      log.warning('Workers sync cycle failed: $e', e, st);
      state.lastError = e.toString();
    } finally {
      _isSyncing = false;
      _syncRequestedAgain = false;
      await persistState();
      notifyListeners();
    }
  }

  Future<void> _pushPendingOps() async {
    // Snapshot current queue so newly enqueued ops run on the next cycle.
    final snapshot = List<PendingSyncOp>.from(state.queue);
    for (final op in snapshot) {
      try {
        switch (op.type) {
          case PendingSyncOpType.upsert:
            await _pushUpsert(op);
          case PendingSyncOpType.rename:
            await _pushRename(op);
          case PendingSyncOpType.delete:
            await _pushDelete(op);
        }
      } on WorkersSyncConflictException catch (e) {
        log.warning('Sync conflict for ${op.noteId}: ${e.message}');
        final resolved = await _tryResolveAndRetryConflict(op, e);
        if (!resolved) {
          // Do NOT advance lastSyncedVersion here; otherwise pull would skip
          // downloading the conflicting remote version before reconciliation.
          state.recordOpFailure(opId: op.opId, error: 'conflict: ${e.message}');
        }
      } on TimeoutException catch (e) {
        state.recordOpFailure(opId: op.opId, error: 'timeout: $e');
        break; // Stop draining on connectivity issue
      } on SocketException catch (e) {
        state.recordOpFailure(opId: op.opId, error: 'offline: $e');
        break; // Stop draining while offline
      } catch (e) {
        state.recordOpFailure(opId: op.opId, error: e.toString());
      }
      await persistState();
    }
  }

  static String _buildConflictPath(String path, String noteId) {
    final shortId = noteId.length >= 6 ? noteId.substring(0, 6) : noteId;
    if (path.endsWith('.sbn2')) {
      final base = path.substring(0, path.length - '.sbn2'.length);
      return '$base (conflict $shortId).sbn2';
    }
    return '$path (conflict $shortId)';
  }

  Future<bool> _tryResolveAndRetryConflict(
    PendingSyncOp op,
    WorkersSyncConflictException error,
  ) async {
    if (op.type == PendingSyncOpType.delete) return false;

    try {
      // Case 1: Path already used by another noteId -> rename local note to a
      // conflict copy so neither note is lost and the queue can continue.
      if (error.conflictNoteId != null && error.conflictNoteId != op.noteId) {
        final conflictPath = _buildConflictPath(op.path, op.noteId);
        log.info('Resolving path conflict: ${op.path} -> $conflictPath');
        await local.moveFile(op.path, conflictPath);
        final updated = op.copyWith(path: conflictPath);
        state.updatePendingOp(updated);
        if (updated.type == PendingSyncOpType.upsert) {
          await _pushUpsert(updated);
        } else {
          await _pushRename(updated);
        }
        return true;
      }

      // Case 2: Version conflict for the same noteId -> fetch latest server
      // version + asset hashes, rebase once, and retry (delta upload).
      final serverDetail = await client.getNote(op.noteId);
      if (serverDetail.note.isDeleted) {
        log.warning('Note ${op.noteId} was deleted on server during conflict');
        return false;
      }
      final serverAssetHashes = {
        for (final asset in serverDetail.assets) asset.assetKey: asset.sha256,
      };
      var rebasedPath = op.path;
      if (op.type == PendingSyncOpType.upsert &&
          serverDetail.note.path != op.path) {
        log.info(
          'Aligning local path with remote rename: '
          '${op.path} -> ${serverDetail.note.path}',
        );
        await local.moveFile(op.path, serverDetail.note.path);
        rebasedPath = serverDetail.note.path;
      }
      final rebased = op.copyWith(
        path: rebasedPath,
        baseVersion: serverDetail.note.version,
      );
      state.updatePendingOp(rebased);
      if (rebased.type == PendingSyncOpType.upsert) {
        await _mergeRemoteMainIntoLocal(rebased, serverDetail);
        await _pushUpsert(rebased, knownAssetHashes: serverAssetHashes);
      } else {
        await _pushRename(rebased);
      }
      return true;
    } on WorkersSyncConflictException catch (e) {
      log.warning('Conflict retry failed for ${op.noteId}: ${e.message}');
      return false;
    } on TimeoutException {
      rethrow;
    } on SocketException {
      rethrow;
    } catch (e) {
      log.warning('Failed to auto-resolve conflict for ${op.noteId}: $e');
      return false;
    }
  }

  Future<void> _mergeRemoteMainIntoLocal(
    PendingSyncOp op,
    SyncNoteDetail serverDetail,
  ) async {
    final localMain = await local.readBytes(op.path, 'main');
    if (localMain == null || localMain.isEmpty) return;
    if (!serverDetail.assets.any((a) => a.assetKey == 'main')) return;

    DownloadedAsset remoteMain;
    try {
      remoteMain = await client.getAsset(noteId: op.noteId, assetKey: 'main');
    } on WorkersSyncException catch (e) {
      if (e.statusCode == 404) return;
      rethrow;
    }

    final tombstoneIds = <String>{
      ...serverDetail.tombstones.map((t) => t.strokeId),
      ...op.deletedStrokeIds,
    };
    final mergedBytes = mergeSbn2MainBytes(
      localBytes: localMain,
      remoteBytes: remoteMain.bytes,
      tombstoneIds: tombstoneIds,
    );
    await local.writeBytes(op.path, 'main', mergedBytes);
    onRemoteNoteUpdated?.call(op.path);
  }

  Future<void> _pushUpsert(
    PendingSyncOp op, {
    Map<String, String>? knownAssetHashes,
  }) async {
    // 1. Ensure note metadata exists on the server before uploading assets.
    final meta = await client.putNote(
      noteId: op.noteId,
      path: op.path,
      expectedVersion: op.baseVersion,
      deletedStrokeIds: op.deletedStrokeIds,
    );

    // 2. Upload only local assets (`main`, `p`, `0`, `1`, ...) whose SHA-256
    // differs from the last known synced hash.
    final baseHashes =
        knownAssetHashes ??
        state.findByNoteId(op.noteId)?.assetSha256 ??
        const <String, String>{};
    final updatedHashes = <String, String>{};
    final assetKeys = await local.listAssetKeys(op.path);
    for (final key in assetKeys) {
      final bytes = await local.readBytes(op.path, key);
      if (bytes == null || bytes.isEmpty) continue;
      final hash = sha256.convert(bytes).toString();
      if (baseHashes[key] == hash) {
        updatedHashes[key] = hash;
        continue;
      }
      await client.putAsset(
        noteId: op.noteId,
        assetKey: key,
        bytes: bytes,
      );
      updatedHashes[key] = hash;
    }

    state.markOpSynced(
      opId: op.opId,
      noteId: meta.noteId,
      path: meta.path,
      serverVersion: meta.version,
      isDeleted: meta.isDeleted,
      assetSha256: updatedHashes,
    );
    onNotePushed?.call(meta.noteId, meta.version);
  }

  Future<void> _pushRename(PendingSyncOp op) async {
    final meta = await client.putNote(
      noteId: op.noteId,
      path: op.path,
      expectedVersion: op.baseVersion,
    );
    state.markOpSynced(
      opId: op.opId,
      noteId: meta.noteId,
      path: meta.path,
      serverVersion: meta.version,
      isDeleted: meta.isDeleted,
    );
    onNotePushed?.call(meta.noteId, meta.version);
  }

  Future<void> _pushDelete(PendingSyncOp op) async {
    final meta = await client.deleteNote(op.noteId);
    state.markOpSynced(
      opId: op.opId,
      noteId: meta.noteId,
      path: meta.path,
      serverVersion: meta.version,
      isDeleted: true,
    );
    onNotePushed?.call(meta.noteId, meta.version);
  }

  Future<void> _pullRemoteChanges() async {
    var hasMore = true;
    while (hasMore) {
      final page = await client.getChanges(since: state.lastCursor, limit: 100);
      for (final change in page.changes) {
        await _applyRemoteChange(change);
        if (change.cursor > state.lastCursor) {
          state.lastCursor = change.cursor;
        }
      }
      hasMore = page.hasMore;
      await persistState();
    }
    state.lastSyncAtMs = DateTime.now().millisecondsSinceEpoch;
    // Preserve push errors if pending ops are still stuck in the queue.
    if (state.queue.isEmpty) {
      state.lastError = null;
    }
  }

  Future<void> _applyRemoteChange(SyncChangeEntry change) async {
    final existing = state.findByNoteId(change.noteId);

    // Skip if local state already has this version or newer.
    if (existing != null && existing.lastSyncedVersion >= change.version) {
      return;
    }

    // Do not clobber a note that still has unsent local edits.
    final hasPending = state.queue.any((op) => op.noteId == change.noteId);
    if (hasPending) {
      log.info('Deferring remote change for ${change.noteId} (pending local op)');
      return;
    }

    if (change.changeType == SyncChangeType.delete ||
        change.storageTier == NoteStorageTier.deleted ||
        change.deletedAt != null) {
      if (existing != null) {
        await local.deleteFile(existing.path);
      }
      await local.deleteFile(change.path);
      state.removeMapping(change.noteId);
      return;
    }

    if (change.changeType == SyncChangeType.rename &&
        existing != null &&
        existing.path != change.path) {
      await local.moveFile(existing.path, change.path);
    }

    final detail = await client.getNote(change.noteId);
    final downloadedHashes = <String, String>{};
    for (final asset in detail.assets) {
      try {
        final downloaded = await client.getAsset(
          noteId: change.noteId,
          assetKey: asset.assetKey,
        );
        await local.writeBytes(change.path, asset.assetKey, downloaded.bytes);
        downloadedHashes[asset.assetKey] =
            downloaded.sha256 ?? asset.sha256;
      } on WorkersSyncException catch (e) {
        if (e.statusCode == 404) {
          // Archived to Drive (Phase 3 will fetch on demand)
          log.info('Asset ${asset.assetKey} for ${change.noteId} not in R2');
          continue;
        }
        rethrow;
      }
    }

    state.upsertRemoteMapping(
      noteId: detail.note.noteId,
      path: detail.note.path,
      version: detail.note.version,
      assetSha256: downloadedHashes,
    );
    onRemoteNoteUpdated?.call(detail.note.path);
  }
}
