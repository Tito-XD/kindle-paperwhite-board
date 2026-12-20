UPDATE settings
SET title = 'Tito KPW Board',
    updated_at = CURRENT_TIMESTAMP
WHERE id = 1
  AND title IN ('TITO / BOARD', 'TITO KPW BOARD', 'KPW Board');

INSERT INTO events (kind, payload_json, created_at)
SELECT
  'config.replace',
  json_object(
    'config', json_object(
      'title', title,
      'rotation_minutes', rotation_minutes,
      'weather_refresh_minutes', weather_refresh_minutes,
      'weather_enabled', CASE WHEN weather_enabled = 1 THEN json('true') ELSE json('false') END,
      'location_name', location_name,
      'latitude', latitude,
      'longitude', longitude,
      'timezone', timezone,
      'focus_rules', json(focus_rules_json)
    )
  ),
  CURRENT_TIMESTAMP
FROM settings
WHERE id = 1;
