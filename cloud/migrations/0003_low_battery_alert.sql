ALTER TABLE devices
ADD COLUMN battery_alerted INTEGER NOT NULL DEFAULT 0;

ALTER TABLE devices
ADD COLUMN battery_alerted_at TEXT;
