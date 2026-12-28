-- Phase 4: Zotero paper metadata links (PDFs and handwriting stay in Saber/R2/Drive)
CREATE TABLE IF NOT EXISTS zotero_links (
  zotero_key TEXT PRIMARY KEY,
  note_id TEXT,
  status TEXT NOT NULL DEFAULT 'unread' CHECK (status IN ('unread', 'reading', 'done')),
  updated_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_zotero_links_note_id ON zotero_links (note_id);
CREATE INDEX IF NOT EXISTS idx_zotero_links_status ON zotero_links (status);
