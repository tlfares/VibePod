-- A shared playlist: the payload is the JSON the app sent, the cover its JPEG.
CREATE TABLE IF NOT EXISTS shares (
  slug TEXT PRIMARY KEY,
  owner_hash TEXT NOT NULL,
  payload TEXT NOT NULL,
  cover BLOB,
  cover_version INTEGER NOT NULL DEFAULT 0,
  views INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  ip_hash TEXT
);
CREATE INDEX IF NOT EXISTS shares_ip ON shares (ip_hash, created_at);

-- Former slugs of a renamed link, so links already sent keep working.
CREATE TABLE IF NOT EXISTS aliases (
  old_slug TEXT PRIMARY KEY,
  slug TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS aliases_slug ON aliases (slug);

-- Song lookups that cost API quota (YouTube), shared by every data center.
CREATE TABLE IF NOT EXISTS lookups (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);

-- Song covers the owner picked instead of Spotify's, sent by the app.
CREATE TABLE IF NOT EXISTS track_covers (
  owner_hash TEXT NOT NULL,
  hash TEXT NOT NULL,
  data BLOB NOT NULL,
  PRIMARY KEY (owner_hash, hash)
);
CREATE INDEX IF NOT EXISTS track_covers_hash ON track_covers (hash);
