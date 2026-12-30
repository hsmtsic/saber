import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/workers_sync/workers_sync_client.dart';
import 'package:saber/data/workers_sync/workers_sync_engine.dart';
import 'package:saber/data/workers_sync/workers_sync_state.dart';
import 'package:saber/data/workers_sync/workers_sync_ws.dart';

/// App-wide configuration and lifecycle wrapper for [WorkersSyncEngine].
///
/// When unconfigured (default), all local hooks are fast no-ops so Saber runs
/// identically to upstream.
class WorkersSyncService extends ChangeNotifier {
  WorkersSyncService._();

  static final instance = WorkersSyncService._();

  static const _serverUrlKey = 'workers_sync_server_url';
  static const _deviceTokenKey = 'workers_sync_device_token';
  static const _stateFileName = '.workers_sync_state.json';
  static const _fallbackConfigFileName = '.workers_sync_config.json';

  final _storage = const FlutterSecureStorage();

  File get _fallbackConfigFile =>
      File('${FileManager.documentsDirectory}/$_fallbackConfigFileName');

  bool _isMissingEntitlement(PlatformException e) =>
      !kIsWeb &&
      Platform.isMacOS &&
      ((e.details?.toString().contains('-34018') ?? false) ||
          (e.message?.contains('-34018') ?? false) ||
          e.code.contains('-34018'));

  Future<({String? url, String? token})> _readCredentials() async {
    try {
      final url = await _storage.read(key: _serverUrlKey);
      final token = await _storage.read(key: _deviceTokenKey);
      if (url != null && url.isNotEmpty && token != null && token.isNotEmpty) {
        return (url: url, token: token);
      }
    } on PlatformException catch (e) {
      if (!_isMissingEntitlement(e)) rethrow;
      // Unsigned macOS builds lack keychain entitlements (-34018).
    }

    if (kIsWeb || !Platform.isMacOS) return (url: null, token: null);

    try {
      if (await _fallbackConfigFile.exists()) {
        final raw = await _fallbackConfigFile.readAsString();
        final json = jsonDecode(raw) as Map<String, dynamic>;
        return (
          url: json['serverUrl'] as String?,
          token: json['deviceToken'] as String?,
        );
      }
    } catch (_) {
      // Ignore corrupt fallback file
    }
    return (url: null, token: null);
  }

  Future<void> _writeCredentials(String url, String token) async {
    try {
      await _storage.write(key: _serverUrlKey, value: url);
      await _storage.write(key: _deviceTokenKey, value: token);
      if (!kIsWeb && Platform.isMacOS && await _fallbackConfigFile.exists()) {
        await _fallbackConfigFile.delete();
      }
      return;
    } on PlatformException catch (e) {
      if (!_isMissingEntitlement(e)) rethrow;
      // Fallback for unsigned macOS builds without keychain entitlements (-34018).
      await _fallbackConfigFile.parent.create(recursive: true);
      await _fallbackConfigFile.writeAsString(
        jsonEncode({'serverUrl': url, 'deviceToken': token}),
        flush: true,
      );
    }
  }

  Future<void> _deleteCredentials() async {
    try {
      await _storage.delete(key: _serverUrlKey);
      await _storage.delete(key: _deviceTokenKey);
    } on PlatformException catch (e) {
      if (!_isMissingEntitlement(e)) rethrow;
      // Ignore on unsigned macOS builds
    }
    if (!kIsWeb && Platform.isMacOS && await _fallbackConfigFile.exists()) {
      await _fallbackConfigFile.delete();
    }
  }

  String? _serverUrl;
  String? _deviceToken;
  WorkersSyncEngine? _engine;
  WorkersSyncWsClient? _wsClient;
  StreamSubscription<WorkersSyncEvent>? _wsSub;
  final _remoteNoteUpdatedController = StreamController<String>.broadcast();
  Stream<String> get remoteNoteUpdated => _remoteNoteUpdatedController.stream;

  final _liveStrokeController = StreamController<WorkersSyncEvent>.broadcast();
  Stream<WorkersSyncEvent> get liveStrokeEvents => _liveStrokeController.stream;

  static const _maxLiveStrokeBytes = 200 * 1024;

  Timer? _autoSyncTimer;

  static const _autoSyncDebounce = Duration(milliseconds: 500);

  String? get serverUrl => _serverUrl;
  String? get deviceToken => _deviceToken;
  bool get hasToken => _deviceToken != null && _deviceToken!.isNotEmpty;
  bool get isConfigured => _engine != null;
  WorkersSyncEngine? get engine => _engine;

  bool get isSyncing => _engine?.isSyncing ?? false;
  int get pendingCount => _engine?.pendingCount ?? 0;
  int? get lastSyncAtMs => _engine?.lastSyncAtMs;
  String? get lastError => _engine?.lastError;

  Future<void> init() async {
    final creds = await _readCredentials();
    final url = creds.url;
    final token = creds.token;
    if (url != null && url.isNotEmpty && token != null && token.isNotEmpty) {
      await _activate(url, token);
    }
  }

  Future<void> configure({
    required String serverUrl,
    required String deviceToken,
  }) async {
    final trimmedUrl = serverUrl.trim();
    final trimmedToken = deviceToken.trim();
    await _writeCredentials(trimmedUrl, trimmedToken);
    await _activate(trimmedUrl, trimmedToken);
  }

  Future<void> clearConfig() async {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    await _wsSub?.cancel();
    _wsSub = null;
    await _wsClient?.dispose();
    _wsClient = null;
    _engine?.removeListener(_relayEngineUpdates);
    _engine?.client.close();
    _engine = null;
    _serverUrl = null;
    _deviceToken = null;
    await _deleteCredentials();
    notifyListeners();
  }

  Future<void> _activate(String url, String token) async {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    await _wsSub?.cancel();
    _wsSub = null;
    await _wsClient?.dispose();
    _wsClient = null;
    _engine?.removeListener(_relayEngineUpdates);
    _engine?.client.close();

    final baseUri = Uri.parse(url);
    final stateFile = File('${FileManager.documentsDirectory}/$_stateFileName');
    final state = await WorkersSyncState.loadFromFile(stateFile);
    final client = WorkersSyncClient(
      baseUrl: baseUri,
      deviceToken: token,
    );

    final wsClient = WorkersSyncWsClient(
      baseUrl: baseUri,
      deviceToken: token,
      onReconnected: () {
        // Catch up any changes missed while disconnected.
        syncNow();
      },
    );

    _serverUrl = url;
    _deviceToken = token;
    _wsClient = wsClient;
    _engine = WorkersSyncEngine(
      client: client,
      state: state,
      stateFile: stateFile,
      local: _createFileManagerAdapter(),
      onNotePushed: (noteId, version) {
        wsClient.sendNoteUpdated(noteId: noteId, version: version);
      },
      onRemoteNoteUpdated: _remoteNoteUpdatedController.add,
    )..addListener(_relayEngineUpdates);

    _wsSub = wsClient.events.listen((event) {
      if (event.type == 'note_updated') {
        syncNow();
      } else if (event.type == 'stroke_add' || event.type == 'stroke_delete') {
        _liveStrokeController.add(event);
      }
    });

    // Connect WebSocket for instant push notifications and do an initial pull.
    unawaited(wsClient.connect());
    unawaited(syncNow());

    notifyListeners();
  }

  void _scheduleAutoSync() {
    final engine = _engine;
    if (engine == null || engine.pendingCount == 0) return;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer(_autoSyncDebounce, () {
      syncNow();
    });
  }

  void _relayEngineUpdates() => notifyListeners();

  WorkersSyncLocalAdapter _createFileManagerAdapter() =>
      WorkersSyncLocalAdapter(
        readBytes: (notePath, assetKey) async {
          final target = assetKey == 'main' ? notePath : '$notePath.$assetKey';
          return await FileManager.readFile(target);
        },
        writeBytes: (notePath, assetKey, bytes) async {
          final target = assetKey == 'main' ? notePath : '$notePath.$assetKey';
          await FileManager.writeFile(
            target,
            bytes,
            awaitWrite: true,
            alsoUpload: false,
          );
        },
        deleteFile: (notePath) async {
          await FileManager.deleteFile(notePath, alsoUpload: false);
        },
        moveFile: (fromPath, toPath) async {
          await FileManager.moveFile(fromPath, toPath, alsoUpload: false);
        },
        listAssetKeys: (notePath) async {
          final keys = <String>[];
          if (FileManager.doesFileExist(notePath)) {
            keys.add('main');
          }
          if (FileManager.doesFileExist('$notePath.p')) {
            keys.add('p');
          }
          for (var i = 0; ; i++) {
            if (!FileManager.doesFileExist('$notePath.$i')) break;
            keys.add('$i');
          }
          return keys;
        },
      );

  /// Fire-and-forget hooks invoked from [FileManager].
  /// Automatically debounces and triggers [syncNow] for near-instant sync.
  void onLocalWrite(String relativePath) {
    final engine = _engine;
    if (engine == null) return;
    engine.enqueueLocalWrite(relativePath).then((_) => _scheduleAutoSync());
  }

  void onLocalMove(String fromPath, String toPath) {
    final engine = _engine;
    if (engine == null) return;
    engine
        .enqueueLocalMove(fromPath, toPath)
        .then((_) => _scheduleAutoSync());
  }

  void onLocalDelete(String relativePath) {
    final engine = _engine;
    if (engine == null) return;
    engine.enqueueLocalDelete(relativePath).then((_) => _scheduleAutoSync());
  }

  String generateStrokeId() => WorkersSyncState.generateUuidV4();

  String? noteIdForPath(String relativePath) =>
      _engine?.state.findByPath(relativePath)?.noteId;

  String? pathForNoteId(String noteId) =>
      _engine?.state.findByNoteId(noteId)?.path;

  /// Ensures a stable UUIDv4 mapping exists for [relativePath] (with `.sbn2`).
  Future<String?> ensureNoteIdForPath(String relativePath) async {
    final engine = _engine;
    if (engine == null) return null;
    final mapping = engine.state.getOrCreateMapping(relativePath);
    await engine.persistState();
    return mapping.noteId;
  }

  /// Sends a single finished stroke over the hibernated WebSocket.
  /// No-op when disconnected or oversized (normal autosave catches up later).
  void broadcastStrokeAdd({
    required String notePath,
    required int pageIndex,
    required Map<String, dynamic> strokeJson,
  }) {
    final ws = _wsClient;
    if (ws == null || !ws.isConnected) return;
    final noteId = noteIdForPath(notePath);
    if (noteId == null) return;
    if (utf8.encode(jsonEncode(strokeJson)).length > _maxLiveStrokeBytes) {
      return;
    }
    ws.sendStrokeAdd(
      noteId: noteId,
      pageIndex: pageIndex,
      strokeJson: strokeJson,
    );
  }

  /// Sends a stroke deletion over the hibernated WebSocket.
  /// No-op when disconnected (normal autosave catches up later).
  void broadcastStrokeDelete({
    required String notePath,
    required String strokeId,
  }) {
    final ws = _wsClient;
    if (ws == null || !ws.isConnected) return;
    final noteId = noteIdForPath(notePath);
    if (noteId == null) return;
    ws.sendStrokeDelete(noteId: noteId, strokeId: strokeId);
  }

  Future<void> syncNow() async {
    final engine = _engine;
    if (engine == null) return;
    await engine.syncNow();
  }
}
