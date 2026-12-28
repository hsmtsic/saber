import type { Env } from '../types';

const ZOTERO_API_BASE = 'https://api.zotero.org';
const VALID_STATUSES = new Set(['unread', 'reading', 'done']);

interface ZoteroLinkRow {
  zotero_key: string;
  note_id: string | null;
  status: string;
  updated_at: number;
}

interface ZoteroCreator {
  creatorType?: string;
  firstName?: string;
  lastName?: string;
  name?: string;
}

interface ZoteroRawItem {
  key: string;
  data?: {
    itemType?: string;
    title?: string;
    creators?: ZoteroCreator[];
    date?: string;
    publicationTitle?: string;
    conferenceName?: string;
    proceedingsTitle?: string;
    bookTitle?: string;
    DOI?: string;
    url?: string;
    tags?: Array<{ tag?: string }>;
    collections?: string[];
    contentType?: string;
    filename?: string;
    linkMode?: string;
    dateAdded?: string;
    dateModified?: string;
  };
}

interface ZoteroRawCollection {
  key: string;
  data?: {
    name?: string;
    parentCollection?: string | false;
  };
}

function getZoteroConfig(env: Env): { userId: string; apiKey: string } | Response {
  if (!env.ZOTERO_USER_ID || !env.ZOTERO_API_KEY) {
    return Response.json(
      { error: 'Zotero credentials are not configured on the server' },
      { status: 503 },
    );
  }
  return { userId: env.ZOTERO_USER_ID, apiKey: env.ZOTERO_API_KEY };
}

function zoteroHeaders(apiKey: string): HeadersInit {
  return {
    'Zotero-API-Key': apiKey,
    'Zotero-API-Version': '3',
  };
}

function formatCreators(creators?: ZoteroCreator[]): string {
  if (!creators || creators.length === 0) return '';
  const names = creators
    .filter((c) => !c.creatorType || c.creatorType === 'author')
    .map((c) => {
      if (c.name) return c.name;
      if (c.lastName) return c.lastName;
      return c.firstName ?? '';
    })
    .filter((n) => n.length > 0);
  if (names.length === 0) return '';
  if (names.length === 1) return names[0];
  if (names.length === 2) return `${names[0]} & ${names[1]}`;
  return `${names[0]} et al.`;
}

function extractYear(date?: string): string {
  if (!date) return '';
  const match = date.match(/\b(19|20)\d{2}\b/);
  return match ? match[0] : '';
}

function extractVenue(data: NonNullable<ZoteroRawItem['data']>): string {
  return (
    data.publicationTitle ||
    data.conferenceName ||
    data.proceedingsTitle ||
    data.bookTitle ||
    ''
  );
}

/**
 * GET /zotero/collections
 */
export async function handleListZoteroCollections(env: Env): Promise<Response> {
  const cfg = getZoteroConfig(env);
  if (cfg instanceof Response) return cfg;

  const res = await fetch(
    `${ZOTERO_API_BASE}/users/${encodeURIComponent(cfg.userId)}/collections?limit=100&sort=title`,
    { headers: zoteroHeaders(cfg.apiKey) },
  );
  if (!res.ok) {
    return Response.json(
      { error: `Zotero collections lookup failed (${res.status})` },
      { status: 502 },
    );
  }

  const raw = (await res.json()) as ZoteroRawCollection[];
  const collections = raw.map((c) => ({
    key: c.key,
    name: c.data?.name ?? c.key,
    parentCollection:
      typeof c.data?.parentCollection === 'string'
        ? c.data.parentCollection
        : null,
  }));

  return Response.json({ collections });
}

/**
 * GET /zotero/items?q=&collection=&status=&limit=50&start=0
 */
export async function handleListZoteroItems(url: URL, env: Env): Promise<Response> {
  const cfg = getZoteroConfig(env);
  if (cfg instanceof Response) return cfg;

  const q = url.searchParams.get('q')?.trim() ?? '';
  const collection = url.searchParams.get('collection')?.trim() ?? '';
  const statusFilter = url.searchParams.get('status')?.trim() ?? '';
  const limitRaw = Number(url.searchParams.get('limit') ?? '50');
  const startRaw = Number(url.searchParams.get('start') ?? '0');
  const limit = Number.isFinite(limitRaw)
    ? Math.max(1, Math.min(100, Math.floor(limitRaw)))
    : 50;
  const start = Number.isFinite(startRaw) ? Math.max(0, Math.floor(startRaw)) : 0;

  if (statusFilter && !VALID_STATUSES.has(statusFilter)) {
    return Response.json({ error: 'Invalid status filter' }, { status: 400 });
  }

  const params = new URLSearchParams({
    itemType: '-attachment || note',
    sort: 'dateModified',
    direction: 'desc',
    limit: String(limit),
    start: String(start),
  });
  if (q) params.set('q', q);

  let statusFilteredTotal: number | undefined;
  if (statusFilter === 'reading' || statusFilter === 'done') {
    if (!env.DB) {
      return Response.json({ items: [], totalResults: 0, start, limit });
    }
    const countRow = await env.DB.prepare(
      `SELECT COUNT(*) AS cnt FROM zotero_links WHERE status = ?`,
    )
      .bind(statusFilter)
      .first<{ cnt: number }>();
    statusFilteredTotal = countRow?.cnt ?? 0;

    const { results: keyRows } = await env.DB.prepare(
      `SELECT zotero_key
       FROM zotero_links
       WHERE status = ?
       ORDER BY updated_at DESC
       LIMIT ? OFFSET ?`,
    )
      .bind(statusFilter, limit, start)
      .all<{ zotero_key: string }>();

    if (keyRows.length === 0) {
      return Response.json({
        items: [],
        totalResults: statusFilteredTotal,
        start,
        limit,
      });
    }
    // Zotero API accepts up to 50 comma-separated itemKeys; offset is handled by D1.
    params.set('itemKey', keyRows.map((r) => r.zotero_key).slice(0, 50).join(','));
    params.set('start', '0');
    params.set('limit', '50');
  }

  const basePath = collection
    ? `/users/${encodeURIComponent(cfg.userId)}/collections/${encodeURIComponent(collection)}/items/top`
    : `/users/${encodeURIComponent(cfg.userId)}/items/top`;

  const res = await fetch(`${ZOTERO_API_BASE}${basePath}?${params.toString()}`, {
    headers: zoteroHeaders(cfg.apiKey),
  });
  if (!res.ok) {
    return Response.json(
      { error: `Zotero items lookup failed (${res.status})` },
      { status: 502 },
    );
  }

  const rawItems = (await res.json()) as ZoteroRawItem[];
  const totalResultsHeader = res.headers.get('Total-Results');
  const totalResults =
    statusFilteredTotal ??
    (totalResultsHeader ? Number(totalResultsHeader) : rawItems.length);

  const linksByKey = new Map<string, ZoteroLinkRow>();
  if (env.DB && rawItems.length > 0) {
    const placeholders = rawItems.map(() => '?').join(', ');
    const { results } = await env.DB.prepare(
      `SELECT zotero_key, note_id, status, updated_at
       FROM zotero_links
       WHERE zotero_key IN (${placeholders})`,
    )
      .bind(...rawItems.map((item) => item.key))
      .all<ZoteroLinkRow>();
    for (const row of results) {
      linksByKey.set(row.zotero_key, row);
    }
  }

  let items = rawItems
    .filter((item) => {
      const t = item.data?.itemType;
      return t !== 'attachment' && t !== 'note' && t !== 'annotation';
    })
    .map((item) => {
      const data = item.data ?? {};
      const link = linksByKey.get(item.key);
      return {
        key: item.key,
        itemType: data.itemType ?? 'document',
        title: data.title ?? '(Untitled)',
        authors: formatCreators(data.creators),
        year: extractYear(data.date),
        venue: extractVenue(data),
        doi: data.DOI ?? null,
        url: data.url ?? null,
        tags: (data.tags ?? [])
          .map((t) => t.tag ?? '')
          .filter((t) => t.length > 0),
        collections: data.collections ?? [],
        noteId: link?.note_id ?? null,
        status: link?.status ?? 'unread',
        updatedAt: link?.updated_at ?? null,
      };
    });

  if (statusFilter) {
    items = items.filter((item) => item.status === statusFilter);
  }

  return Response.json({
    items,
    totalResults,
    start,
    limit,
  });
}

/**
 * Tries to resolve a direct PDF URL from a Zotero parent item's arXiv ID,
 * arXiv URL, DOI, or direct `.pdf` URL (avoids consuming Zotero's 300 MB quota).
 */
async function tryFetchFallbackPdf(
  zoteroKey: string,
  cfg: { userId: string; apiKey: string },
): Promise<Response | null> {
  const itemRes = await fetch(
    `${ZOTERO_API_BASE}/users/${encodeURIComponent(cfg.userId)}/items/${encodeURIComponent(zoteroKey)}`,
    { headers: zoteroHeaders(cfg.apiKey) },
  );
  if (!itemRes.ok) return null;
  const item = (await itemRes.json()) as ZoteroRawItem & {
    data?: ZoteroRawItem['data'] & { archiveID?: string };
  };
  const data = item.data ?? {};
  const arxivId =
    extractArxivId(data.archiveID) ??
    extractArxivId(data.url) ??
    extractArxivId(data.DOI);

  const candidates: Array<{ url: string; source: 'arxiv' | 'url' }> = [];
  if (arxivId) {
    candidates.push({ url: `https://arxiv.org/pdf/${arxivId}.pdf`, source: 'arxiv' });
  }
  if (
    typeof data.url === 'string' &&
    /^https:\/\//i.test(data.url) &&
    data.url.toLowerCase().split('?')[0].endsWith('.pdf')
  ) {
    candidates.push({ url: data.url, source: 'url' });
  }

  for (const candidate of candidates) {
    try {
      const pdfRes = await fetch(candidate.url, {
        redirect: 'follow',
        headers: { 'User-Agent': 'saber-sync-server/1.0' },
      });
      if (!pdfRes.ok || !pdfRes.body) continue;
      const contentType = pdfRes.headers.get('Content-Type') ?? '';
      if (!contentType.toLowerCase().includes('pdf')) continue;

      const asciiFallback = `${zoteroKey.replace(/[^A-Za-z0-9._-]/g, '_')}.pdf`;
      return new Response(pdfRes.body, {
        status: 200,
        headers: {
          'Content-Type': 'application/pdf',
          'X-Zotero-Pdf-Source': candidate.source,
          'Content-Disposition': `inline; filename="${asciiFallback}"`,
        },
      });
    } catch {
      // Try next candidate
    }
  }
  return null;
}

/**
 * GET /zotero/items/:key/pdf
 * Streams the first PDF attachment belonging to the Zotero item, or falls back
 * to arXiv / direct HTTPS PDF URL from the parent item metadata.
 */
export async function handleGetZoteroPdf(zoteroKey: string, env: Env): Promise<Response> {
  const cfg = getZoteroConfig(env);
  if (cfg instanceof Response) return cfg;

  const childrenRes = await fetch(
    `${ZOTERO_API_BASE}/users/${encodeURIComponent(cfg.userId)}/items/${encodeURIComponent(zoteroKey)}/children`,
    { headers: zoteroHeaders(cfg.apiKey) },
  );
  if (!childrenRes.ok) {
    return Response.json(
      { error: `Zotero children lookup failed (${childrenRes.status})` },
      { status: childrenRes.status === 404 ? 404 : 502 },
    );
  }

  const children = (await childrenRes.json()) as ZoteroRawItem[];
  const pdfAttachment = children.find(
    (child) =>
      child.data?.itemType === 'attachment' &&
      (child.data?.contentType === 'application/pdf' ||
        child.data?.filename?.toLowerCase().endsWith('.pdf')),
  );

  if (pdfAttachment) {
    const fileRes = await fetch(
      `${ZOTERO_API_BASE}/users/${encodeURIComponent(cfg.userId)}/items/${encodeURIComponent(pdfAttachment.key)}/file`,
      {
        headers: zoteroHeaders(cfg.apiKey),
        redirect: 'follow',
      },
    );
    if (fileRes.ok && fileRes.body) {
      const filename = pdfAttachment.data?.filename ?? `${zoteroKey}.pdf`;
      const asciiFallback = `${zoteroKey.replace(/[^A-Za-z0-9._-]/g, '_')}.pdf`;
      return new Response(fileRes.body, {
        status: 200,
        headers: {
          'Content-Type': 'application/pdf',
          'X-Zotero-Attachment-Key': pdfAttachment.key,
          'X-Zotero-Pdf-Source': 'zotero',
          'Content-Disposition': `inline; filename="${asciiFallback}"; filename*=UTF-8''${encodeURIComponent(filename)}`,
        },
      });
    }
  }

  // Fallback: fetch directly from arXiv or HTTPS .pdf URL in item metadata.
  const fallback = await tryFetchFallbackPdf(zoteroKey, cfg);
  if (fallback) return fallback;

  return Response.json(
    { error: 'No PDF attachment or downloadable PDF URL found for this Zotero item' },
    { status: 404 },
  );
}

function extractArxivId(input?: string): string | null {
  if (!input) return null;
  const match = input.match(/\b(\d{4}\.\d{4,5})(?:v\d+)?\b/);
  return match ? match[1] : null;
}

function extractDoi(input?: string): string | null {
  if (!input) return null;
  const match = input.match(/\b(10\.\d{4,9}\/[-._;()/:A-Za-z0-9]+)\b/);
  return match ? match[1].replace(/[.,;)]+$/, '') : null;
}

function decodeXmlEntities(value: string): string {
  return value
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'");
}

interface ResolvedPaperMeta {
  itemType: string;
  title: string;
  creators: ZoteroCreator[];
  date: string;
  venue: string;
  doi: string;
  url: string;
  abstractNote: string;
}

async function lookupArxivMeta(arxivId: string): Promise<ResolvedPaperMeta | null> {
  try {
    const res = await fetch(
      `https://export.arxiv.org/api/query?id_list=${encodeURIComponent(arxivId)}`,
    );
    if (!res.ok) return null;
    const xml = await res.text();
    const entryMatch = xml.match(/<entry>([\s\S]*?)<\/entry>/);
    if (!entryMatch) return null;
    const entry = entryMatch[1];

    const titleMatch = entry.match(/<title>([\s\S]*?)<\/title>/);
    const title = titleMatch
      ? decodeXmlEntities(titleMatch[1]).replace(/\s+/g, ' ').trim()
      : '';
    if (!title || title.toLowerCase() === 'error') return null;

    const publishedMatch = entry.match(/<published>(\d{4}-\d{2}-\d{2})/);
    const date = publishedMatch ? publishedMatch[1] : '';

    const summaryMatch = entry.match(/<summary>([\s\S]*?)<\/summary>/);
    const abstractNote = summaryMatch
      ? decodeXmlEntities(summaryMatch[1]).replace(/\s+/g, ' ').trim()
      : '';

    const creators: ZoteroCreator[] = [];
    for (const m of entry.matchAll(/<author>\s*<name>([\s\S]*?)<\/name>/g)) {
      const fullName = decodeXmlEntities(m[1]).trim();
      const parts = fullName.split(/\s+/);
      if (parts.length >= 2) {
        creators.push({
          creatorType: 'author',
          firstName: parts.slice(0, -1).join(' '),
          lastName: parts[parts.length - 1],
        });
      } else if (fullName) {
        creators.push({ creatorType: 'author', name: fullName });
      }
    }

    return {
      itemType: 'preprint',
      title,
      creators,
      date,
      venue: 'arXiv',
      doi: `10.48550/arXiv.${arxivId}`,
      url: `https://arxiv.org/abs/${arxivId}`,
      abstractNote,
    };
  } catch {
    return null;
  }
}

async function lookupCrossrefMeta(doi: string): Promise<ResolvedPaperMeta | null> {
  try {
    const res = await fetch(
      `https://api.crossref.org/works/${encodeURIComponent(doi)}`,
      { headers: { 'User-Agent': 'saber-sync-server/1.0' } },
    );
    if (!res.ok) return null;
    const json = (await res.json()) as {
      message?: {
        title?: string[];
        author?: Array<{ given?: string; family?: string; name?: string }>;
        issued?: { 'date-parts'?: number[][] };
        'container-title'?: string[];
        URL?: string;
        abstract?: string;
      };
    };
    const msg = json.message;
    const title = msg?.title?.[0]?.replace(/\s+/g, ' ').trim() ?? '';
    if (!title) return null;

    const creators: ZoteroCreator[] = (msg?.author ?? []).map((a) => {
      if (a.family || a.given) {
        return {
          creatorType: 'author',
          firstName: a.given ?? '',
          lastName: a.family ?? '',
        };
      }
      return { creatorType: 'author', name: a.name ?? '' };
    });

    const dateParts = msg?.issued?.['date-parts']?.[0];
    const date = dateParts ? dateParts.join('-') : '';
    const venue = msg?.['container-title']?.[0] ?? '';
    const abstractNote = (msg?.abstract ?? '').replace(/<[^>]+>/g, '').trim();

    return {
      itemType: 'journalArticle',
      title,
      creators,
      date,
      venue,
      doi,
      url: msg?.URL ?? `https://doi.org/${doi}`,
      abstractNote,
    };
  } catch {
    return null;
  }
}

function tokenizeEnglishWords(value: string): Set<string> {
  const tokens = value
    .toLowerCase()
    .replace(/[^a-z0-9\s]/g, ' ')
    .split(/\s+/)
    .filter((w) => w.length >= 3);
  return new Set(tokens);
}

/**
 * Fallback bibliographic lookup via Crossref title search.
 * Requires strong token overlap so unrelated papers are never adopted.
 */
async function lookupCrossrefByTitle(rawQuery: string): Promise<ResolvedPaperMeta | null> {
  // Strip common `Author YYYY - Title` filename prefixes before querying.
  const cleanedQuery = rawQuery
    .replace(/\.pdf$/i, '')
    .replace(/[_]+/g, ' ')
    .replace(/^[A-Za-z][^0-9]{0,30}\b(?:19|20)\d{2}\b\s*[-–—:]\s*/, '')
    .trim();

  const queryTokens = tokenizeEnglishWords(cleanedQuery);
  if (queryTokens.size < 3) return null;

  try {
    const res = await fetch(
      `https://api.crossref.org/works?query.bibliographic=${encodeURIComponent(cleanedQuery)}&rows=1`,
      { headers: { 'User-Agent': 'saber-sync-server/1.0' } },
    );
    if (!res.ok) return null;
    const json = (await res.json()) as {
      message?: {
        items?: Array<{
          DOI?: string;
          title?: string[];
          author?: Array<{ given?: string; family?: string; name?: string }>;
          issued?: { 'date-parts'?: number[][] };
          'container-title'?: string[];
          URL?: string;
          abstract?: string;
        }>;
      };
    };
    const item = json.message?.items?.[0];
    const title = item?.title?.[0]?.replace(/\s+/g, ' ').trim() ?? '';
    if (!item || !title) return null;

    const titleTokens = tokenizeEnglishWords(title);
    if (titleTokens.size === 0) return null;
    let overlap = 0;
    for (const tok of queryTokens) {
      if (titleTokens.has(tok)) overlap++;
    }
    const queryCoverage = overlap / queryTokens.size;
    const titleCoverage = overlap / titleTokens.size;
    if (queryCoverage < 0.6 || titleCoverage < 0.6) return null;

    const creators: ZoteroCreator[] = (item.author ?? []).map((a) => {
      if (a.family || a.given) {
        return {
          creatorType: 'author',
          firstName: a.given ?? '',
          lastName: a.family ?? '',
        };
      }
      return { creatorType: 'author', name: a.name ?? '' };
    });

    const dateParts = item.issued?.['date-parts']?.[0];
    const date = dateParts ? dateParts.join('-') : '';
    const venue = item['container-title']?.[0] ?? '';
    const doi = item.DOI ?? '';
    const abstractNote = (item.abstract ?? '').replace(/<[^>]+>/g, '').trim();

    return {
      itemType: 'journalArticle',
      title,
      creators,
      date,
      venue,
      doi,
      url: item.URL ?? (doi ? `https://doi.org/${doi}` : ''),
      abstractNote,
    };
  } catch {
    return null;
  }
}

/**
 * POST /zotero/items
 * Resolves metadata from arXiv / Crossref DOI (or fallback title/filename),
 * creates the item in Zotero, and optionally links it in D1 `zotero_links`.
 */
export async function handleCreateZoteroItem(
  request: Request,
  env: Env,
): Promise<Response> {
  const cfg = getZoteroConfig(env);
  if (cfg instanceof Response) return cfg;

  let body: {
    filename?: unknown;
    arxivId?: unknown;
    doi?: unknown;
    title?: unknown;
    noteId?: unknown;
    collection?: unknown;
  };
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json({ error: 'Invalid JSON body' }, { status: 400 });
  }

  const filename = typeof body.filename === 'string' ? body.filename.trim() : '';
  const rawArxiv = typeof body.arxivId === 'string' ? body.arxivId.trim() : '';
  const rawDoi = typeof body.doi === 'string' ? body.doi.trim() : '';
  const rawTitle = typeof body.title === 'string' ? body.title.trim() : '';
  const noteId =
    typeof body.noteId === 'string' && body.noteId.trim().length > 0
      ? body.noteId.trim()
      : null;
  const collection =
    typeof body.collection === 'string' && body.collection.trim().length > 0
      ? body.collection.trim()
      : null;

  const arxivId = extractArxivId(rawArxiv) ?? extractArxivId(filename) ?? extractArxivId(rawDoi);
  const doi = extractDoi(rawDoi) ?? extractDoi(filename);

  const fallbackTitle =
    rawTitle ||
    filename.replace(/\.pdf$/i, '').replace(/[_]+/g, ' ').trim() ||
    'Untitled Paper';

  let resolved: ResolvedPaperMeta | null = null;
  if (arxivId) {
    resolved = await lookupArxivMeta(arxivId);
  }
  if (!resolved && doi) {
    resolved = await lookupCrossrefMeta(doi);
  }
  if (!resolved && fallbackTitle !== 'Untitled Paper') {
    resolved = await lookupCrossrefByTitle(fallbackTitle);
  }

  const meta: ResolvedPaperMeta = resolved ?? {
    itemType: 'document',
    title: fallbackTitle,
    creators: [],
    date: '',
    venue: '',
    doi: doi ?? '',
    url: '',
    abstractNote: '',
  };

  const zoteroPayload: Record<string, unknown> = {
    itemType: meta.itemType,
    title: meta.title,
    creators: meta.creators,
    date: meta.date,
    abstractNote: meta.abstractNote,
    url: meta.url,
    collections: collection ? [collection] : [],
  };
  if (meta.itemType === 'preprint') {
    zoteroPayload.repository = meta.venue;
    if (meta.doi) zoteroPayload.DOI = meta.doi;
    if (arxivId) zoteroPayload.archiveID = `arXiv:${arxivId}`;
  } else if (meta.itemType === 'journalArticle') {
    if (meta.venue) zoteroPayload.publicationTitle = meta.venue;
    if (meta.doi) zoteroPayload.DOI = meta.doi;
  }

  const createRes = await fetch(
    `${ZOTERO_API_BASE}/users/${encodeURIComponent(cfg.userId)}/items`,
    {
      method: 'POST',
      headers: {
        ...zoteroHeaders(cfg.apiKey),
        'Content-Type': 'application/json',
      },
      body: JSON.stringify([zoteroPayload]),
    },
  );
  if (!createRes.ok) {
    const errText = await createRes.text().catch(() => '');
    return Response.json(
      {
        error: `Zotero item creation failed (${createRes.status})${errText ? `: ${errText.slice(0, 200)}` : ''}`,
      },
      { status: createRes.status === 403 ? 403 : 502 },
    );
  }

  const createJson = (await createRes.json()) as {
    successful?: Record<string, ZoteroRawItem>;
  };
  const created = createJson.successful?.['0'];
  if (!created?.key) {
    return Response.json(
      { error: 'Zotero did not return a created item key' },
      { status: 502 },
    );
  }

  const now = Date.now();
  if (env.DB) {
    await env.DB.prepare(
      `INSERT INTO zotero_links (zotero_key, note_id, status, updated_at)
       VALUES (?, ?, 'unread', ?)
       ON CONFLICT(zotero_key) DO UPDATE SET
         note_id = COALESCE(excluded.note_id, zotero_links.note_id),
         updated_at = excluded.updated_at`,
    )
      .bind(created.key, noteId, now)
      .run();
  }

  return Response.json(
    {
      item: {
        key: created.key,
        itemType: meta.itemType,
        title: meta.title,
        authors: formatCreators(meta.creators),
        year: extractYear(meta.date),
        venue: meta.venue,
        doi: meta.doi || null,
        url: meta.url || null,
        tags: [],
        collections: collection ? [collection] : [],
        noteId,
        status: 'unread',
        updatedAt: now,
      },
    },
    { status: 201 },
  );
}

/**
 * PUT /zotero/links/:key
 * Body: { noteId?: string | null, status?: 'unread' | 'reading' | 'done' }
 */
export async function handlePutZoteroLink(
  zoteroKey: string,
  request: Request,
  env: Env,
): Promise<Response> {
  if (!env.DB) {
    return Response.json({ error: 'D1 database is not configured' }, { status: 503 });
  }

  let body: { noteId?: unknown; status?: unknown };
  try {
    body = (await request.json()) as { noteId?: unknown; status?: unknown };
  } catch {
    return Response.json({ error: 'Invalid JSON body' }, { status: 400 });
  }

  const existing = await env.DB.prepare(
    `SELECT zotero_key, note_id, status, updated_at
     FROM zotero_links
     WHERE zotero_key = ?`,
  )
    .bind(zoteroKey)
    .first<ZoteroLinkRow>();

  let nextNoteId = existing?.note_id ?? null;
  if ('noteId' in body) {
    if (body.noteId === null) {
      nextNoteId = null;
    } else if (typeof body.noteId === 'string' && body.noteId.length > 0) {
      nextNoteId = body.noteId;
    } else {
      return Response.json({ error: 'Invalid noteId' }, { status: 400 });
    }
  }

  let nextStatus = existing?.status ?? 'unread';
  if ('status' in body) {
    if (typeof body.status === 'string' && VALID_STATUSES.has(body.status)) {
      nextStatus = body.status;
    } else {
      return Response.json({ error: 'Invalid status' }, { status: 400 });
    }
  }

  const now = Date.now();
  await env.DB.prepare(
    `INSERT INTO zotero_links (zotero_key, note_id, status, updated_at)
     VALUES (?, ?, ?, ?)
     ON CONFLICT(zotero_key) DO UPDATE SET
       note_id = excluded.note_id,
       status = excluded.status,
       updated_at = excluded.updated_at`,
  )
    .bind(zoteroKey, nextNoteId, nextStatus, now)
    .run();

  return Response.json({
    link: {
      zoteroKey,
      noteId: nextNoteId,
      status: nextStatus,
      updatedAt: now,
    },
  });
}
