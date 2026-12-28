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
 * GET /zotero/items/:key/pdf
 * Streams the first PDF attachment belonging to the Zotero item, if available.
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

  if (!pdfAttachment) {
    return Response.json(
      { error: 'No PDF attachment found for this Zotero item' },
      { status: 404 },
    );
  }

  const fileRes = await fetch(
    `${ZOTERO_API_BASE}/users/${encodeURIComponent(cfg.userId)}/items/${encodeURIComponent(pdfAttachment.key)}/file`,
    {
      headers: zoteroHeaders(cfg.apiKey),
      redirect: 'follow',
    },
  );
  if (!fileRes.ok || !fileRes.body) {
    return Response.json(
      { error: `PDF file is not available in Zotero storage (${fileRes.status})` },
      { status: fileRes.status === 404 ? 404 : 502 },
    );
  }

  const filename = pdfAttachment.data?.filename ?? `${zoteroKey}.pdf`;
  const asciiFallback = `${zoteroKey.replace(/[^A-Za-z0-9._-]/g, '_')}.pdf`;
  return new Response(fileRes.body, {
    status: 200,
    headers: {
      'Content-Type': 'application/pdf',
      'X-Zotero-Attachment-Key': pdfAttachment.key,
      'Content-Disposition': `inline; filename="${asciiFallback}"; filename*=UTF-8''${encodeURIComponent(filename)}`,
    },
  });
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
