-- A static, read-only display. The bridge only writes an atomic RAM snapshot.
local BB = require("ffi/blitbuffer")
local Calendar = require("calendar")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local Icon = require("ui/widget/iconwidget")
local Alert = require("inkalert")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBox = require("ui/widget/textboxwidget")
local Text = require("ui/widget/textwidget")
local UI = require("ui/uimanager")
local json = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")

local VISIBLE, FRAME = "/tmp/kpw-agent-visible", "/tmp/kpw-agent.json"
local BLACK, WHITE = BB.COLOR_BLACK, BB.COLOR_WHITE
local names = {
    codex = "Codex", claude = "Claude Code", kimi = "Kimi", opencode = "OpenCode",
    workbuddy = "WorkBuddy", antigravity = "Antigravity", cursor = "Cursor",
    gemini = "Gemini", grok = "Grok", zed = "Zed", zcode = "ZCode",
    mimo = "MiMo", copilot = "Copilot", nowledge = "Nowledge",
}
local states = {
    working = "正在工作", approval = "等待审批", question = "等待回答", error = "发生错误",
    done = "已完成", idle = "空闲", offline = "离线",
}
local modes = {
    work = "暂无任务", idle = "空闲", quiet = "静默", away = "暂离", recap = "离开期间",
    offline = "等待 Mac 连接", paused = "已暂停", sleep = "休眠中",
}
local Ink = InputContainer:extend{}

local function duration(minutes)
    if not minutes then return "—" end
    if minutes == 0 then return "不足 1 分钟" end
    if minutes < 60 then return minutes .. " 分钟" end
    local rest = minutes % 60
    return math.floor(minutes / 60) .. " 小时" .. (rest > 0 and (" " .. rest .. " 分钟") or "")
end

local function readFrame()
    local stamp = lfs.attributes(FRAME, "modification")
    if not stamp or math.abs(os.time() - stamp) > 25 then return end
    local f = io.open(FRAME, "r")
    if not f then return end
    local raw = f:read(32769)
    f:close()
    if raw and #raw <= 32768 then return raw end
end

function Ink:init()
    self.ges_events.InkTap = { GestureRange:new{ ges = "tap", range = self.dimen } }
    self.data = self.data or { mode = "offline", pages = {} }
    self.rows = {}
    self.alert = Alert.new(Device:getPowerDevice(), UI)
end

function Ink.clearFrame()
    os.remove(VISIBLE)
    os.remove(FRAME)
end

function Ink:setVisible(active)
    self.visible = active
    if not active then self.alert:stop() end
    Ink.clearFrame()
    if active then
        local f = io.open(VISIBLE, "w")
        if f then f:close() end
    end
end

function Ink:update(sleeping)
    local raw
    if not sleeping then raw = readFrame() end
    local minute = os.date("%Y-%m-%d %H:%M")
    if self.minute == minute and self.raw == raw and self.sleeping == sleeping then return end
    local old = self.data
    if raw ~= self.raw or self.sleeping ~= sleeping then
        local ok, value = false, nil
        if raw then ok, value = pcall(json.decode, raw) end
        if not ok or type(value) ~= "table" or type(value.pages) ~= "table" then
            value = { mode = sleeping and "sleep" or "offline", pages = {} }
        end
        self.data = value
        self.alert:update(self.visible and not sleeping and value or nil)
        if self.selected then
            local a, b = old.pages[self.selected], value.pages[self.selected]
            if not a or not b or a.source ~= b.source or a.project ~= b.project or a.title ~= b.title then
                self.selected = nil
            end
        end
    end
    local clock_only = self.raw == raw and self.sleeping == sleeping
        and self.minute and self.minute:sub(1, 10) == minute:sub(1, 10)
    self.raw, self.minute, self.sleeping = raw, minute, sleeping
    local region = self.dimen:copy()
    if clock_only then region.h = 136 end
    UI:setDirty(self.dashboard, "ui", region)
end

function Ink:menu()
    local plugin = self.dashboard.plugin
    local next_default = plugin:defaultPage() == "agent" and "home" or "agent"
    local awake = G_reader_settings:nilOrTrue("kpw_agent_awake")
    local menu
    local function action(text, callback)
        return { text = text, callback = function() UI:close(menu); callback() end }
    end
    menu = require("ui/widget/buttondialog"):new{
        buttons = {
            { action(awake and "允许自动休眠" or "保持唤醒", function()
                G_reader_settings:saveSetting("kpw_agent_awake", not awake)
                G_reader_settings:flush()
                plugin:setAgentAwake(not awake)
            end) },
            { action(next_default == "home" and "默认打开看板" or "默认打开 Agent", function()
                G_reader_settings:saveSetting("kpw_board_start", next_default)
                G_reader_settings:flush()
            end) },
            { action("连接信息", function() self.dashboard:showConnectionInfo() end) },
            { action("退出到 KOReader", function() plugin:closeDashboard() end) },
        },
    }
    UI:show(menu)
end

function Ink:onInkTap(_, ges)
    local y = ges.pos.y - self.dimen.y
    if y < 134 and ges.pos.x >= self.dimen.w - 116 then
        self:menu()
    elseif self.selected then
        self.selected = nil
        UI:setDirty(self.dashboard, "ui", self.dimen)
    else
        for i, row in ipairs(self.rows) do
            if y >= row[1] and y < row[2] then
                self.selected = i
                UI:setDirty(self.dashboard, "ui", self.dimen)
                break
            end
        end
    end
    return true
end

-- All dimensions below are for the Paperwhite 2 portrait panel (758 x 1024).
-- Font:getFace takes KOReader units, not physical pixels.
local function line(bb, x, y, w, h, text, size, bold, align, ink)
    local t = Text:new{ text = tostring(text), face = Font:getFace("cfont", size),
        bold = bold or false, padding = 0, max_width = w, fgcolor = ink or BLACK }
    local s = t:getSize()
    if align == "right" then x = x + w - s.w end
    if align == "center" then x = x + math.floor((w - s.w) / 2) end
    t:paintTo(bb, x, y + math.floor((h - s.h) / 2))
    t:free()
    return s.w
end

local function block(bb, x, y, w, h, value, size, bold)
    if not value or value == "" then return 0 end
    local t = TextBox:new{ text = value, width = w, height = h,
        face = Font:getFace("cfont", size), bold = bold or false, height_overflow_show_ellipsis = true }
    t:paintTo(bb, x, y)
    local used = math.min(t:getAllLineCount(), t:getVisLineCount()) * t:getLineHeight()
    t:free(true)
    return used
end

local function header(self, bb, x, y, w)
    local today = Calendar.get()
    line(bb, x, y, 280, 132, os.date("%H:%M"), 65, true)
    line(bb, x + 287, y + 14, w - 360, 49, today.date .. "   " .. today.weekday, 19, true)
    local second = self.data.weather
    if not second or second == "" then second = today.note ~= "" and today.note or today.status end
    line(bb, x + 287, y + 66, w - 360, 44, second, 16)
    for i = 0, 2 do bb:paintCircle(x + w - 39 + i * 15, y + 38, 4, BLACK) end
    line(bb, x + w - 70, y + 66, 70, 44, Device:getPowerDevice():getCapacity() .. "%", 15, false, "right")
    local first = self.data.pages[self.selected or 1]
    if not first or Alert.pending(first) then bb:paintRect(x, y + 130, w, 3, BLACK) end
end

local function metrics(bb, x, y, w, data)
    bb:paintRect(x, y, w, 1, BLACK)
    for i, key in ipairs({ "cpu", "memory" }) do
        local left = x + (i - 1) * (math.floor(w / 2) + 12)
        line(bb, left, y, 116, 76, i == 1 and "Mac CPU" or "内存", 16, true)
        line(bb, left + 110, y, 70, 76, data[key] and data[key] .. "%" or "—", 16, false, "right")
        for j, p in ipairs(data.history or {}) do
            if p[key] then
                local h = math.max(2, math.floor(p[key] * 0.54))
                bb:paintRect(left + 195 + (j - 1) * 11, y + 55 - h, 7, h, BLACK)
            end
        end
    end
end

local function totals(bb, x, y, w, h, stats)
    bb:paintRect(x, y, w, 3, BLACK)
    local split = math.floor(w * 0.43)
    bb:paintRect(x + split, y + 21, 2, 93, BLACK)
    line(bb, x, y + 13, split - 20, 38, "今日完成", 17)
    line(bb, x + split + 40, y + 13, w - split - 40, 38, "工作时长", 17)
    local len = line(bb, x, y + 43, split - 60, 75, stats.completed_today or "—", 42, true)
    if stats.completed_today then line(bb, x + len + 10, y + 67, 40, 41, "项", 17) end
    line(bb, x + split + 40, y + 43, w - split - 40, 75, duration(stats.today_minutes), 30, true)
    local sources = stats.per_source or {}
    local count = math.min(#sources, 4, math.floor((h - 136) / 40))
    if count < 1 then return end
    bb:paintRect(x, y + 130, w, 1, BLACK)
    local peak = 1
    for _, row in ipairs(sources) do peak = math.max(peak, row.minutes or 0) end
    local height = math.min(56, math.floor((h - 136) / count))
    for i = 1, count do
        local row = sources[i]
        local top = y + 133 + (i - 1) * height
        line(bb, x, top, 193, height, names[row.source] or "其他", 17, true)
        if row.minutes and row.minutes > 0 then
            bb:paintRect(x + 202, top + math.floor(height / 2) - 5,
                math.max(2, math.floor(166 * row.minutes / peak)), 10, BLACK)
        end
        line(bb, x + 376, top, 98, height, row.completed and row.completed .. " 项" or "—", 16, false, "right")
        line(bb, x + 478, top, w - 478, height, duration(row.minutes), 16, false, "right")
    end
end

local logos = { codex = true, claude = true, opencode = true, zcode = true }

local function sourceLabel(bb, y, h, page, size)
    local icon = logos[page.source] and "ink-" .. page.source or "agent"
    local side = math.floor(size * 1.75)
    local img = Icon:new{
        file = "/mnt/us/koreader/plugins/kpwboard.koplugin/icons/" .. icon .. ".svg",
        width = side, height = side, alpha = true,
    }
    img:paintTo(bb, 32, y + math.floor((h - side) / 2))
    img:free()
    local left = 32 + side + 12
    local len = line(bb, left, y, 220, h, names[page.source] or "Agent", size, true)
    return left + len
end

local function taskTitle(page)
    local main = page.title or ""
    if main == "" then main = page.project or "" end
    if main == "" then main = names[page.source] or "Agent" end
    local detail = page.detail or ""
    if detail == main then detail = "" end
    if Alert.pending(page) and detail ~= "" then return detail, main end
    return main, detail
end

local function progress(bb, y, w, page)
    local label = "完成 " .. page.completed .. "/" .. page.total .. " 步"
    local left = line(bb, 32, y, 260, 44, label, 16, true) + 22
    bb:paintRect(32 + left, y + 22, w - left, 2, BLACK)
    local width = math.floor((w - left) * page.completed / page.total)
    if width > 0 then bb:paintRect(32 + left, y + 18, width, 10, BLACK) end
end

-- Build each task on white first, then reverse exactly one of its two
-- bands. This also reverses shaped CJK text, glyph edges and the source icon.
local function task(bb, y, width, height, page, single, expanded)
    local w = width - 64
    local label = states[page.state] or "状态未知"
    local title, detail = taskTitle(page)
    local elapsed = page.elapsed_minutes and duration(page.elapsed_minutes) or ""
    local project = page.project or ""
    local band
    if single then
        band = expanded and 174 or 144
        local left = sourceLabel(bb, y + 10, 58, page, 21) + 20
        line(bb, left, y + 10, width - left - 225, 58, project, 16)
        line(bb, width - 215, y + 10, 183, 58, elapsed, 16, false, "right")
        line(bb, 32, y + band - 83, w, 74, label, 34, true)
    else
        local dense = height < 165
        band = math.floor(height * (dense and 0.46 or 0.42))
        local left = sourceLabel(bb, y, band, page, dense and 17 or 20) + 18
        local meta = project
        if elapsed ~= "" then meta = meta == "" and elapsed or meta .. "   ·   " .. elapsed end
        line(bb, left, y, width - left - 199, band, meta, dense and 14 or 15)
        line(bb, width - 185, y, 153, band, label, dense and 19 or 23, true, "right")
    end
    local body, space = y + band, height - band
    if expanded then
        local used = block(bb, 32, body + 28, w, 360, title, #title > 430 and 20 or 23, true)
        block(bb, 32, body + used + 54, w, space - used - 129, detail, 19)
        line(bb, 32, y + height - 65, w, 52, "‹  返回任务", 18, true)
    elseif single then
        local remaining = space - (page.total and 63 or 20)
        if Alert.pending(page) then
            local used = block(bb, 32, body + 25, w, remaining - 58, title, 25, true)
            line(bb, 32, body + used + 43, w, 39, detail, 17)
        else
            line(bb, 32, body + 9, w, 65, title, 28, true)
            block(bb, 32, body + 77, w, remaining - 77, detail, 18)
        end
        if page.total then progress(bb, y + height - 61, w, page) end
    else
        local show_detail = detail ~= "" and space >= 97
        local size = height < 140 and 18 or (height < 200 and 21 or 23)
        local plan = page.total and (page.completed .. "/" .. page.total .. " 步") or ""
        local available = plan == "" and w or w - 130
        line(bb, 32, body + (show_detail and 6 or 0), available, show_detail and 50 or space, title, size, true)
        if show_detail then line(bb, 32, body + 51, available, 41, detail, 16) end
        if plan ~= "" then line(bb, width - 154, body, 122, space, plan, 16, false, "right") end
    end
    if Alert.pending(page) then
        bb:invertRect(0, body, width, space)
    else
        bb:invertRect(0, y, width, band)
    end
end

local function calendar(bb, x, y, w, data)
    local today = os.date("*t")
    local first = (today.wday - today.day - 1) % 7
    local last = os.date("*t", os.time{ year = today.year, month = today.month + 1, day = 0 }).day
    line(bb, x, y + 22, w, 58, "Agent Screen", 26, true)
    line(bb, x, y + 88, w, 54, modes[data.mode] or "状态不可用", 19)
    if data.needs_you then
        line(bb, x, y + 158, 285, 44, data.needs_you .. " 项待处理", 17, true)
    end
    if data.done then line(bb, x, y + 204, 285, 44, data.done .. " 项完成", 17) end
    local large = not data.stats and not data.metrics
    local step, height = large and 99 or 53, large and 81 or 42
    local left = x + w - step * 7
    if large then y = y + 196 end
    for i, day in ipairs({ "一", "二", "三", "四", "五", "六", "日" }) do
        line(bb, left + (i - 1) * step, y + 25, step, 40, day, large and 21 or 16, true, "center")
    end
    bb:paintRect(left, y + 69, step * 7, 1, BLACK)
    for day = 1, last do
        local idx = first + day - 1
        local dx, dy = left + (idx % 7) * step, y + 76 + math.floor(idx / 7) * height
        local current = day == today.day
        if current then bb:paintRoundedRect(dx + 5, dy, step - 10, height - 2, BLACK, 4) end
        line(bb, dx, dy, step, height - 2, day, large and 25 or 16, current, "center", current and WHITE or BLACK)
    end
end

function Ink:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    self.rows = {}
    local w, h = self.dimen.w - 64, self.dimen.h
    bb:paintRect(x, y, self.dimen.w, h, WHITE)
    x = x + 32
    header(self, bb, x, y, w)
    local data = self.data
    local pages = data.mode == "work" and data.pages or {}
    if self.selected and pages[self.selected] then
        task(bb, y + 134, self.dimen.w, h - 134, pages[self.selected], true, true)
        return
    end
    local n = math.min(6, #pages)
    local split = ({ 565, 614, 686, 734, 754, 782 })[n] or 565
    if n == 0 then
        calendar(bb, x, y + 134, w, data)
    else
        local last = split - (n == 1 and data.metrics and 76 or 0)
        local height = math.floor((last - 134) / n)
        for i = 1, n do
            local top = 134 + height * (i - 1)
            self.rows[i] = { top, top + height }
            task(bb, y + top, self.dimen.w, height, pages[i], n == 1, false)
            -- Adjacent inverse cards can meet black-to-black or white-to-white.
            if i > 1 and Alert.pending(pages[i-1]) ~= Alert.pending(pages[i]) then
                bb:paintRect(0, y + top, self.dimen.w, 2, Alert.pending(pages[i]) and BLACK or WHITE)
            end
        end
    end
    if n <= 1 and data.metrics then metrics(bb, x, y + split - 76, w, data.metrics) end
    if data.stats then totals(bb, x, y + split, w, h - split, data.stats) end
end

return Ink
