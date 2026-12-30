import { runNightlyArchive } from './archive';
import { authenticateDevice } from './auth';
import { handleGetAsset, handlePutAsset } from './routes/assets';
import {
  handleDeleteNote,
  handleGetChanges,
  handleGetNote,
  handleListNotes,
  handlePutNote,
} from './routes/notes';
import {
  handleCreateZoteroItem,
  handleGetZoteroPdf,
  handleListZoteroCollections,
  handleListZoteroItems,
  handlePutZoteroLink,
} from './routes/zotero';
import type { Env } from './types';

export { SyncHub } from './sync_hub';

const NOTE_ROUTE_RE = /^\/notes\/([^/]+)$/;
const ASSET_ROUTE_RE = /^\/notes\/([^/]+)\/assets\/([^/]+)$/;
const ZOTERO_PDF_ROUTE_RE = /^\/zotero\/items\/([^/]+)\/pdf$/;
const ZOTERO_LINK_ROUTE_RE = /^\/zotero\/links\/([^/]+)$/;

function safeDecodeURIComponent(value: string): string | null {
  try {
    return decodeURIComponent(value);
  } catch {
    return null;
  }
}

const ALLOWED_CORS_ORIGINS = new Set([
  'https://saber.toolzukan.com',
]);

function isAllowedOrigin(origin: string | null): string | null {
  if (!origin) return null;
  if (ALLOWED_CORS_ORIGINS.has(origin)) return origin;
  if (/^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(origin)) return origin;
  return null;
}

function withCorsHeaders(response: Response, origin: string | null): Response {
  const allowed = isAllowedOrigin(origin);
  if (!allowed) return response;
  // WebSocket upgrade responses (101) cannot be cloned cleanly with new Headers.
  if (response.status === 101) return response;
  const headers = new Headers(response.headers);
  headers.set('Access-Control-Allow-Origin', allowed);
  headers.set('Vary', 'Origin');
  headers.set(
    'Access-Control-Expose-Headers',
    'X-Content-SHA256, X-Storage-Source, X-Zotero-Pdf-Source, X-Zotero-Attachment-Key',
  );
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

function handleCorsPreflight(origin: string | null): Response {
  const allowed = isAllowedOrigin(origin);
  if (!allowed) return new Response(null, { status: 403 });
  return new Response(null, {
    status: 204,
    headers: {
      'Access-Control-Allow-Origin': allowed,
      'Access-Control-Allow-Methods': 'GET, PUT, POST, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': 'Authorization, Content-Type, X-Content-SHA256',
      'Access-Control-Max-Age': '86400',
      'Vary': 'Origin',
    },
  });
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const origin = request.headers.get('Origin');
    if (request.method === 'OPTIONS') {
      return handleCorsPreflight(origin);
    }

    const response = await handleRequest(request, env);
    return withCorsHeaders(response, origin);
  },

  async scheduled(
    _controller: ScheduledController,
    env: Env,
    ctx: ExecutionContext,
  ): Promise<void> {
    ctx.waitUntil(runNightlyArchive(env));
  },
} satisfies ExportedHandler<Env>;

async function handleRequest(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const { pathname } = url;
    const method = request.method;

    // Public health check
    if (method === 'GET' && pathname === '/health') {
      return Response.json({
        ok: true,
        service: 'saber-sync-server',
        phase: 'phase1-mvp-api',
      });
    }

    // All other routes require a valid, non-revoked device bearer token
    const auth = await authenticateDevice(request, env);
    if ('response' in auth) {
      return auth.response;
    }

    if (method === 'GET' && pathname === '/me') {
      return Response.json({
        deviceId: auth.device.deviceId,
        name: auth.device.name,
      });
    }

    if (method === 'GET' && pathname === '/ws') {
      if (!env.SYNC_HUB) {
        return Response.json(
          { error: 'Durable Object binding (SYNC_HUB) is not configured' },
          { status: 503 },
        );
      }
      if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') {
        return Response.json({ error: 'Expected WebSocket upgrade' }, { status: 426 });
      }
      const id = env.SYNC_HUB.idFromName('primary');
      const stub = env.SYNC_HUB.get(id);
      const headers = new Headers(request.headers);
      headers.set('X-Device-Id', auth.device.deviceId);
      return stub.fetch(new Request(request.url, { headers }));
    }

    if (method === 'GET' && pathname === '/changes') {
      return handleGetChanges(url, env);
    }

    if (method === 'GET' && pathname === '/notes') {
      return handleListNotes(url, env);
    }

    if (method === 'GET' && pathname === '/zotero/collections') {
      return handleListZoteroCollections(env);
    }

    if (method === 'GET' && pathname === '/zotero/items') {
      return handleListZoteroItems(url, env);
    }

    if (method === 'POST' && pathname === '/zotero/items') {
      return handleCreateZoteroItem(request, env);
    }

    const zoteroPdfMatch = pathname.match(ZOTERO_PDF_ROUTE_RE);
    if (zoteroPdfMatch) {
      const zoteroKey = safeDecodeURIComponent(zoteroPdfMatch[1]);
      if (zoteroKey === null) {
        return Response.json({ error: 'Invalid URL encoding' }, { status: 400 });
      }
      if (method === 'GET') {
        return handleGetZoteroPdf(zoteroKey, env);
      }
      return Response.json({ error: 'Method Not Allowed' }, { status: 405 });
    }

    const zoteroLinkMatch = pathname.match(ZOTERO_LINK_ROUTE_RE);
    if (zoteroLinkMatch) {
      const zoteroKey = safeDecodeURIComponent(zoteroLinkMatch[1]);
      if (zoteroKey === null) {
        return Response.json({ error: 'Invalid URL encoding' }, { status: 400 });
      }
      if (method === 'PUT') {
        return handlePutZoteroLink(zoteroKey, request, env);
      }
      return Response.json({ error: 'Method Not Allowed' }, { status: 405 });
    }

    if (method === 'POST' && pathname === '/admin/archive') {
      const rawMaxAge = url.searchParams.get('maxAgeHours');
      const parsedMaxAge = rawMaxAge !== null ? Number(rawMaxAge) : undefined;
      if (
        parsedMaxAge !== undefined &&
        (!Number.isFinite(parsedMaxAge) || parsedMaxAge < 0)
      ) {
        return Response.json(
          { error: 'Invalid maxAgeHours query parameter' },
          { status: 400 },
        );
      }
      const summary = await runNightlyArchive(env, {
        archiveAfterHoursOverride: parsedMaxAge,
      });
      return Response.json(summary, {
        status: summary.failures.length > 0 ? 500 : 200,
      });
    }

    const assetMatch = pathname.match(ASSET_ROUTE_RE);
    if (assetMatch) {
      const noteId = safeDecodeURIComponent(assetMatch[1]);
      const assetKey = safeDecodeURIComponent(assetMatch[2]);
      if (noteId === null || assetKey === null) {
        return Response.json({ error: 'Invalid URL encoding' }, { status: 400 });
      }
      if (method === 'PUT') {
        return handlePutAsset(noteId, assetKey, request, env, auth.device);
      }
      if (method === 'GET') {
        return handleGetAsset(noteId, assetKey, env);
      }
      return Response.json({ error: 'Method Not Allowed' }, { status: 405 });
    }

    const noteMatch = pathname.match(NOTE_ROUTE_RE);
    if (noteMatch) {
      const noteId = safeDecodeURIComponent(noteMatch[1]);
      if (noteId === null) {
        return Response.json({ error: 'Invalid URL encoding' }, { status: 400 });
      }
      if (method === 'GET') {
        return handleGetNote(noteId, env);
      }
      if (method === 'PUT') {
        return handlePutNote(noteId, request, env, auth.device);
      }
      if (method === 'DELETE') {
        return handleDeleteNote(noteId, env, auth.device);
      }
      return Response.json({ error: 'Method Not Allowed' }, { status: 405 });
    }

    return Response.json({ error: 'Not Found' }, { status: 404 });
}
