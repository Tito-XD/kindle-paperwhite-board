-- Run from the KOReader directory with ./luajit /tmp/kpw2-ink-preview.lua [plugin directory].
-- Paint the real dashboard into RAM, without entering reader.lua or its event loop.
os.setlocale("C", "numeric")
require("setupkoenv")
local plugin_dir = (arg[1] or "plugins/kpwboard.koplugin"):gsub("/+$", "")
package.path = plugin_dir .. "/?.lua;" .. package.path

local function noop() end
local function yes() return true end
local function no() return false end
local device = {
    model = "KindlePaperWhite2", display_dpi = 212,
    isKindle = yes, hasEinkScreen = yes, isTouchDevice = yes,
    hasKeys = no, hasKeyboard = no, hasDPad = no, hasColorScreen = no, hasBGRFrameBuffer = no,
    hasSystemFonts = no, canHWDither = no, isAndroid = no, isDesktop = no, isEmulator = no, isPocketBook = no,
    input = { group = {} },
    getPowerDevice = function() return { getCapacity = function() return 84 end } end,
}
package.loaded["device"] = device
package.loaded["document/documentregistry"] = { isImageFile = yes }
package.loaded["ui/uimanager"] = { setDirty = noop, scheduleIn = noop, unschedule = noop }

-- Use the normal setting readers and font cache, but keep initialisation and
-- cache misses from creating directories or flushing anything back to disk.
local lfs = require("libs/libkoreader-lfs")
lfs.mkdir = noop
local data = require("datastorage"):getDataDir()
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(data .. "/settings.reader.lua")
G_defaults.file, G_reader_settings.file = nil, nil
require("persist").save = noop

local language = G_reader_settings:readSetting("language") or "zh_CN"
require("gettext").changeLang(language)
local BB = require("ffi/blitbuffer")
BB:enableCBB(G_reader_settings:nilOrFalse("dev_no_c_blitter"))
local bb = BB.new(758, 1024, BB.TYPE_BB8)
local Geom = require("ui/geometry")
-- Only the base class is used, never framebuffer_linux or framebuffer_mxcfb.
local screen = require("ffi/framebuffer"):new{
    bb = bb, fb_bpp = 8, device = device,
    isColorScreen = no, isColorEnabled = no, isBGRFrameBuffer = no,
    getSize = function(self) return Geom:new(self:getRawSize()) end,
}
device.screen = screen
local dpi = tonumber(G_reader_settings:readSetting("screen_dpi"))
if dpi and dpi > 0 then screen:setDPI(dpi) end
require("document/canvascontext"):init(device)
require("ui/bidi").setup(language)
local Font = require("ui/font")
for key, value in pairs(G_reader_settings:readSetting("fontmap") or {}) do
    Font.fontmap[key] = value
end

-- A staged plugin should also use its own icons, not a previously installed copy.
local IconWidget = require("ui/widget/iconwidget")
local init_icon = IconWidget.init
function IconWidget:init()
    if self.file then
        local icon = self.file:match("^/mnt/us/koreader/plugins/kpwboard%.koplugin/icons/([^/]+)$")
        if icon then self.file = plugin_dir .. "/icons/" .. icon end
    end
    return init_icon(self)
end
local Dashboard = require("dashboard")
local Event = require("ui/event")
local function tap(widget, x, y)
    local pos = Geom:new{ x = x, y = y, w = 1, h = 1 }
    assert(widget:handleEvent(Event:new("Gesture", { ges = "tap", pos = pos })))
end

local working = {
    source = "codex", project = "纸间", title = "墨水屏版适配", state = "working",
    detail = "校对竖屏任务卡的中文换行和页边距", elapsed_minutes = 18, completed = 3, total = 5,
}
local dense = {
    { source = "claude", state = "approval", project = "步道地图", title = "更新离线地图和路线索引",
      detail = "需要替换上周生成的路线索引。已收藏的地点和手写笔记都会保留，是否继续？", elapsed_minutes = 12 },
    { source = "antigravity", state = "question", project = "声景", title = "导出海岸录音集",
      detail = "音轨按录制日期还是地点分组？", elapsed_minutes = 3 },
    { source = "kimi", state = "error", project = "植物图鉴", title = "校对春季花期表",
      detail = "缺少三月的观测记录", elapsed_minutes = 2 },
    working,
    { source = "workbuddy", state = "working", project = "读书会", title = "整理四月书单",
      detail = "合并同一本书的不同译本", elapsed_minutes = 7 },
    { source = "opencode", state = "done", project = "慢行日历", title = "修复跨日行程排序", elapsed_minutes = 6 },
}

local function savePreview(name)
    local path = "/tmp/kpw-preview-" .. name .. ".png"
    bb:writePNG(path)
    print(path)
end

-- Inside each band but left of the text. Inspect the actual pixels rather
-- than reusing the widget's decision to invert a task.
local function background(y, black, label)
    local actual = bb:getPixel(12, y):getR()
    assert(actual == (black and 0 or 255),
        string.format("%s at (12,%d) has gray level %d", label, y, actual))
end

local function hasText(top, bottom, white)
    local count = 0
    for y = top, bottom, 3 do
        for x = 32, 666, 3 do
            local gray = bb:getPixel(x, y):getR()
            if (white and gray > 215) or (not white and gray < 40) then
                count = count + 1
                if count > 8 then return true end
            end
        end
    end
    return false
end

local function checkTasks(widget, pages)
    background(10, false, "header")
    background(980, false, "navigation")
    background(900, false, "statistics")
    for i, page in ipairs(pages) do
        local bounds = widget.ink.rows[i]
        local inverted = page.state == "approval" or page.state == "question"
        background(bounds[1] + 12, not inverted, page.state .. " heading")
        background(bounds[2] - 12, inverted, page.state .. " body")
        if #pages == 6 then
            assert(hasText(bounds[1] + 56, bounds[2] - 7, inverted), "missing text for " .. page.state)
        end
    end
end

local function render(name, mode, pages)
    local sample = {
        mode = mode, pages = pages, weather = "鹭川  晴 22°   16°–25°",
        stats = { completed_today = 16, today_minutes = 83, per_source = {
            { source = "codex", completed = 7, minutes = 51 },
            { source = "claude", completed = 4, minutes = 17 },
            { source = "opencode", completed = 3, minutes = 10 },
            { source = "workbuddy", completed = 2, minutes = 5 },
        } },
        metrics = { cpu = 14, memory = 57, history = {} },
    }
    for i, value in ipairs({10, 12, 18, 22, 16, 29, 20, 8, 12, 18, 21, 14}) do
        sample.metrics.history[i] = { cpu = value, memory = i < 6 and 56 or 57 }
    end
    if mode == "offline" then sample = { mode = mode, pages = {} } end
    local next_page
    local plugin = { markReady = noop, showDashboard = function(_, page) next_page = page end }
    local widget = Dashboard:new{ plugin = plugin, page = "agent", state = {}, agent_data = sample }
    bb:fill(BB.COLOR_WHITE)
    widget:paintTo(bb, 0, 0)
    savePreview(name)
    if #pages > 0 then
        checkTasks(widget, pages)
        local index = (#pages == 2 or #pages == 3) and 2 or 1
        local bounds = widget.ink.rows[index]
        tap(widget, 100, math.floor((bounds[1] + bounds[2]) / 2))
        assert(widget.ink.selected == index)
        widget:paintTo(bb, 0, 0)
        local state = pages[index].state
        if state == "approval" then savePreview("approval-detail") end
        background(720, state == "approval" or state == "question", state .. " detail")
        background(980, false, "detail navigation")
        tap(widget, 100, 870)
        assert(not widget.ink.selected)
        widget:paintTo(bb, 0, 0)
        checkTasks(widget, pages)
    end
    for i, page in ipairs({ "agent", "home", "weather", "memos" }) do
        tap(widget, 110 + (i - 1) * 178, 980)
        assert(next_page == page, "tab " .. page)
    end
end

render("work", "work", { working })
render("question", "work", { dense[2] })
local question = { source = "claude", state = "question", project = "声景", title = "整理录音集",
    detail = "按日期还是地点分组？", elapsed_minutes = 3 }
local indexing = { source = "opencode", state = "working", project = "慢行日历", title = "更新路线图",
    detail = "核对沿途站点和步行时间", elapsed_minutes = 6 }
render("two", "work", { working, question })
render("three", "work", { working, question, indexing })
render("dense", "work", dense)
render("idle", "idle", {})
render("offline", "offline", {})
-- The original dashboard crashed on a null memo list. Exercise both pages
-- using rapidjson's real null sentinel and dispatch the return tab.
local api = require("api")
function api:request()
    return require("rapidjson").decode('{"memos":null,"config":{"focus_rules":null},"weather":{"hours":null,"days":null}}')
end
for _, page in ipairs({ "home", "memos", "weather" }) do
    local next_page
    local widget = Dashboard:new{ plugin = { showDashboard = function(_, p) next_page = p end },
        page = page, state = api:getState() }
    widget:paintTo(bb, 0, 0)
    tap(widget, 110, 980)
    assert(next_page == "agent")
end
print("Navigation, task inversion, detail and null-list checks passed")

-- Exercise the menu callbacks with the real default-page implementation.
-- No settings file is attached, and the plugin is never initialised.
local ui = require("ui/uimanager")
function ui:show(widget) self.shown = widget end
function ui:close() self.shown = nil end
package.loaded["ui/widget/inputdialog"] = {}
local board = dofile(plugin_dir .. "/main.lua")
local widget = Dashboard:new{ plugin = board, page = "agent", state = {} }
widget:paintTo(bb, 0, 0)
G_reader_settings:delSetting("kpw_board_start")
assert(board:defaultPage() == "agent")
for _, expected in ipairs({ "home", "agent" }) do
    tap(widget, 700, 39)
    assert(ui.shown)
    ui.shown:paintTo(bb, 0, 0)
    local text = expected == "home" and "默认打开看板" or "默认打开 Agent"
    local callback
    for _, row in ipairs(ui.shown.buttons) do
        for _, button in ipairs(row) do
            if button.text == text then callback = button.callback end
        end
    end
    assert(callback, "missing button " .. text)
    callback()
    assert(board:defaultPage() == expected)
end
print("Default page toggle passed")

-- A relaunch can select Agent once. Do not touch the live tab or its frame.
local Ink = require("agentscreen")
local cleared = 0
Ink.clearFrame = function() cleared = cleared + 1 end
function ui:nextTick(callback) callback() end
G_reader_settings:saveSetting("kpw_board_start", "home")
for _, page in ipairs({ "agent", "home" }) do
    local marker = "/tmp/kpw-preview-start"
    local f = assert(io.open(marker, "w"))
    if page == "agent" then f:write(page) end
    f:close()
    local selected
    board:new{ marker = marker, ui = { menu = { registerToMainMenu = noop } },
        showDashboard = function(_, value) selected = value end }
    assert(selected == page and not lfs.attributes(marker))
    assert(board:defaultPage() == "home")
end
assert(cleared == 2)
print("One-time start and stale frame cleanup passed")
bb:free()
