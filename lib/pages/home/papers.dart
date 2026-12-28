import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/papers/paper_models.dart';
import 'package:saber/data/papers/paper_pdf_importer.dart';
import 'package:saber/data/papers/papers_client.dart';
import 'package:saber/data/workers_sync/workers_sync_service.dart';
import 'package:saber/pages/editor/editor.dart';

/// Zotero-backed papers library screen.
///
/// Imported papers are stored as ordinary `.sbn2` notes under `/Papers/` so
/// they participate in normal Saber browsing, Workers Sync, live strokes,
/// conflict merging, and Google Drive archiving.
class PapersPage extends StatefulWidget {
  const new({super.key});

  @override
  State<PapersPage> createState() => _PapersPageState();
}

class _PapersPageState extends State<PapersPage> {
  final _searchController = TextEditingController();
  Timer? _searchDebounce;

  PapersClient? _client;
  List<PaperCollection> _collections = const [];
  List<PaperItem> _items = const [];
  int _totalResults = 0;

  String? _selectedCollection;
  PaperStatus? _selectedStatus;
  bool _loading = true;
  bool _busyImporting = false;
  bool _autoImporting = false;
  String? _autoImportingKey;
  String? _autoImportLabel;
  String _importStatusText = 'PDF を取り込み中...';
  String? _error;
  final Set<String> _autoImportAttemptedKeys = {};

  @override
  void initState() {
    super.initState();
    _initClient();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _client?.close();
    super.dispose();
  }

  void _initClient() {
    final service = WorkersSyncService.instance;
    final url = service.serverUrl;
    final token = service.deviceToken;
    if (url == null || url.isEmpty || token == null || token.isEmpty) {
      setState(() {
        _loading = false;
        _error = null;
      });
      return;
    }

    _client = PapersClient(baseUrl: Uri.parse(url), deviceToken: token);
    unawaited(_loadInitial());
  }

  Future<void> _loadInitial() async {
    final client = _client;
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait([
        client.listCollections(),
        client.listItems(
          query: _searchController.text,
          collection: _selectedCollection,
          status: _selectedStatus,
        ),
      ]);
      if (!mounted) return;
      final page = results[1] as PaperListPage;
      setState(() {
        _collections = results[0] as List<PaperCollection>;
        _items = page.items;
        _totalResults = page.totalResults;
        _loading = false;
      });
      unawaited(_autoImportMissingPapers());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _loadItems() async {
    final client = _client;
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await client.listItems(
        query: _searchController.text,
        collection: _selectedCollection,
        status: _selectedStatus,
      );
      if (!mounted) return;
      setState(() {
        _items = page.items;
        _totalResults = page.totalResults;
        _loading = false;
      });
      unawaited(_autoImportMissingPapers());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _onSearchChanged(String _) {
    setState(() {});
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), _loadItems);
  }

  static String _sanitizeFileName(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return 'paper';
    return cleaned.length > 80 ? cleaned.substring(0, 80).trim() : cleaned;
  }

  String _buildUniquePaperPath(PaperItem item) {
    final prefix = item.year.isNotEmpty ? '${item.year}_' : '';
    final baseName = _sanitizeFileName('$prefix${item.title}');
    final candidate = '/Papers/$baseName';
    if (!FileManager.doesFileExist('$candidate${Editor.extension}')) {
      return candidate;
    }
    var i = 2;
    while (FileManager.doesFileExist('$candidate ($i)${Editor.extension}')) {
      i++;
    }
    return '$candidate ($i)';
  }

  String? _resolveLocalNotePath(PaperItem item) {
    final noteId = item.noteId;
    if (noteId == null || noteId.isEmpty) return null;
    final mapped = WorkersSyncService.instance.pathForNoteId(noteId);
    if (mapped == null) return null;
    if (!FileManager.doesFileExist(mapped)) return null;
    return mapped.endsWith(Editor.extension)
        ? mapped.substring(0, mapped.length - Editor.extension.length)
        : mapped;
  }

  /// Automatically downloads and converts newly added Zotero items that
  /// don't yet have a linked Saber note (using Zotero attachment or arXiv/PDF URL).
  Future<void> _autoImportMissingPapers() async {
    final client = _client;
    if (client == null || _autoImporting || _busyImporting) return;

    final pending = _items
        .where(
          (item) =>
              item.noteId == null &&
              !_autoImportAttemptedKeys.contains(item.key),
        )
        .toList(growable: false);
    if (pending.isEmpty) return;

    setState(() {
      _autoImporting = true;
      _autoImportLabel = '新着論文を自動取り込み中... (0 / ${pending.length})';
    });

    try {
      await FileManager.createFolder('/Papers');
      for (var i = 0; i < pending.length; i++) {
        if (!mounted || _busyImporting) break;
        final item = pending[i];
        _autoImportAttemptedKeys.add(item.key);
        setState(() {
          _autoImportingKey = item.key;
          _autoImportLabel =
              '自動取り込み中 (${i + 1} / ${pending.length}): ${item.title}';
        });

        File? tempPdf;
        try {
          tempPdf = await client.downloadPdfToTempFile(item.key);
          final notePath = _buildUniquePaperPath(item);
          final ok = await importPdfFileToSaberNote(
            pdfPath: tempPdf.path,
            notePath: notePath,
          );
          if (!ok) continue;

          final noteId = await WorkersSyncService.instance.ensureNoteIdForPath(
            '$notePath${Editor.extension}',
          );
          if (noteId == null) continue;
          final updated = await client.updateLink(
            zoteroKey: item.key,
            noteId: noteId,
            includeNoteId: true,
          );
          if (!mounted) continue;
          setState(() {
            _items = _items
                .map(
                  (existing) => existing.key == item.key
                      ? existing.copyWith(
                          noteId: updated.noteId,
                          status: updated.status,
                          updatedAt: updated.updatedAt,
                        )
                      : existing,
                )
                .toList(growable: false);
          });
        } on PapersException catch (e) {
          // 404 means no Zotero attachment or downloadable PDF URL; skip quietly.
          if (e.statusCode != 404) {
            debugPrint('Auto-import failed for ${item.key}: ${e.message}');
          }
        } catch (e) {
          debugPrint('Auto-import failed for ${item.key}: $e');
        } finally {
          if (tempPdf != null) {
            unawaited(tempPdf.delete().catchError((_) => tempPdf!));
          }
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _autoImporting = false;
          _autoImportingKey = null;
          _autoImportLabel = null;
        });
      }
    }
  }

  Future<void> _cycleStatus(PaperItem item) async {
    final client = _client;
    if (client == null) return;
    final nextStatus = item.status.next();
    setState(() {
      _items = _items
          .map((i) => i.key == item.key ? i.copyWith(status: nextStatus) : i)
          .toList(growable: false);
    });
    try {
      final updated = await client.updateLink(
        zoteroKey: item.key,
        status: nextStatus,
      );
      if (!mounted) return;
      setState(() {
        _items = _items
            .map(
              (i) => i.key == item.key
                  ? i.copyWith(
                      status: updated.status,
                      noteId: updated.noteId,
                      updatedAt: updated.updatedAt,
                    )
                  : i,
            )
            .toList(growable: false);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _items = _items
            .map((i) => i.key == item.key ? item : i)
            .toList(growable: false);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('ステータスの更新に失敗しました: $e')),
      );
    }
  }

  Future<void> _openOrImportPaper(PaperItem item) async {
    if (_busyImporting) return;
    if (_autoImportingKey == item.key) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('「${item.title}」は自動取り込み中です')),
      );
      return;
    }

    final existingPath = _resolveLocalNotePath(item);
    if (existingPath != null) {
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => Editor(path: existingPath)),
      );
      return;
    }

    final client = _client;
    if (client == null) return;

    setState(() => _busyImporting = true);
    String? pdfFilePath;
    File? downloadedTempFile;
    try {
      final pdfFile = await client.downloadPdfToTempFile(item.key);
      downloadedTempFile = pdfFile;
      pdfFilePath = pdfFile.path;
    } on PapersException catch (e) {
      if (e.statusCode == 404 && mounted) {
        setState(() => _busyImporting = false);
        pdfFilePath = await _promptPickLocalPdf(item);
        if (pdfFilePath == null) return;
        setState(() => _busyImporting = true);
      } else {
        if (mounted) {
          setState(() => _busyImporting = false);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('PDF の取得に失敗しました: ${e.message}')),
          );
        }
        return;
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busyImporting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('PDF の取得に失敗しました: $e')),
        );
      }
      return;
    }

    try {
      await FileManager.createFolder('/Papers');
      final notePath = _buildUniquePaperPath(item);
      final noteId = await WorkersSyncService.instance.ensureNoteIdForPath(
        '$notePath${Editor.extension}',
      );
      if (noteId != null) {
        final updated = await client.updateLink(
          zoteroKey: item.key,
          noteId: noteId,
          includeNoteId: true,
        );
        if (mounted) {
          setState(() {
            _items = _items
                .map(
                  (i) => i.key == item.key
                      ? i.copyWith(
                          noteId: updated.noteId,
                          status: updated.status,
                          updatedAt: updated.updatedAt,
                        )
                      : i,
                )
                .toList(growable: false);
          });
        }
      }

      if (!mounted) return;
      setState(() => _busyImporting = false);
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => Editor(path: notePath, pdfPath: pdfFilePath),
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busyImporting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('ノートの作成に失敗しました: $e')),
        );
      }
    } finally {
      if (downloadedTempFile != null) {
        unawaited(
          downloadedTempFile.delete().catchError((_) => downloadedTempFile!),
        );
      }
    }
  }

  String _buildUniquePathForName(String rawName) {
    final baseName = _sanitizeFileName(rawName);
    final candidate = '/Papers/$baseName';
    if (!FileManager.doesFileExist('$candidate${Editor.extension}')) {
      return candidate;
    }
    var i = 2;
    while (FileManager.doesFileExist('$candidate ($i)${Editor.extension}')) {
      i++;
    }
    return '$candidate ($i)';
  }

  Future<void> _bulkImportLocalPdfs() async {
    if (_busyImporting) return;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    final validFiles = files.where((f) => f.path != null).toList();
    if (validFiles.isEmpty) return;

    setState(() {
      _busyImporting = true;
      _importStatusText = 'PDF をまとめて取り込み中... (0 / ${validFiles.length})';
    });

    var succeeded = 0;
    var failed = 0;
    var zoteroFailed = 0;
    final client = _client;
    try {
      await FileManager.createFolder('/Papers');
      for (var i = 0; i < validFiles.length; i++) {
        final file = validFiles[i];
        final nameWithoutExt = p.basenameWithoutExtension(file.name);
        if (mounted) {
          setState(() {
            _importStatusText =
                'メタデータ取得・取り込み中... (${i + 1} / ${validFiles.length})\n$nameWithoutExt';
          });
        }
        try {
          var targetName = nameWithoutExt;
          PaperItem? createdItem;

          if (client != null) {
            final ids = await extractPaperIdentifiers(
              pdfPath: file.path!,
              filename: file.name,
            );
            try {
              createdItem = await client.createItem(
                filename: file.name,
                arxivId: ids.arxivId,
                doi: ids.doi,
                title: ids.title,
                collection: _selectedCollection,
              );
              final yearPrefix = createdItem.year.isNotEmpty
                  ? '${createdItem.year}_'
                  : '';
              targetName = '$yearPrefix${createdItem.title}';
            } catch (_) {
              // If Zotero registration fails, still import locally.
              zoteroFailed++;
            }
          }

          final notePath = _buildUniquePathForName(targetName);
          final ok = await importPdfFileToSaberNote(
            pdfPath: file.path!,
            notePath: notePath,
          );
          if (ok) {
            if (client != null && createdItem != null) {
              final noteId = await WorkersSyncService.instance
                  .ensureNoteIdForPath('$notePath${Editor.extension}');
              if (noteId != null) {
                try {
                  await client.updateLink(
                    zoteroKey: createdItem.key,
                    noteId: noteId,
                    includeNoteId: true,
                  );
                } catch (_) {
                  // Link can be updated on next sync.
                }
              }
            }
            succeeded++;
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _busyImporting = false;
          _importStatusText = 'PDF を取り込み中...';
        });
        final zoteroNote = zoteroFailed > 0
            ? '（うち $zoteroFailed 件は Zotero 登録失敗）'
            : '';
        final msg = failed == 0
            ? '$succeeded 件の論文を /Papers/ に取り込みました$zoteroNote'
            : '$succeeded 件成功 / $failed 件失敗しました$zoteroNote';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
        if (succeeded > 0 && client != null) {
          unawaited(_loadItems());
        }
      }
    }
  }

  Future<String?> _promptPickLocalPdf(PaperItem item) async {
    final shouldPick = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Zotero に PDF がありません'),
        content: Text(
          '「${item.title}」には Zotero ストレージ上の PDF が見つかりませんでした。\n端末内の PDF を選んで取り込みますか？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('PDF を選ぶ'),
          ),
        ],
      ),
    );
    if (shouldPick != true) return null;

    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    return result.isEmpty ? null : result.first.path;
  }

  Color _statusColor(ColorScheme scheme, PaperStatus status) => switch (status) {
    PaperStatus.unread => scheme.surfaceContainerHighest,
    PaperStatus.reading => scheme.primaryContainer,
    PaperStatus.done => scheme.tertiaryContainer,
  };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _totalResults > 0 ? 'Papers ($_totalResults)' : 'Papers (Zotero)',
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.upload_file),
            tooltip: 'PDF をまとめて取り込む',
            onPressed: _busyImporting ? null : _bulkImportLocalPdfs,
          ),
          if (_client != null)
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: '更新',
              onPressed: _loading ? null : _loadInitial,
            ),
        ],
      ),
      body: _client == null
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  '先に設定画面で Workers Sync を接続してください。',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : Stack(
              children: [
                Column(
                  children: [
                    if (_autoImporting) ...[
                      const LinearProgressIndicator(minHeight: 2),
                      if (_autoImportLabel != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 4,
                          ),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              _autoImportLabel!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: TextField(
                        controller: _searchController,
                        onChanged: _onSearchChanged,
                        onSubmitted: (_) => _loadItems(),
                        decoration: InputDecoration(
                          hintText: 'タイトル・著者・タグで検索...',
                          prefixIcon: const Icon(Icons.search),
                          suffixIcon: _searchController.text.isEmpty
                              ? null
                              : IconButton(
                                  icon: const Icon(Icons.clear),
                                  onPressed: () {
                                    _searchController.clear();
                                    _loadItems();
                                  },
                                ),
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        children: [
                          if (_collections.isNotEmpty)
                            Expanded(
                              child: DropdownButtonFormField<String?>(
                                initialValue: _selectedCollection,
                                isExpanded: true,
                                decoration: const InputDecoration(
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                  contentPadding: EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                ),
                                hint: const Text('すべてのコレクション'),
                                items: [
                                  const DropdownMenuItem<String?>(
                                    value: null,
                                    child: Text('すべてのコレクション'),
                                  ),
                                  ..._collections.map(
                                    (c) => DropdownMenuItem<String?>(
                                      value: c.key,
                                      child: Text(
                                        c.name,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ),
                                ],
                                onChanged: (value) {
                                  setState(() => _selectedCollection = value);
                                  _loadItems();
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Row(
                        spacing: 8,
                        children: [
                          ChoiceChip(
                            label: const Text('すべて'),
                            selected: _selectedStatus == null,
                            onSelected: (_) {
                              setState(() => _selectedStatus = null);
                              _loadItems();
                            },
                          ),
                          for (final status in PaperStatus.values)
                            ChoiceChip(
                              label: Text(status.label),
                              selected: _selectedStatus == status,
                              onSelected: (_) {
                                setState(() => _selectedStatus = status);
                                _loadItems();
                              },
                            ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: _loading
                          ? const Center(child: CircularProgressIndicator())
                          : _error != null
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  '読み込みエラー:\n$_error',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: scheme.error),
                                ),
                              ),
                            )
                          : _items.isEmpty
                          ? const Center(child: Text('該当する論文がありません'))
                          : ListView.separated(
                              itemCount: _items.length,
                              separatorBuilder: (_, _) =>
                                  const Divider(height: 1),
                              itemBuilder: (context, index) {
                                final item = _items[index];
                                final hasLocal =
                                    _resolveLocalNotePath(item) != null;
                                return ListTile(
                                  onTap: () => _openOrImportPaper(item),
                                  title: Text(
                                    item.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      if (item.subtitle.isNotEmpty)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 2,
                                          ),
                                          child: Text(
                                            item.subtitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      Padding(
                                        padding: const EdgeInsets.only(top: 4),
                                        child: Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              hasLocal
                                                  ? '● ノートあり'
                                                  : '○ 未取り込み',
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: hasLocal
                                                    ? scheme.primary
                                                    : scheme.outline,
                                              ),
                                            ),
                                            for (final tag in item.tags.take(3))
                                              Text(
                                                '#$tag',
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color:
                                                      scheme.onSurfaceVariant,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  trailing: ActionChip(
                                    label: Text(
                                      item.status.label,
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                    backgroundColor: _statusColor(
                                      scheme,
                                      item.status,
                                    ),
                                    onPressed: () => _cycleStatus(item),
                                  ),
                                );
                              },
                            ),
                    ),
                  ],
                ),
                if (_busyImporting)
                  ColoredBox(
                    color: scheme.scrim.withValues(alpha: 0.3),
                    child: Center(
                      child: Card(
                        child: Padding(
                          padding: const EdgeInsets.all(20),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const CircularProgressIndicator(),
                              const SizedBox(width: 16),
                              Flexible(child: Text(_importStatusText)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}
