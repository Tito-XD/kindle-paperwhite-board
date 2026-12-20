PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS settings (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  title TEXT NOT NULL DEFAULT 'Tito KPW Board',
  rotation_minutes INTEGER NOT NULL DEFAULT 5,
  weather_refresh_minutes INTEGER NOT NULL DEFAULT 30,
  weather_enabled INTEGER NOT NULL DEFAULT 1,
  location_name TEXT,
  latitude REAL,
  longitude REAL,
  timezone TEXT,
  focus_rules_json TEXT NOT NULL DEFAULT '[]',
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);

INSERT OR IGNORE INTO settings (
  id,
  focus_rules_json
) VALUES (
  1,
  '[{"id":"morning","text":"早上好","start":"07:00","end":"08:30","enabled":true},{"id":"evening","text":"今天辛苦了","start":"18:30","end":"19:30","enabled":true}]'
);

CREATE TABLE IF NOT EXISTS memos (
  id TEXT PRIMARY KEY,
  text TEXT NOT NULL,
  priority INTEGER NOT NULL DEFAULT 0 CHECK (priority BETWEEN 0 AND 2),
  remind_at TEXT,
  expires_at TEXT,
  created_at TEXT NOT NULL,
  deleted_at TEXT
);

CREATE INDEX IF NOT EXISTS idx_memos_visible
  ON memos(deleted_at, expires_at, created_at);

CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_events_created_at ON events(created_at);

CREATE TABLE IF NOT EXISTS devices (
  id TEXT PRIMARY KEY,
  ack_event_id INTEGER NOT NULL DEFAULT 0,
  last_seen_at TEXT,
  battery INTEGER,
  charging INTEGER,
  service_version TEXT,
  state_json TEXT,
  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
