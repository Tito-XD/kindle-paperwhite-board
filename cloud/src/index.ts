type JsonObject = Record<string, unknown>;

interface FocusRule {
  id: string;
  text: string;
  start: string;
  end: string;
  enabled: boolean;
}

interface BoardConfig {
  title: string;
  rotation_minutes: number;
  weather_refresh_minutes: number;
  weather_enabled: boolean;
  location_name?: string;
  latitude?: number;
  longitude?: number;
  timezone?: string;
  focus_rules: FocusRule[];
}

interface MemoRow {
  id: string;
  text: string;
  priority: number;
  remind_at: string | null;
  expires_at: string | null;
  created_at: string;
  deleted_at: string | null;
}

interface EventRow {
  id: number;
  kind: string;
  payload_json: string;
  created_at: string;
}

interface SettingsRow {
  title: string;
  rotation_minutes: number;
  weather_refresh_minutes: number;
  weather_enabled: number;
  location_name: string | null;
  latitude: number | null;
  longitude: number | null;
  timezone: string | null;
  focus_rules_json: string;
}

interface TelegramMessage {
  message_id?: number;
  text?: string;
  chat?: { id?: number | string };
}

interface TelegramUpdate {
  update_id?: number;
  message?: TelegramMessage;
}

interface MemoInput {
  text: string;
  priority?: number;
  remind_at?: string | null;
  expires_at?: string | null;
  id?: string;
}

type TelegramSecretName = "TELEGRAM_BOT_TOKEN" | "TELEGRAM_CHAT_ID" | "TELEGRAM_WEBHOOK_SECRET";
type OptionalTelegramBindings = Partial<Record<TelegramSecretName, string>>;

const MAX_BODY_BYTES = 64 * 1024;
const LOW_BATTERY_THRESHOLD = 15;

export default {
  async fetch(request, env, ctx): Promise<Response> {
    const url = new URL(request.url);
    if (!url.pathname.startsWith("/api/")) {
      const response = await env.ASSETS.fetch(request);
      const headers = new Headers(response.headers);
      headers.set("Content-Security-Policy", "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'");
      headers.set("Referrer-Policy", "no-referrer");
      headers.set("X-Content-Type-Options", "nosniff");
      headers.set("X-Frame-Options", "DENY");
      return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
    }

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: apiHeaders() });
    }

    try {
      if (request.method === "GET" && url.pathname === "/api/v1/health") {
        return json({ ok: true, service: "kpw-board-cloud" });
      }

      if (request.method === "POST" && url.pathname === "/api/v1/telegram/webhook") {
        return await handleTelegramWebhook(request, env);
      }

      if (url.pathname.startsWith("/api/v1/device/")) {
        if (!await authorized(request, env.DEVICE_TOKEN)) return unauthorized();
        return await handleDevice(request, url, env, ctx);
      }

      if (!await authorized(request, env.ADMIN_TOKEN)) return unauthorized();

      if (request.method === "GET" && url.pathname === "/api/v1/state") {
        return json(await publicState(env));
      }
      if (request.method === "POST" && url.pathname === "/api/v1/message") {
        return await createMemo(request, env);
      }
      if (request.method === "DELETE" && url.pathname.startsWith("/api/v1/memos/")) {
        return await deleteMemo(decodeURIComponent(url.pathname.slice("/api/v1/memos/".length)), env);
      }
      if (request.method === "POST" && url.pathname === "/api/v1/config") {
        return await updateConfig(request, env);
      }
      if (request.method === "GET" && url.pathname === "/api/v1/integrations/telegram") {
        return json(await telegramIntegrationStatus(env));
      }
      if (request.method === "POST" && url.pathname === "/api/v1/integrations/telegram/webhook") {
        return await registerTelegramWebhook(request, env);
      }
      if (request.method === "DELETE" && url.pathname === "/api/v1/integrations/telegram/webhook") {
        return await removeTelegramWebhook(env);
      }
      return json({ error: "not found" }, 404);
    } catch (error) {
      const message = error instanceof Error ? error.message : "internal error";
      console.error(JSON.stringify({ message: "request failed", error: message, method: request.method, path: url.pathname }));
      const status = error instanceof Error && error.name === "BadRequest"
        ? 400
        : error instanceof Error && error.name === "ServiceUnavailable"
          ? 503
          : 500;
      return json({ error: message }, status);
    }
  },

  async scheduled(_controller, env, ctx): Promise<void> {
    ctx.waitUntil(cleanup(env));
  },
} satisfies ExportedHandler<Env>;

async function handleDevice(request: Request, url: URL, env: Env, ctx: ExecutionContext): Promise<Response> {
  if (request.method === "GET" && url.pathname === "/api/v1/device/sync") {
    const after = parseNonNegativeInteger(url.searchParams.get("after") ?? "0", "after");
    const deviceID = cleanDeviceID(url.searchParams.get("device_id") || env.DEVICE_ID);
    const [eventsResult, latestResult] = await env.DB.batch([
      env.DB.prepare(
        "SELECT id, kind, payload_json, created_at FROM events WHERE id > ?1 ORDER BY id ASC LIMIT 101",
      ).bind(after),
      env.DB.prepare("SELECT COALESCE(MAX(id), 0) AS revision FROM events"),
    ]);
    const rows = eventsResult.results as EventRow[];
    const selected = rows.slice(0, 100);
    const now = new Date().toISOString();
    await env.DB.prepare(
      `INSERT INTO devices (id, ack_event_id, last_seen_at, updated_at)
       VALUES (?1, 0, ?2, ?2)
       ON CONFLICT(id) DO UPDATE SET last_seen_at = excluded.last_seen_at, updated_at = excluded.updated_at`,
    ).bind(deviceID, now).run();
    return json({
      ok: true,
      revision: Number((latestResult.results[0] as { revision: number }).revision),
      next_cursor: selected.length ? selected[selected.length - 1].id : after,
      has_more: rows.length > 100,
      events: selected.map((event) => ({
        id: event.id,
        kind: event.kind,
        payload: safeJSON(event.payload_json, {}),
        created_at: normalizeEventTimestamp(event.created_at),
      })),
      server_time: now,
    });
  }

  if (request.method === "POST" && url.pathname === "/api/v1/device/ack") {
    const body = await readJSON(request);
    const deviceID = cleanDeviceID(optionalString(body.device_id) || env.DEVICE_ID);
    const cursor = parseNonNegativeInteger(body.cursor, "cursor");
    const battery = optionalBoundedInteger(body.battery, 0, 100, "battery");
    const charging = typeof body.charging === "boolean" ? body.charging : undefined;
    const serviceVersion = optionalString(body.service_version)?.slice(0, 40);
    const stateJSON = body.state === undefined ? undefined : JSON.stringify(body.state);
    if (stateJSON && byteLength(stateJSON) > MAX_BODY_BYTES) throw badRequest("state is too large");
    const now = new Date().toISOString();
    await env.DB.prepare(
      `INSERT INTO devices (id, ack_event_id, last_seen_at, battery, charging, service_version, state_json, updated_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?3)
       ON CONFLICT(id) DO UPDATE SET
         ack_event_id = MAX(devices.ack_event_id, excluded.ack_event_id),
         last_seen_at = excluded.last_seen_at,
         battery = COALESCE(excluded.battery, devices.battery),
         charging = COALESCE(excluded.charging, devices.charging),
         service_version = COALESCE(excluded.service_version, devices.service_version),
         state_json = COALESCE(excluded.state_json, devices.state_json),
         updated_at = excluded.updated_at`,
    ).bind(
      deviceID,
      cursor,
      now,
      battery ?? null,
      charging === undefined ? null : charging ? 1 : 0,
      serviceVersion ?? null,
      stateJSON ?? null,
    ).run();
    if (battery !== undefined && telegramConfigured(env)) {
      ctx.waitUntil(processLowBatteryAlert(env, deviceID).catch((error) => {
        console.error(JSON.stringify({
          message: "low battery alert failed",
          device_id: deviceID,
          error: error instanceof Error ? error.message : String(error),
        }));
      }));
    }
    return json({ ok: true, cursor, server_time: now });
  }

  return json({ error: "not found" }, 404);
}

async function processLowBatteryAlert(env: Env, deviceID: string): Promise<void> {
  const device = await env.DB.prepare(
    `SELECT battery, charging, battery_alerted
     FROM devices WHERE id = ?1`,
  ).bind(deviceID).first<{ battery: number | null; charging: number | null; battery_alerted: number }>();
  if (!device || device.battery === null) return;

  const charging = device.charging === 1;
  if (device.battery >= LOW_BATTERY_THRESHOLD || charging) {
    if (device.battery_alerted === 1) {
      await env.DB.prepare(
        "UPDATE devices SET battery_alerted = 0, battery_alerted_at = NULL WHERE id = ?1",
      ).bind(deviceID).run();
    }
    return;
  }

  const claimedAt = new Date().toISOString();
  const claim = await env.DB.prepare(
    `UPDATE devices
     SET battery_alerted = 1, battery_alerted_at = ?1
     WHERE id = ?2 AND battery_alerted = 0
       AND battery < ?3 AND COALESCE(charging, 0) = 0`,
  ).bind(claimedAt, deviceID, LOW_BATTERY_THRESHOLD).run();
  if (Number(claim.meta.changes || 0) !== 1) return;

  try {
    const integration = telegramSecrets(env);
    await telegramAPI(integration.botToken, "sendMessage", {
      chat_id: integration.chatID,
      text: `🔋 Tito KPW Board 电量提醒\nKindle 当前电量 ${device.battery}%，请及时充电。`,
    });
    console.log(JSON.stringify({
      message: "low battery alert sent",
      device_id: deviceID,
      battery: device.battery,
    }));
  } catch (error) {
    await env.DB.prepare(
      `UPDATE devices
       SET battery_alerted = 0, battery_alerted_at = NULL
       WHERE id = ?1 AND battery_alerted_at = ?2`,
    ).bind(deviceID, claimedAt).run();
    throw error;
  }
}

async function handleTelegramWebhook(request: Request, env: Env): Promise<Response> {
  const integration = telegramSecrets(env);
  const providedSecret = request.headers.get("X-Telegram-Bot-Api-Secret-Token") || "";
  if (!await secureEqual(providedSecret, integration.webhookSecret)) return unauthorized();

  const update = await readJSON(request) as TelegramUpdate;
  const message = update.message;
  const chatID = message?.chat?.id === undefined ? "" : String(message.chat.id);
  if (!message?.text || !chatID || !await secureEqual(chatID, integration.chatID)) {
    return json({ ok: true, ignored: true });
  }

  const command = parseTelegramCommand(message.text);
  const updateID = parseNonNegativeInteger(update.update_id, "update_id");
  let reply: string;

  switch (command.kind) {
    case "memo": {
      const result = await insertMemo({
        id: `telegram-${updateID}`,
        text: command.text,
        priority: command.priority,
        remind_at: command.remindAt ? await nextReminderISO(command.remindAt, env) : null,
      }, env);
      const label = ["普通", "重要", "紧急"][result.memo.priority] || "普通";
      reply = `已保存到 Tito KPW Board\n优先级：${label}${result.memo.remind_at ? `\n提醒：${formatDateTime(result.memo.remind_at, (await loadConfig(env)).timezone)}` : ""}\nKindle 下次上线时同步。`;
      break;
    }
    case "focus": {
      const current = await loadConfig(env);
      const id = `telegram-${updateID}`;
      if (!current.focus_rules.some((rule) => rule.id === id)) {
        if (current.focus_rules.length >= 20) throw badRequest("焦点规则已达到 20 条上限");
        current.focus_rules.push({ id, text: command.text, start: command.start, end: command.end, enabled: true });
        await persistConfig(current, env);
      }
      reply = `焦点规则已保存\n${command.start}–${command.end} · ${command.text}`;
      break;
    }
    case "status": {
      const board = await publicState(env) as Record<string, unknown>;
      const device = board.device as Record<string, unknown> | null;
      reply = device
        ? `Tito KPW Board\n电量：${device.battery ?? "—"}%\n最后在线：${formatDateTime(String(device.last_seen_at || ""), (board.config as BoardConfig).timezone)}\n待同步：${board.pending_events ?? 0}`
        : "Tito KPW Board\nKindle 尚未上报设备状态。";
      break;
    }
    case "help":
      reply = telegramHelp();
      break;
    default:
      reply = `没有识别这条指令。\n\n${telegramHelp()}`;
  }

  await telegramAPI(integration.botToken, "sendMessage", { chat_id: chatID, text: reply });
  return json({ ok: true });
}

type TelegramCommand =
  | { kind: "memo"; text: string; priority: number; remindAt?: string }
  | { kind: "focus"; text: string; start: string; end: string }
  | { kind: "status" }
  | { kind: "help" }
  | { kind: "unknown" };

function parseTelegramCommand(raw: string): TelegramCommand {
  const text = raw.trim();
  const matched = text.match(/^\/(memo|important|urgent|remind|focus|board|help)(?:@[A-Za-z0-9_]+)?(?:\s+([\s\S]*))?$/i);
  if (!matched) return { kind: "unknown" };
  const name = matched[1].toLowerCase();
  const rest = (matched[2] || "").trim();
  if (name === "board") return { kind: "status" };
  if (name === "help") return { kind: "help" };
  if (name === "focus") {
    const focus = rest.match(/^([0-2]\d:[0-5]\d)\s*[-–—]\s*([0-2]\d:[0-5]\d)\s+([\s\S]+)$/);
    const focusText = focus?.[3].trim() || "";
    if (!focus || !focusText || focus[1] === focus[2] || !validClock(focus[1]) || !validClock(focus[2])) return { kind: "unknown" };
    return { kind: "focus", start: focus[1], end: focus[2], text: focusText.slice(0, 80) };
  }
  if (name === "remind") {
    const reminder = rest.match(/^([0-2]\d:[0-5]\d)\s+([\s\S]+)$/);
    if (!reminder || !validClock(reminder[1])) return { kind: "unknown" };
    return { kind: "memo", text: reminder[2].trim(), priority: 1, remindAt: reminder[1] };
  }
  if (!rest) return { kind: "unknown" };
  return { kind: "memo", text: rest, priority: name === "urgent" ? 2 : name === "important" ? 1 : 0 };
}

function telegramHelp(): string {
  return [
    "可用指令：",
    "/memo 内容 — 普通备忘",
    "/important 内容 — 重要提示",
    "/urgent 内容 — 紧急黑底提示",
    "/remind 18:30 内容 — 下次到点提醒",
    "/focus 07:00-08:30 内容 — 定时焦点",
    "/board — Kindle 状态",
  ].join("\n");
}

function telegramSecrets(env: Env): { botToken: string; chatID: string; webhookSecret: string } {
  const bindings = optionalTelegramBindings(env);
  const botToken = bindings.TELEGRAM_BOT_TOKEN?.trim() || "";
  const chatID = bindings.TELEGRAM_CHAT_ID?.trim() || "";
  const webhookSecret = bindings.TELEGRAM_WEBHOOK_SECRET?.trim() || "";
  if (!botToken || !chatID || !webhookSecret) throw serviceUnavailable("Telegram secrets are not fully configured");
  if (!/^[A-Za-z0-9_-]{1,256}$/.test(webhookSecret)) throw serviceUnavailable("TELEGRAM_WEBHOOK_SECRET has an invalid format");
  return { botToken, chatID, webhookSecret };
}

function telegramConfigured(env: Env): boolean {
  const bindings = optionalTelegramBindings(env);
  return Boolean(bindings.TELEGRAM_BOT_TOKEN?.trim() && bindings.TELEGRAM_CHAT_ID?.trim() && bindings.TELEGRAM_WEBHOOK_SECRET?.trim());
}

async function telegramIntegrationStatus(env: Env): Promise<JsonObject> {
  const bindings = optionalTelegramBindings(env);
  if (!telegramConfigured(env)) return { ok: true, configured: false, webhook: null };
  if (!/^[A-Za-z0-9_-]{1,256}$/.test(bindings.TELEGRAM_WEBHOOK_SECRET?.trim() || "")) {
    return {
      ok: true,
      configured: false,
      configuration_error: "TELEGRAM_WEBHOOK_SECRET 只能包含字母、数字、下划线和短横线",
      webhook: null,
    };
  }
  const integration = telegramSecrets(env);
  const info = await telegramAPI(integration.botToken, "getWebhookInfo", {});
  const webhook = (info.result || {}) as Record<string, unknown>;
  return {
    ok: true,
    configured: true,
    webhook: {
      url: webhook.url || "",
      pending_update_count: webhook.pending_update_count || 0,
      last_error_message: webhook.last_error_message || "",
    },
  };
}

function optionalTelegramBindings(env: Env): OptionalTelegramBindings {
  return env as Env & OptionalTelegramBindings;
}

async function registerTelegramWebhook(request: Request, env: Env): Promise<Response> {
  const integration = telegramSecrets(env);
  const url = new URL(request.url);
  const webhookURL = `${url.origin}/api/v1/telegram/webhook`;
  await telegramAPI(integration.botToken, "setWebhook", {
    url: webhookURL,
    secret_token: integration.webhookSecret,
    allowed_updates: ["message"],
    drop_pending_updates: false,
  });
  await telegramAPI(integration.botToken, "setMyCommands", {
    commands: [
      { command: "memo", description: "添加普通备忘" },
      { command: "important", description: "添加重要提示" },
      { command: "urgent", description: "添加紧急提示" },
      { command: "remind", description: "按时间提醒" },
      { command: "focus", description: "添加定时焦点" },
      { command: "board", description: "查看 Kindle 状态" },
      { command: "help", description: "查看指令说明" },
    ],
  });
  return json({ ok: true, webhook_url: webhookURL });
}

async function removeTelegramWebhook(env: Env): Promise<Response> {
  const integration = telegramSecrets(env);
  await telegramAPI(integration.botToken, "deleteWebhook", { drop_pending_updates: false });
  return json({ ok: true });
}

async function telegramAPI(botToken: string, method: string, body: JsonObject): Promise<Record<string, unknown>> {
  const response = await fetch(`https://api.telegram.org/bot${botToken}/${method}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const result = await response.json() as Record<string, unknown>;
  if (!response.ok || result.ok !== true) throw new Error(`Telegram ${method} failed: ${String(result.description || response.status)}`);
  return result;
}

async function nextReminderISO(clock: string, env: Env): Promise<string> {
  const config = await loadConfig(env);
  const timezone = config.timezone || "Asia/Shanghai";
  let formatter: Intl.DateTimeFormat;
  try {
    formatter = new Intl.DateTimeFormat("en-CA", {
      timeZone: timezone,
      year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
    });
  } catch {
    throw badRequest("看板时区无效，请先在网页设置正确时区");
  }
  const now = new Date();
  const parts = dateParts(formatter, now);
  const [hour, minute] = clock.split(":").map(Number);
  let localDate = { year: parts.year, month: parts.month, day: parts.day, hour, minute };
  let candidate = localDateToUTC(localDate, timezone);
  if (candidate.getTime() <= now.getTime()) {
    const tomorrow = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + 1));
    localDate = { year: tomorrow.getUTCFullYear(), month: tomorrow.getUTCMonth() + 1, day: tomorrow.getUTCDate(), hour, minute };
    candidate = localDateToUTC(localDate, timezone);
  }
  return candidate.toISOString();
}

function dateParts(formatter: Intl.DateTimeFormat, date: Date): { year: number; month: number; day: number; hour: number; minute: number } {
  const values: Record<string, number> = {};
  for (const part of formatter.formatToParts(date)) if (part.type !== "literal") values[part.type] = Number(part.value);
  return { year: values.year, month: values.month, day: values.day, hour: values.hour, minute: values.minute };
}

function localDateToUTC(local: { year: number; month: number; day: number; hour: number; minute: number }, timezone: string): Date {
  const desired = Date.UTC(local.year, local.month - 1, local.day, local.hour, local.minute);
  let candidate = new Date(desired);
  const formatter = new Intl.DateTimeFormat("en-CA", {
    timeZone: timezone,
    year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
  });
  for (let iteration = 0; iteration < 2; iteration += 1) {
    const actual = dateParts(formatter, candidate);
    const actualAsUTC = Date.UTC(actual.year, actual.month - 1, actual.day, actual.hour, actual.minute);
    candidate = new Date(candidate.getTime() + desired - actualAsUTC);
  }
  return candidate;
}

function formatDateTime(value: string, timezone = "Asia/Shanghai"): string {
  if (!value || Number.isNaN(Date.parse(value))) return "—";
  try {
    return new Intl.DateTimeFormat("zh-CN", { timeZone: timezone, month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(new Date(value));
  } catch {
    return new Date(value).toISOString();
  }
}

function validClock(value: string): boolean {
  return /^([01]\d|2[0-3]):[0-5]\d$/.test(value);
}

async function createMemo(request: Request, env: Env): Promise<Response> {
  const body = await readJSON(request);
  const result = await insertMemo({
    text: requiredString(body.text, "text"),
    priority: optionalBoundedInteger(body.priority, 0, 2, "priority"),
    remind_at: optionalISODate(body.remind_at, "remind_at"),
    expires_at: optionalISODate(body.expires_at, "expires_at"),
  }, env);
  return json({ ok: true, ...result }, result.existing ? 200 : 201);
}

async function insertMemo(input: MemoInput, env: Env): Promise<{ memo: Omit<MemoRow, "deleted_at">; revision: number; existing: boolean }> {
  const text = requiredString(input.text, "text").trim();
  if (!text) throw badRequest("text is required");
  if ([...text].length > 2000) throw badRequest("text is too long");
  const priority = optionalBoundedInteger(input.priority, 0, 2, "priority") ?? 0;
  const remindAt = optionalISODate(input.remind_at, "remind_at");
  const expiresAt = optionalISODate(input.expires_at, "expires_at");
  if (expiresAt && new Date(expiresAt).getTime() <= Date.now()) throw badRequest("expires_at must be in the future");
  if (remindAt && expiresAt && expiresAt <= remindAt) throw badRequest("expires_at must be after remind_at");

  const id = input.id || crypto.randomUUID();
  if (!/^[a-zA-Z0-9_-]{1,100}$/.test(id)) throw badRequest("invalid memo id");
  const existing = await env.DB.prepare(
    `SELECT id, text, priority, remind_at, expires_at, created_at
     FROM memos WHERE id = ?1`,
  ).bind(id).first<Omit<MemoRow, "deleted_at">>();
  if (existing) {
    const latest = await env.DB.prepare("SELECT COALESCE(MAX(id), 0) AS revision FROM events").first<{ revision: number }>();
    return { memo: existing, revision: Number(latest?.revision || 0), existing: true };
  }

  const createdAt = new Date().toISOString();
  const memo = {
    id,
    text,
    priority,
    remind_at: remindAt,
    expires_at: expiresAt,
    created_at: createdAt,
  };
  const results = await env.DB.batch([
    env.DB.prepare(
      `INSERT INTO memos (id, text, priority, remind_at, expires_at, created_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6)`,
    ).bind(memo.id, memo.text, memo.priority, memo.remind_at, memo.expires_at, memo.created_at),
    env.DB.prepare("INSERT INTO events (kind, payload_json, created_at) VALUES ('memo.upsert', ?1, ?2)")
      .bind(JSON.stringify({ memo }), createdAt),
  ]);
  return { memo, revision: Number(results[1].meta.last_row_id), existing: false };
}

async function deleteMemo(id: string, env: Env): Promise<Response> {
  if (!id || id.length > 100) throw badRequest("invalid memo id");
  const existing = await env.DB.prepare("SELECT id FROM memos WHERE id = ?1 AND deleted_at IS NULL").bind(id).first();
  if (!existing) return json({ error: "memo not found" }, 404);
  const now = new Date().toISOString();
  const results = await env.DB.batch([
    env.DB.prepare("UPDATE memos SET deleted_at = ?1 WHERE id = ?2 AND deleted_at IS NULL").bind(now, id),
    env.DB.prepare("INSERT INTO events (kind, payload_json, created_at) VALUES ('memo.delete', ?1, ?2)")
      .bind(JSON.stringify({ id }), now),
  ]);
  return json({ ok: true, id, revision: Number(results[1].meta.last_row_id) });
}

async function updateConfig(request: Request, env: Env): Promise<Response> {
  const body = await readJSON(request);
  const current = await loadConfig(env);
  const config: BoardConfig = {
    title: body.title === undefined ? current.title : requiredString(body.title, "title").trim().slice(0, 32),
    rotation_minutes: body.rotation_minutes === undefined
      ? current.rotation_minutes
      : requiredBoundedInteger(body.rotation_minutes, 1, 1440, "rotation_minutes"),
    weather_refresh_minutes: body.weather_refresh_minutes === undefined
      ? current.weather_refresh_minutes
      : requiredBoundedInteger(body.weather_refresh_minutes, 10, 1440, "weather_refresh_minutes"),
    weather_enabled: body.weather_enabled === undefined ? current.weather_enabled : Boolean(body.weather_enabled),
    location_name: body.location_name === undefined ? current.location_name : optionalString(body.location_name)?.slice(0, 80),
    latitude: body.latitude === undefined ? current.latitude : optionalNumber(body.latitude, -90, 90, "latitude"),
    longitude: body.longitude === undefined ? current.longitude : optionalNumber(body.longitude, -180, 180, "longitude"),
    timezone: body.timezone === undefined ? current.timezone : optionalString(body.timezone)?.slice(0, 80),
    focus_rules: body.focus_rules === undefined ? current.focus_rules : validateFocusRules(body.focus_rules),
  };
  if (!config.title) throw badRequest("title is required");

  const revision = await persistConfig(config, env);
  return json({ ok: true, config, revision });
}

async function persistConfig(config: BoardConfig, env: Env): Promise<number> {
  const now = new Date().toISOString();
  const results = await env.DB.batch([
    env.DB.prepare(
      `UPDATE settings SET title = ?1, rotation_minutes = ?2, weather_refresh_minutes = ?3,
       weather_enabled = ?4, location_name = ?5, latitude = ?6, longitude = ?7, timezone = ?8,
       focus_rules_json = ?9, updated_at = ?10 WHERE id = 1`,
    ).bind(
      config.title,
      config.rotation_minutes,
      config.weather_refresh_minutes,
      config.weather_enabled ? 1 : 0,
      config.location_name ?? null,
      config.latitude ?? null,
      config.longitude ?? null,
      config.timezone ?? null,
      JSON.stringify(config.focus_rules),
      now,
    ),
    env.DB.prepare("INSERT INTO events (kind, payload_json, created_at) VALUES ('config.replace', ?1, ?2)")
      .bind(JSON.stringify({ config }), now),
  ]);
  return Number(results[1].meta.last_row_id);
}

async function publicState(env: Env): Promise<JsonObject> {
  const now = new Date().toISOString();
  const [memosResult, deviceResult, revisionResult] = await env.DB.batch([
    env.DB.prepare(
      `SELECT id, text, priority, remind_at, expires_at, created_at, deleted_at
       FROM memos WHERE deleted_at IS NULL AND (expires_at IS NULL OR expires_at > ?1)
       ORDER BY priority DESC, created_at DESC LIMIT 200`,
    ).bind(now),
    env.DB.prepare(
      `SELECT id, ack_event_id, last_seen_at, battery, charging, service_version, state_json
       FROM devices WHERE id = ?1`,
    ).bind(env.DEVICE_ID),
    env.DB.prepare("SELECT COALESCE(MAX(id), 0) AS revision FROM events"),
  ]);
  const revision = Number((revisionResult.results[0] as { revision: number }).revision);
  const device = deviceResult.results[0] as Record<string, unknown> | undefined;
  const ack = Number(device?.ack_event_id ?? 0);
  return {
    ok: true,
    revision,
    pending_events: Math.max(0, revision - ack),
    config: await loadConfig(env),
    memos: memosResult.results as MemoRow[],
    device: device
      ? {
          ...device,
          charging: device.charging === null ? null : Boolean(device.charging),
          state: typeof device.state_json === "string" ? safeJSON(device.state_json, null) : null,
          state_json: undefined,
        }
      : null,
    server_time: now,
  };
}

async function loadConfig(env: Env): Promise<BoardConfig> {
  const row = await env.DB.prepare(
    `SELECT title, rotation_minutes, weather_refresh_minutes, weather_enabled,
     location_name, latitude, longitude, timezone, focus_rules_json FROM settings WHERE id = 1`,
  ).first<SettingsRow>();
  if (!row) throw new Error("settings row is missing; apply D1 migrations");
  return {
    title: row.title,
    rotation_minutes: row.rotation_minutes,
    weather_refresh_minutes: row.weather_refresh_minutes,
    weather_enabled: Boolean(row.weather_enabled),
    location_name: row.location_name ?? undefined,
    latitude: row.latitude ?? undefined,
    longitude: row.longitude ?? undefined,
    timezone: row.timezone ?? undefined,
    focus_rules: validateFocusRules(safeJSON(row.focus_rules_json, [])),
  };
}

async function cleanup(env: Env): Promise<void> {
  const now = new Date().toISOString();
  const expired = await env.DB.prepare(
    "SELECT id FROM memos WHERE deleted_at IS NULL AND expires_at IS NOT NULL AND expires_at <= ?1 LIMIT 100",
  ).bind(now).all<{ id: string }>();
  if (expired.results.length) {
    const statements: D1PreparedStatement[] = [];
    for (const memo of expired.results) {
      statements.push(env.DB.prepare("UPDATE memos SET deleted_at = ?1 WHERE id = ?2").bind(now, memo.id));
      statements.push(
        env.DB.prepare("INSERT INTO events (kind, payload_json, created_at) VALUES ('memo.delete', ?1, ?2)")
          .bind(JSON.stringify({ id: memo.id }), now),
      );
    }
    await env.DB.batch(statements);
  }
  await env.DB.prepare(
    `DELETE FROM events WHERE created_at < datetime('now', '-90 days')
     AND id <= COALESCE((SELECT MIN(ack_event_id) FROM devices), 0)`,
  ).run();
}

function validateFocusRules(value: unknown): FocusRule[] {
  if (!Array.isArray(value) || value.length > 20) throw badRequest("focus_rules must be an array with at most 20 rules");
  return value.map((raw, index) => {
    if (!raw || typeof raw !== "object") throw badRequest(`focus_rules[${index}] is invalid`);
    const rule = raw as Record<string, unknown>;
    const text = requiredString(rule.text, `focus_rules[${index}].text`).trim();
    const start = requiredString(rule.start, `focus_rules[${index}].start`);
    const end = requiredString(rule.end, `focus_rules[${index}].end`);
    if (!text || [...text].length > 80) throw badRequest(`focus_rules[${index}].text is invalid`);
    if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(start) || !/^([01]\d|2[0-3]):[0-5]\d$/.test(end) || start === end) {
      throw badRequest(`focus_rules[${index}] has an invalid time window`);
    }
    return {
      id: optionalString(rule.id)?.slice(0, 64) || `rule-${index + 1}`,
      text,
      start,
      end,
      enabled: rule.enabled === undefined ? true : Boolean(rule.enabled),
    };
  });
}

async function readJSON(request: Request): Promise<Record<string, unknown>> {
  const declaredLength = Number(request.headers.get("Content-Length") || "0");
  if (Number.isFinite(declaredLength) && declaredLength > MAX_BODY_BYTES) throw badRequest("request body is too large");
  const text = await readTextLimited(request, MAX_BODY_BYTES);
  try {
    const parsed: unknown = JSON.parse(text || "{}");
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("object required");
    return parsed as Record<string, unknown>;
  } catch {
    throw badRequest("invalid JSON body");
  }
}

async function readTextLimited(request: Request, maximumBytes: number): Promise<string> {
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maximumBytes) {
      await reader.cancel();
      throw badRequest("request body is too large");
    }
    chunks.push(value);
  }
  const combined = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(combined);
}

async function authorized(request: Request, expected: string): Promise<boolean> {
  // An unconfigured Worker must not accept empty credentials.
  if (!expected?.trim()) return false;
  const raw = request.headers.get("Authorization") || request.headers.get("X-KPW-Token") || "";
  const provided = raw.startsWith("Bearer ") ? raw.slice(7) : raw;
  return secureEqual(provided, expected);
}

async function secureEqual(left: string, right: string): Promise<boolean> {
  const encoder = new TextEncoder();
  const [leftHash, rightHash] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(left)),
    crypto.subtle.digest("SHA-256", encoder.encode(right)),
  ]);
  return crypto.subtle.timingSafeEqual(leftHash, rightHash);
}

function cleanDeviceID(value: string): string {
  const trimmed = value.trim();
  if (!/^[a-zA-Z0-9_-]{1,64}$/.test(trimmed)) throw badRequest("invalid device_id");
  return trimmed;
}

function requiredString(value: unknown, field: string): string {
  if (typeof value !== "string") throw badRequest(`${field} must be a string`);
  return value;
}

function optionalString(value: unknown): string | undefined {
  if (value === undefined || value === null || value === "") return undefined;
  if (typeof value !== "string") throw badRequest("expected a string");
  return value;
}

function optionalNumber(value: unknown, min: number, max: number, field: string): number | undefined {
  if (value === undefined || value === null || value === "") return undefined;
  const number = Number(value);
  if (!Number.isFinite(number) || number < min || number > max) throw badRequest(`${field} is invalid`);
  return number;
}

function requiredBoundedInteger(value: unknown, min: number, max: number, field: string): number {
  const number = Number(value);
  if (!Number.isInteger(number) || number < min || number > max) throw badRequest(`${field} is invalid`);
  return number;
}

function optionalBoundedInteger(value: unknown, min: number, max: number, field: string): number | undefined {
  if (value === undefined || value === null || value === "") return undefined;
  return requiredBoundedInteger(value, min, max, field);
}

function parseNonNegativeInteger(value: unknown, field: string): number {
  const number = Number(value);
  if (!Number.isSafeInteger(number) || number < 0) throw badRequest(`${field} is invalid`);
  return number;
}

function optionalISODate(value: unknown, field: string): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string" || Number.isNaN(Date.parse(value))) throw badRequest(`${field} is invalid`);
  return new Date(value).toISOString();
}

function safeJSON<T>(value: string, fallback: T): T {
  try {
    return JSON.parse(value) as T;
  } catch {
    return fallback;
  }
}

function normalizeEventTimestamp(value: string): string {
  const trimmed = value.trim();
  if (/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?$/.test(trimmed)) {
    return `${trimmed.replace(" ", "T")}Z`;
  }
  return trimmed;
}

function byteLength(value: string): number {
  return new TextEncoder().encode(value).length;
}

function badRequest(message: string): Error {
  const error = new Error(message);
  error.name = "BadRequest";
  return error;
}

function serviceUnavailable(message: string): Error {
  const error = new Error(message);
  error.name = "ServiceUnavailable";
  return error;
}

function apiHeaders(): HeadersInit {
  return {
    "Access-Control-Allow-Headers": "Authorization, Content-Type, X-KPW-Token",
    "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
    "Cache-Control": "no-store",
    "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
  };
}

function json(body: unknown, status = 200): Response {
  return Response.json(body, { status, headers: apiHeaders() });
}

function unauthorized(): Response {
  return json({ error: "unauthorized" }, 401);
}
