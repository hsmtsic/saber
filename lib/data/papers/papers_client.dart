import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:saber/data/papers/paper_models.dart';

/// Client for the Zotero / papers proxy endpoints on `sync_server`.
///
/// Reuses the existing Workers Sync base URL and device bearer token so
/// Zotero credentials never live on client devices. Designed with clean
/// extension points for future full-text search and LLM summary endpoints.
class PapersClient {
  PapersClient({
    required Uri baseUrl,
    required String deviceToken,
    http.Client? httpClient,
    Duration requestTimeout = const Duration(seconds: 20),
    Duration pdfTimeout = const Duration(seconds: 90),
  }) : _baseUrl = _normalizeBaseUrl(baseUrl),
       _deviceToken = deviceToken,
       _http = httpClient ?? http.Client(),
       _requestTimeout = requestTimeout,
       _pdfTimeout = pdfTimeout;

  final Uri _baseUrl;
  final String _deviceToken;
  final http.Client _http;
  final Duration _requestTimeout;
  final Duration _pdfTimeout;

  static Uri _normalizeBaseUrl(Uri uri) {
    final normalizedPath = uri.path.endsWith('/')
        ? uri.path.substring(0, uri.path.length - 1)
        : uri.path;
    return uri.replace(path: normalizedPath);
  }

  Uri _uri(String path, [Map<String, String>? query]) => _baseUrl.replace(
    path: '${_baseUrl.path}$path',
    queryParameters: query != null && query.isNotEmpty ? query : null,
  );

  Map<String, String> _headers({Map<String, String>? extra}) => {
    'Authorization': 'Bearer $_deviceToken',
    ...?extra,
  };

  void close() => _http.close();

  Never _throwForStatus(http.Response res) {
    var message = res.reasonPhrase ?? 'Request failed';
    try {
      final decoded = jsonDecode(res.body);
      if (decoded is Map<String, dynamic> && decoded['error'] is String) {
        message = decoded['error'] as String;
      }
    } catch (_) {
      if (res.body.isNotEmpty) message = res.body;
    }
    throw PapersException(res.statusCode, message);
  }

  Future<List<PaperCollection>> listCollections() async {
    final res = await _http
        .get(_uri('/zotero/collections'), headers: _headers())
        .timeout(_requestTimeout);
    if (res.statusCode != 200) _throwForStatus(res);
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    return (json['collections'] as List<dynamic>)
        .map((e) => PaperCollection.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  Future<PaperListPage> listItems({
    String? query,
    String? collection,
    PaperStatus? status,
    int limit = 50,
    int start = 0,
  }) async {
    final params = <String, String>{
      'limit': '$limit',
      'start': '$start',
    };
    if (query != null && query.trim().isNotEmpty) {
      params['q'] = query.trim();
    }
    if (collection != null && collection.isNotEmpty) {
      params['collection'] = collection;
    }
    if (status != null) {
      params['status'] = status.apiValue;
    }

    final res = await _http
        .get(_uri('/zotero/items', params), headers: _headers())
        .timeout(_requestTimeout);
    if (res.statusCode != 200) _throwForStatus(res);
    return PaperListPage.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }

  /// Downloads the paper's PDF attachment from Zotero to a local temp file.
  Future<File> downloadPdfToTempFile(String zoteroKey) async {
    final res = await _http
        .get(
          _uri('/zotero/items/${Uri.encodeComponent(zoteroKey)}/pdf'),
          headers: _headers(),
        )
        .timeout(_pdfTimeout);
    if (res.statusCode != 200) _throwForStatus(res);

    final safeKey = zoteroKey.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final file = File('${Directory.systemTemp.path}/saber_paper_$safeKey.pdf');
    await file.writeAsBytes(res.bodyBytes, flush: true);
    return file;
  }

  /// Resolves metadata via arXiv / Crossref DOI (or fallback filename/title),
  /// creates the item in Zotero, and links it to [noteId] when provided.
  Future<PaperItem> createItem({
    required String filename,
    String? arxivId,
    String? doi,
    String? title,
    String? noteId,
    String? collection,
  }) async {
    final res = await _http
        .post(
          _uri('/zotero/items'),
          headers: _headers(extra: {'Content-Type': 'application/json'}),
          body: jsonEncode({
            'filename': filename,
            if (arxivId != null && arxivId.isNotEmpty) 'arxivId': arxivId,
            if (doi != null && doi.isNotEmpty) 'doi': doi,
            if (title != null && title.isNotEmpty) 'title': title,
            if (noteId != null && noteId.isNotEmpty) 'noteId': noteId,
            if (collection != null && collection.isNotEmpty)
              'collection': collection,
          }),
        )
        .timeout(_requestTimeout);
    if (res.statusCode != 200 && res.statusCode != 201) _throwForStatus(res);
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    return PaperItem.fromJson(json['item'] as Map<String, dynamic>);
  }

  Future<({String zoteroKey, String? noteId, PaperStatus status, int updatedAt})>
  updateLink({
    required String zoteroKey,
    String? noteId,
    bool includeNoteId = false,
    PaperStatus? status,
  }) async {
    final body = <String, dynamic>{
      if (includeNoteId) 'noteId': noteId,
      if (status != null) 'status': status.apiValue,
    };

    final res = await _http
        .put(
          _uri('/zotero/links/${Uri.encodeComponent(zoteroKey)}'),
          headers: _headers(extra: {'Content-Type': 'application/json'}),
          body: jsonEncode(body),
        )
        .timeout(_requestTimeout);
    if (res.statusCode != 200) _throwForStatus(res);
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    final link = json['link'] as Map<String, dynamic>;
    return (
      zoteroKey: link['zoteroKey'] as String,
      noteId: link['noteId'] as String?,
      status: PaperStatus.fromApi(link['status'] as String?),
      updatedAt: (link['updatedAt'] as num).toInt(),
    );
  }
}
