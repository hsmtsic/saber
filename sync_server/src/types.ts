export interface Env {
  DB?: D1Database;
  NOTES_BUCKET?: R2Bucket;
  SYNC_HUB?: DurableObjectNamespace;

  // Phase 3: Google Drive OAuth (set via `wrangler secret put`)
  GOOGLE_CLIENT_ID?: string;
  GOOGLE_CLIENT_SECRET?: string;
  GOOGLE_REFRESH_TOKEN?: string;
  GOOGLE_DRIVE_FOLDER_ID?: string;

  // Optional failure alert webhook (e.g. Discord webhook URL)
  ALERT_WEBHOOK_URL?: string;

  // Optional archive age threshold in hours (default: 48)
  ARCHIVE_AFTER_HOURS?: string;

  // Phase 4: Zotero Web API v3 (set via `wrangler secret put`)
  ZOTERO_USER_ID?: string;
  ZOTERO_API_KEY?: string;
}

export interface AuthenticatedDevice {
  deviceId: string;
  name: string;
}
