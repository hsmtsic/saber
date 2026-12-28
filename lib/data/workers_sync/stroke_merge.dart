/// Pure merge helpers for stroke-level union + tombstone deletion.
///
/// Rules (see `docs/sync-requirements.md` §9.1):
/// - Stroke addition: set union by `id`
/// - Stroke deletion: tombstones win (deleted IDs are removed)
/// - Strokes without an `id` (legacy `.sbn2` notes): preserved in local order
library;

import 'dart:typed_data';

import 'package:bson/bson.dart';

/// Merges [local] and [remote] stroke lists into a single deduplicated list.
///
/// - Any item whose `id` is present in [tombstoneIds] is dropped.
/// - Items with the same non-null `id` are deduplicated (keeping [local] first).
/// - Items without an `id` (legacy strokes) are kept from [local] only,
///   avoiding accidental duplication on repeated merges.
List<T> mergeStrokesById<T>({
  required List<T> local,
  required List<T> remote,
  required String? Function(T item) idOf,
  Set<String> tombstoneIds = const {},
}) {
  final result = <T>[];
  final seenIds = <String>{};

  for (final item in local) {
    final id = idOf(item);
    if (id == null) {
      result.add(item);
      continue;
    }
    if (tombstoneIds.contains(id)) continue;
    if (seenIds.add(id)) {
      result.add(item);
    }
  }

  for (final item in remote) {
    final id = idOf(item);
    if (id == null) continue;
    if (tombstoneIds.contains(id)) continue;
    if (seenIds.add(id)) {
      result.add(item);
    }
  }

  return result;
}

/// Merges two `.sbn2` BSON `main` documents page-by-page at the stroke level.
///
/// Keeps local page structure/metadata while unioning strokes from [remoteBytes]
/// and removing any stroke whose `id` is in [tombstoneIds]. Any extra trailing
/// pages present only in [remoteBytes] are appended.
Uint8List mergeSbn2MainBytes({
  required Uint8List localBytes,
  required Uint8List remoteBytes,
  Set<String> tombstoneIds = const {},
}) {
  final localDoc = BsonCodec.deserialize(BsonBinary.from(localBytes));
  final remoteDoc = BsonCodec.deserialize(BsonBinary.from(remoteBytes));

  final localPages = (localDoc['z'] as List<dynamic>? ?? const [])
      .map((p) => Map<String, dynamic>.from(p as Map))
      .toList();
  final remotePages = (remoteDoc['z'] as List<dynamic>? ?? const [])
      .map((p) => Map<String, dynamic>.from(p as Map))
      .toList();

  final maxPages = localPages.length >= remotePages.length
      ? localPages.length
      : remotePages.length;
  final mergedPages = <Map<String, dynamic>>[];

  for (var i = 0; i < maxPages; i++) {
    if (i < localPages.length && i < remotePages.length) {
      final lp = localPages[i];
      final rp = remotePages[i];
      final localStrokes = (lp['s'] as List<dynamic>? ?? const [])
          .map((s) => Map<String, dynamic>.from(s as Map))
          .toList();
      final remoteStrokes = (rp['s'] as List<dynamic>? ?? const [])
          .map((s) => Map<String, dynamic>.from(s as Map))
          .toList();

      lp['s'] = mergeStrokesById<Map<String, dynamic>>(
        local: localStrokes,
        remote: remoteStrokes,
        idOf: (s) => s['id'] is String ? s['id'] as String : null,
        tombstoneIds: tombstoneIds,
      );
      mergedPages.add(lp);
    } else if (i < localPages.length) {
      final lp = localPages[i];
      final localStrokes = (lp['s'] as List<dynamic>? ?? const [])
          .map((s) => Map<String, dynamic>.from(s as Map))
          .toList();
      lp['s'] = mergeStrokesById<Map<String, dynamic>>(
        local: localStrokes,
        remote: const [],
        idOf: (s) => s['id'] is String ? s['id'] as String : null,
        tombstoneIds: tombstoneIds,
      );
      mergedPages.add(lp);
    } else {
      final rp = remotePages[i];
      final remoteStrokes = (rp['s'] as List<dynamic>? ?? const [])
          .map((s) => Map<String, dynamic>.from(s as Map))
          .toList();
      rp['s'] = mergeStrokesById<Map<String, dynamic>>(
        local: remoteStrokes,
        remote: const [],
        idOf: (s) => s['id'] is String ? s['id'] as String : null,
        tombstoneIds: tombstoneIds,
      );
      mergedPages.add(rp);
    }
  }

  localDoc['z'] = mergedPages;
  return BsonCodec.serialize(localDoc).byteList;
}
