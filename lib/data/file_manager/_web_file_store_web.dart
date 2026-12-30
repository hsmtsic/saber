import 'dart:convert';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// Lightweight virtual filesystem for Flutter Web.
/// Keeps an in-memory mirror so synchronous `FileManager` lookups
/// (`doesFileExist`, `isDirectory`, `lastModified`) work unchanged, and
/// persists files into `localStorage` best-effort (ignoring quota errors).
class WebFileStore {
  WebFileStore._();

  static const _prefix = 'saber_vfs_v1:';
  static const _foldersKey = 'saber_vfs_v1:__folders__';
  static const _metaKey = 'saber_vfs_v1:__meta__';

  static final Map<String, Uint8List> _files = {};
  static final Map<String, DateTime> _modified = {};
  static final Set<String> _folders = {'/'};
  static bool _initialized = false;

  static String _norm(String path) {
    var p = path.replaceAll('\\', '/');
    if (!p.startsWith('/')) p = '/$p';
    while (p.length > 1 && p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  static void _ensureParentFolders(String path) {
    var idx = path.lastIndexOf('/');
    while (idx > 0) {
      final parent = path.substring(0, idx);
      _folders.add(parent);
      idx = parent.lastIndexOf('/');
    }
    _folders.add('/');
  }

  static void _persistMeta() {
    try {
      web.window.localStorage.setItem(
        _foldersKey,
        jsonEncode(_folders.toList()),
      );
      web.window.localStorage.setItem(
        _metaKey,
        jsonEncode(
          _modified.map((k, v) => MapEntry(k, v.millisecondsSinceEpoch)),
        ),
      );
    } catch (_) {
      // Ignore storage quota or private browsing errors.
    }
  }

  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final storage = web.window.localStorage;
      final rawFolders = storage.getItem(_foldersKey);
      if (rawFolders != null) {
        for (final f in (jsonDecode(rawFolders) as List<dynamic>)) {
          _folders.add(_norm(f as String));
        }
      }
      final rawMeta = storage.getItem(_metaKey);
      if (rawMeta != null) {
        final decoded = jsonDecode(rawMeta) as Map<String, dynamic>;
        decoded.forEach((k, v) {
          _modified[k] = DateTime.fromMillisecondsSinceEpoch((v as num).toInt());
        });
      }
      for (var i = 0; i < storage.length; i++) {
        final key = storage.key(i);
        if (key == null || !key.startsWith(_prefix)) continue;
        if (key == _foldersKey || key == _metaKey) continue;
        final path = key.substring(_prefix.length);
        final raw = storage.getItem(key);
        if (raw == null) continue;
        _files[path] = Uint8List.fromList(base64Decode(raw));
        _ensureParentFolders(path);
      }
    } catch (_) {
      // Start fresh if localStorage is unavailable or corrupt.
    }
  }

  static bool exists(String path) => _files.containsKey(_norm(path));

  static bool isDirectory(String path) => _folders.contains(_norm(path));

  static Uint8List? read(String path) => _files[_norm(path)];

  static void write(String path, List<int> bytes, {DateTime? lastModified}) {
    final norm = _norm(path);
    final data = Uint8List.fromList(bytes);
    _files[norm] = data;
    _modified[norm] = lastModified ?? DateTime.now();
    _ensureParentFolders(norm);
    try {
      web.window.localStorage.setItem('$_prefix$norm', base64Encode(data));
      _persistMeta();
    } catch (_) {
      // Keep in memory if quota is exceeded.
    }
  }

  static void createFolder(String path) {
    final norm = _norm(path);
    _folders.add(norm);
    _ensureParentFolders(norm);
    _persistMeta();
  }

  static void delete(String path) {
    final norm = _norm(path);
    _files.remove(norm);
    _modified.remove(norm);
    try {
      web.window.localStorage.removeItem('$_prefix$norm');
      _persistMeta();
    } catch (_) {}
  }

  static void move(String fromPath, String toPath) {
    final from = _norm(fromPath);
    final to = _norm(toPath);
    final data = _files.remove(from);
    if (data == null) return;
    final mod = _modified.remove(from) ?? DateTime.now();
    _files[to] = data;
    _modified[to] = mod;
    _ensureParentFolders(to);
    try {
      web.window.localStorage.removeItem('$_prefix$from');
      web.window.localStorage.setItem('$_prefix$to', base64Encode(data));
      _persistMeta();
    } catch (_) {}
  }

  static DateTime lastModified(String path) =>
      _modified[_norm(path)] ?? DateTime(2023);

  /// Lists immediate child paths (absolute, normalized) under [directory].
  static List<String> listChildren(String directory) {
    final dir = _norm(directory);
    final prefix = dir == '/' ? '/' : '$dir/';
    final result = <String>{};

    for (final folder in _folders) {
      if (!folder.startsWith(prefix) || folder == dir) continue;
      final rest = folder.substring(prefix.length);
      final slash = rest.indexOf('/');
      final child = slash == -1 ? rest : rest.substring(0, slash);
      if (child.isNotEmpty) result.add('$prefix$child');
    }

    for (final file in _files.keys) {
      if (!file.startsWith(prefix)) continue;
      final rest = file.substring(prefix.length);
      final slash = rest.indexOf('/');
      if (slash == -1) {
        result.add('$prefix$rest');
      } else {
        result.add('$prefix${rest.substring(0, slash)}');
      }
    }

    return result.toList();
  }
}
