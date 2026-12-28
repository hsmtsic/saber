enum PaperStatus {
  unread('unread', '未読'),
  reading('reading', '読書中'),
  done('done', '読了');

  const PaperStatus(this.apiValue, this.label);

  final String apiValue;
  final String label;

  PaperStatus next() => switch (this) {
    PaperStatus.unread => PaperStatus.reading,
    PaperStatus.reading => PaperStatus.done,
    PaperStatus.done => PaperStatus.unread,
  };

  static PaperStatus fromApi(String? value) => switch (value) {
    'reading' => PaperStatus.reading,
    'done' => PaperStatus.done,
    _ => PaperStatus.unread,
  };
}

class PaperCollection {
  const PaperCollection({
    required this.key,
    required this.name,
    this.parentCollection,
  });

  final String key;
  final String name;
  final String? parentCollection;

  factory PaperCollection.fromJson(Map<String, dynamic> json) =>
      PaperCollection(
        key: json['key'] as String,
        name: (json['name'] as String?) ?? (json['key'] as String),
        parentCollection: json['parentCollection'] as String?,
      );
}

class PaperItem {
  const PaperItem({
    required this.key,
    required this.itemType,
    required this.title,
    required this.authors,
    required this.year,
    required this.venue,
    this.doi,
    this.url,
    this.tags = const [],
    this.collections = const [],
    this.noteId,
    this.status = PaperStatus.unread,
    this.updatedAt,
    // Extension fields reserved for future full-text search & LLM summaries.
    this.abstractText,
    this.summary,
  });

  final String key;
  final String itemType;
  final String title;
  final String authors;
  final String year;
  final String venue;
  final String? doi;
  final String? url;
  final List<String> tags;
  final List<String> collections;
  final String? noteId;
  final PaperStatus status;
  final int? updatedAt;
  final String? abstractText;
  final String? summary;

  PaperItem copyWith({
    String? noteId,
    PaperStatus? status,
    int? updatedAt,
    String? summary,
  }) => PaperItem(
    key: key,
    itemType: itemType,
    title: title,
    authors: authors,
    year: year,
    venue: venue,
    doi: doi,
    url: url,
    tags: tags,
    collections: collections,
    noteId: noteId ?? this.noteId,
    status: status ?? this.status,
    updatedAt: updatedAt ?? this.updatedAt,
    abstractText: abstractText,
    summary: summary ?? this.summary,
  );

  String get subtitle {
    final parts = <String>[
      if (authors.isNotEmpty) authors,
      if (year.isNotEmpty) year,
      if (venue.isNotEmpty) venue,
    ];
    return parts.join(' · ');
  }

  factory PaperItem.fromJson(Map<String, dynamic> json) => PaperItem(
    key: json['key'] as String,
    itemType: (json['itemType'] as String?) ?? 'document',
    title: (json['title'] as String?) ?? '(Untitled)',
    authors: (json['authors'] as String?) ?? '',
    year: (json['year'] as String?) ?? '',
    venue: (json['venue'] as String?) ?? '',
    doi: json['doi'] as String?,
    url: json['url'] as String?,
    tags:
        (json['tags'] as List<dynamic>?)
            ?.whereType<String>()
            .toList(growable: false) ??
        const [],
    collections:
        (json['collections'] as List<dynamic>?)
            ?.whereType<String>()
            .toList(growable: false) ??
        const [],
    noteId: json['noteId'] as String?,
    status: PaperStatus.fromApi(json['status'] as String?),
    updatedAt: (json['updatedAt'] as num?)?.toInt(),
    abstractText: json['abstract'] as String?,
    summary: json['summary'] as String?,
  );
}

class PaperListPage {
  const PaperListPage({
    required this.items,
    required this.totalResults,
    required this.start,
    required this.limit,
  });

  final List<PaperItem> items;
  final int totalResults;
  final int start;
  final int limit;

  factory PaperListPage.fromJson(Map<String, dynamic> json) => PaperListPage(
    items: (json['items'] as List<dynamic>)
        .map((e) => PaperItem.fromJson(e as Map<String, dynamic>))
        .toList(growable: false),
    totalResults: (json['totalResults'] as num?)?.toInt() ?? 0,
    start: (json['start'] as num?)?.toInt() ?? 0,
    limit: (json['limit'] as num?)?.toInt() ?? 50,
  );
}

class PapersException implements Exception {
  const PapersException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => 'PapersException($statusCode): $message';
}
