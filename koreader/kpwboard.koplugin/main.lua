local API = require("api")
local Dashboard = require("dashboard")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Notification = require("ui/widget/notification")
local PluginShare = require("pluginshare")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local util = require("util")
local _ = require("gettext")

local POLL_INTERVAL = 30 * 60
local POLL_INTERVAL_FILE = "/mnt/us/kpw-board/state/wake-interval-seconds"
local WAKE_NETWORK_DELAY = 7
local WAKE_RETRY_DELAY = 12
local WAKE_MAX_ATTEMPTS = 2

local function focusKey(state)
    local focus = (state or {}).focus or {}
    return tostring(focus.key or "")
end

local function pollInterval()
    local file = io.open(POLL_INTERVAL_FILE, "r")
    if file then
        local value = tonumber(file:read("*l") or "")
        file:close()
        if value and value >= 60 and value <= 24 * 60 * 60 then
            return math.floor(value)
        end
    end
    return POLL_INTERVAL
end

local function clockParts(value)
    local hour, minute = tostring(value or ""):match("^(%d%d):(%d%d)$")
    hour, minute = tonumber(hour), tonumber(minute)
    if not hour or not minute or hour > 23 or minute > 59 then return nil end
    return hour, minute
end

local function secondsUntilRuleBoundary(state)
    local now = os.time()
    local today = os.date("*t", now)
    local delay = pollInterval()
    for _, rule in ipairs((((state or {}).config or {}).focus_rules or {})) do
        if rule.enabled then
            for _, value in ipairs({ rule.start, rule["end"] }) do
                local hour, minute = clockParts(value)
                if hour then
                    local target = os.time{
                        year = today.year,
                        month = today.month,
                        day = today.day,
                        hour = hour,
                        min = minute,
                        sec = 2,
                    }
                    if target <= now then target = target + 24 * 60 * 60 end
                    delay = math.min(delay, target - now)
                end
            end
        end
    end
    return math.max(10, delay)
end

local Board = WidgetContainer:extend{
    name = "kpwboard",
    is_doc_only = false,
    marker = "/mnt/us/kpw-board/state/open-dashboard",
    ready_marker = "/mnt/us/kpw-board/state/dashboard-ready",
    error_log = "/mnt/us/kpw-board/plugin-error.log",
    service_script = "/mnt/us/kpw-board/start-service.sh",
}

function Board:init()
    self.ui.menu:registerToMainMenu(self)
    self.poll_action = function() self:poll() end
    self.ink_action = function()
        if self.widget and self.widget.ink and not self.sleeping then
            self.widget.ink:update()
            UIManager:scheduleIn(3, self.ink_action)
        end
    end
    self.wake_action = function() self:onScheduledWake() end
    self.wake_sync_action = function() self:runWakeSync() end
    self.schedule_next_wake_action = function()
        if self.widget then
            self:scheduleWakeup(secondsUntilRuleBoundary(self.last_state), true)
        end
    end
    if util.pathExists(self.marker) then
        -- A forced restart skips onExit. Do not leave the Mac sending tasks
        -- to an old Agent tab when the new dashboard opens on the home page.
        require("agentscreen").clearFrame()
        local file = io.open(self.marker, "r")
        local once = file and file:read(6)
        if file then file:close() end
        os.remove(self.marker)
        -- Maintenance may resume an active Agent tab without changing the
        -- owner's saved start page. The launcher normally creates an empty file.
        local page = once == "agent" and "agent" or self:defaultPage()
        UIManager:nextTick(function() self:showDashboard(page) end)
    end
end

function Board:defaultPage()
    return G_reader_settings:readSetting("kpw_board_start") == "home" and "home" or "agent"
end

function Board:addToMainMenu(menu_items)
    menu_items.kpw_board = {
        text = _("Tito KPW Board"),
        sorting_hint = "more_tools",
        callback = function() self:showDashboard(self:defaultPage()) end,
    }
end

function Board:ensureService()
    if util.pathExists(self.service_script) then
        os.execute("/bin/sh " .. self.service_script .. " >/dev/null 2>&1")
    end
end

function Board:writePowerLog(message)
    local file = io.open("/mnt/us/kpw-board/power-save.log", "a")
    if file then
        file:write(os.date("%Y-%m-%d %H:%M:%S"), " ", tostring(message), "\n")
        file:close()
    end
end

function Board:disableKeepAlive()
    if self.keepalive then
        PluginShare.pause_auto_suspend = self.saved_pause
        self.saved_pause = nil
        self.keepalive = false
    end
    PluginShare.keepalive = false
    os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 0 >/dev/null 2>&1")
end

function Board:setAgentAwake(enabled)
    if not enabled then
        if self.keepalive then self:disableKeepAlive() end
        return
    end
    if self.keepalive or self.sleeping or not self.widget or not self.widget.ink then return end
    -- powerd and KOReader both run an idle timer. KeepAlive also tells the
    -- Kindle autosuspend plugin not to reset T1 while the screensaver is off.
    self.saved_pause = PluginShare.pause_auto_suspend
    self.keepalive = true
    PluginShare.pause_auto_suspend = true
    PluginShare.keepalive = true
    os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 1 >/dev/null 2>&1")
end

function Board:enablePowerSave()
    self:disableKeepAlive()
    if self.power_save_active then return end

    self.power_save_active = true
    self.saved_screensaver_type = G_reader_settings:readSetting("screensaver_type")
    self.saved_screensaver_show_message_present = G_reader_settings:has("screensaver_show_message")
    self.saved_screensaver_show_message = G_reader_settings:isTrue("screensaver_show_message")

    -- A disabled KOReader sleep screen means "do not paint anything". E-ink
    -- therefore keeps the dashboard visible while the kernel is suspended.
    G_reader_settings:saveSetting("screensaver_type", "disable")
    G_reader_settings:makeFalse("screensaver_show_message")
    self:writePowerLog("power save enabled; dashboard may suspend")
end

function Board:restoreScreensaver()
    if not self.power_save_active then return end
    self.power_save_active = false

    if self.saved_screensaver_type ~= nil then
        G_reader_settings:saveSetting("screensaver_type", self.saved_screensaver_type)
    else
        G_reader_settings:delSetting("screensaver_type")
    end
    if self.saved_screensaver_show_message_present then
        if self.saved_screensaver_show_message then
            G_reader_settings:makeTrue("screensaver_show_message")
        else
            G_reader_settings:makeFalse("screensaver_show_message")
        end
    else
        G_reader_settings:delSetting("screensaver_show_message")
    end
end

function Board:cancelWakeup()
    if Device.wakeup_mgr and self.wake_action then
        Device.wakeup_mgr:removeTasks(nil, self.wake_action)
    end
    self.wake_scheduled = false
end

function Board:scheduleWakeup(delay, replace)
    if not Device.wakeup_mgr or not self.wake_action then
        self:writePowerLog("RTC wake manager unavailable; manual wake still works")
        return false
    end
    if replace then self:cancelWakeup() end
    delay = math.max(60, math.floor(tonumber(delay) or pollInterval()))
    Device.wakeup_mgr:addTask(delay, self.wake_action)
    self.wake_scheduled = true
    self:writePowerLog("next RTC wake in " .. tostring(delay) .. " seconds")
    return true
end

function Board:enableWifiForSync()
    -- Keep this non-interactive: a scheduled wake must never open a network
    -- dialog over the dashboard when the saved AP is temporarily unavailable.
    os.execute("lipc-set-prop -i com.lab126.cmd wirelessEnable 1 >/dev/null 2>&1")
    os.execute("lipc-set-prop -i com.lab126.wifid enable 1 >/dev/null 2>&1")
end

function Board:onScheduledWake()
    if not self.widget then return end
    self.wake_scheduled = false
    self.wake_sync_attempt = 0
    self:writePowerLog("RTC wake received")

    -- WakeupMgr removes the task immediately after this callback returns.
    -- Add its successor on the next UI tick so we never accidentally remove
    -- the new task together with the one that just fired.
    UIManager:unschedule(self.schedule_next_wake_action)
    UIManager:scheduleIn(1, self.schedule_next_wake_action)
    self:ensureService()
    self:enableWifiForSync()
    UIManager:unschedule(self.wake_sync_action)
    UIManager:scheduleIn(WAKE_NETWORK_DELAY, self.wake_sync_action)
end

function Board:runWakeSync()
    if not self.widget then return end
    self.wake_sync_attempt = (self.wake_sync_attempt or 0) + 1

    local result, err = API:runMaintenance()
    if not result and self.wake_sync_attempt < WAKE_MAX_ATTEMPTS then
        self:writePowerLog("cloud sync retry: " .. tostring(err))
        self:enableWifiForSync()
        UIManager:scheduleIn(WAKE_RETRY_DELAY, self.wake_sync_action)
        return
    end

    if result then
        self:writePowerLog("scheduled cloud sync complete")
    else
        self:writePowerLog("scheduled cloud sync failed: " .. tostring(err))
    end

    if self.widget.ink then
        self.last_state = API:getState() or self.last_state
        self.widget.state = self.last_state
        self.widget.ink:update(self.sleeping)
    else
        self:showDashboard(self.current_page or "home", true)
    end
    self:scheduleWakeup(secondsUntilRuleBoundary(self.last_state), true)
end

function Board:showError(err)
    UIManager:show(InfoMessage:new{
        icon = "notice-warning",
        text = "Tito KPW Board：" .. tostring(err),
    })
end

function Board:writePluginError(err)
    local file = io.open(self.error_log, "a")
    if file then
        file:write(os.date("%Y-%m-%d %H:%M:%S"), "\n", tostring(err), "\n\n")
        file:close()
    end
end

function Board:markReady()
    local file = io.open(self.ready_marker, "w")
    if file then
        file:write(os.date("%Y-%m-%dT%H:%M:%S"), "\n")
        file:close()
    end
end

function Board:_showDashboard(page, silent)
    page = page or self.current_page or self:defaultPage()
    local state = self.last_state or {}
    if page ~= "agent" or not self.last_state then
        self:ensureService()
        local fresh, err = API:getState()
        if not fresh and page ~= "agent" then
            if not silent then self:showError(err) end
            return
        end
        state = fresh or state
    end
    -- Construct first so a failed tab never tears down a working dashboard.
    local next_widget = Dashboard:new{ plugin = self, page = page, state = state }
    self:stopInk()
    if self.widget then
        self.widget.replacing = true
        UIManager:close(self.widget)
    end
    self.current_page = page
    self.last_state = state
    self.last_updated = state.updated_at
    self.last_focus_key = focusKey(state)
    self.widget = next_widget
    self:enablePowerSave()
    UIManager:show(self.widget)
    self:startInk()
    UIManager:unschedule(self.poll_action)
    UIManager:scheduleIn(secondsUntilRuleBoundary(state), self.poll_action)
end

function Board:startInk()
    if not self.widget or not self.widget.ink or self.sleeping then return end
    self:enableWifiForSync()
    self.widget.ink:setVisible(true)
    self:setAgentAwake(G_reader_settings:nilOrTrue("kpw_agent_awake"))
    UIManager:unschedule(self.ink_action)
    self.ink_action()
end

function Board:stopInk()
    UIManager:unschedule(self.ink_action)
    if self.widget and self.widget.ink then self.widget.ink:setVisible(false) end
    self:setAgentAwake(false)
end

function Board:onExit()
    self:stopInk()
end

function Board:showDashboard(page, silent)
    local ok, err = xpcall(function()
        self:_showDashboard(page, silent)
    end, debug.traceback)
    if not ok then
        self:writePluginError(err)
        if not silent then self:showError("界面加载失败，已安全停止。\n" .. tostring(err)) end
        return false
    end
    return true
end

function Board:closeDashboard()
    self:stopInk()
    UIManager:unschedule(self.poll_action)
    UIManager:unschedule(self.wake_sync_action)
    UIManager:unschedule(self.schedule_next_wake_action)
    self:cancelWakeup()
    if self.widget then
        local widget = self.widget
        self.widget = nil
        widget.replacing = true
        UIManager:close(widget)
    end
    self:disableKeepAlive()
    self:restoreScreensaver()
    os.remove(self.ready_marker)
end

function Board:onDashboardClosed(widget)
    if self.widget == widget then
        self:stopInk()
        self.widget = nil
        UIManager:unschedule(self.poll_action)
        UIManager:unschedule(self.wake_sync_action)
        UIManager:unschedule(self.schedule_next_wake_action)
        self:cancelWakeup()
        self:disableKeepAlive()
        self:restoreScreensaver()
    end
end

function Board:onSuspend()
    if not self.widget then return end
    self.sleeping = true
    self:stopInk()
    if self.widget.ink then self.widget.ink:update(true) end
    UIManager:unschedule(self.poll_action)
    self:scheduleWakeup(secondsUntilRuleBoundary(self.last_state), true)
    self:writePowerLog("suspend; RTC wake armed")
end

function Board:onResume()
    self.sleeping = false
    if not self.widget then return end
    self:startInk()
    -- A real user wake emits Resume; an RTC maintenance wake stays behind the
    -- sleep screen and is delivered through wake_action instead.
    self:cancelWakeup()
    self.wake_sync_attempt = 0
    self:enableWifiForSync()
    UIManager:unschedule(self.wake_sync_action)
    UIManager:scheduleIn(2, self.wake_sync_action)
end

function Board:poll()
    if not self.widget then return end
    local state = API:getState()
    if state then self.last_state = state end
    if state and (state.updated_at ~= self.last_updated
            or focusKey(state) ~= self.last_focus_key) then
        if self.widget.ink then
            self.widget.state = state
            self.last_updated = state.updated_at
            self.last_focus_key = focusKey(state)
        else
            self:showDashboard(self.current_page, true)
            return
        end
    end
    UIManager:scheduleIn(secondsUntilRuleBoundary(state), self.poll_action)
end

function Board:refreshCurrent()
    local progress = InfoMessage:new{ text = "正在同步云端…" }
    UIManager:show(progress)
    UIManager:forceRePaint()
    local result, err = API:syncCloud()
    UIManager:close(progress)
    if not result then
        self:showDashboard(self.current_page or "home", true)
        self:showError("云同步失败：" .. tostring(err))
        return
    end
    self:showDashboard(self.current_page or "home", true)
    UIManager:show(Notification:new{
        text = result.changed and "已获取云端更新" or "已同步，没有新内容",
        timeout = 2,
    })
end

function Board:runAction(action, page)
    local result, err = action()
    if not result then
        self:showError(err)
        return false
    end
    self:showDashboard(page or self.current_page or "home", true)
    return true
end

function Board:ensurePinyinKeyboard()
    local layouts = G_reader_settings:readSetting("keyboard_layouts", {})
    if not util.arrayContains(layouts, "zh_CN") then
        table.insert(layouts, 1, "zh_CN")
    end
    if not util.arrayContains(layouts, "en") then
        table.insert(layouts, "en")
    end
    G_reader_settings:saveSetting("keyboard_layouts", layouts)
    G_reader_settings:saveSetting("keyboard_layout_default", "zh_CN")
    G_reader_settings:saveSetting("keyboard_layout", "zh_CN")

    local pinyin_settings = G_reader_settings:readSetting(
        "keyboard_chinese_pinyin_settings",
        { show_candi = true }
    )
    pinyin_settings.show_candi = true
    G_reader_settings:saveSetting("keyboard_chinese_pinyin_settings", pinyin_settings)
end

function Board:newMemo()
    self:ensurePinyinKeyboard()
    local dialog
    local function save(priority)
        local text = dialog:getInputText()
        if text:match("^%s*$") then
            self:showError("请输入备忘内容")
            return
        end
        UIManager:close(dialog)
        self:runAction(function() return API:addMemo(text, priority) end, "memos")
    end
    dialog = InputDialog:new{
        title = "新建备忘",
        description = "输入后选择优先级；保存会立即刷新看板。",
        input = "",
        input_hint = "写点什么…",
        text_height = 210,
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                { text = "普通", callback = function() save(0) end },
                { text = "重要", callback = function() save(1) end },
                { text = "紧急", callback = function() save(2) end },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Board:editLocation()
    self:ensurePinyinKeyboard()
    local dialog
    dialog = InputDialog:new{
        title = "设置天气城市",
        description = "输入城市名，例如“上海”或“新加坡”。",
        input = "",
        input_hint = "城市名",
        buttons = {
            {
                { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                {
                    text = "搜索并保存",
                    is_enter_default = true,
                    callback = function()
                        local query = dialog:getInputText()
                        if query:match("^%s*$") then
                            self:showError("请输入城市名")
                            return
                        end
                        UIManager:close(dialog)
                        local progress = InfoMessage:new{ text = "正在查询天气…" }
                        UIManager:show(progress)
                        UIManager:forceRePaint()
                        local result, err = API:setLocation(query)
                        UIManager:close(progress)
                        if not result then
                            self:showError(err)
                            return
                        end
                        self:showDashboard("weather", true)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Board:deleteMemo(id)
    self:runAction(function() return API:deleteMemo(id) end, "memos")
end

function Board:nextMemo()
    self:runAction(function() return API:nextMemo() end, "memos")
end

function Board:refreshWeather()
    local progress = InfoMessage:new{ text = "正在刷新天气…" }
    UIManager:show(progress)
    UIManager:forceRePaint()
    local result, err = API:refreshWeather()
    UIManager:close(progress)
    if not result then
        self:showError(err)
        return
    end
    self:showDashboard(self.current_page or "weather", true)
end

return Board
