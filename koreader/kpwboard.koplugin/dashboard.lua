local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local Calendar = require("calendar")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local util = require("util")

local Screen = Device.screen
local ICON_DIR = "/mnt/us/koreader/plugins/kpwboard.koplugin/icons/"

local function utf8Truncate(text, maximum)
    text = text or ""
    local chars = util.splitToChars(text)
    if #chars <= maximum then return text end
    local kept = {}
    for index = 1, maximum do kept[index] = chars[index] end
    return table.concat(kept) .. "…"
end

local function oneLine(text)
    return (tostring(text or ""):gsub("[\r\n]+", " "))
end

local function rounded(value)
    return tostring(math.floor((tonumber(value) or 0) + 0.5))
end

local function weatherText(code)
    code = tonumber(code) or -1
    if code == 0 then return "晴" end
    if code == 1 then return "大致晴朗" end
    if code == 2 then return "多云" end
    if code == 3 then return "阴" end
    if code == 45 or code == 48 then return "有雾" end
    if code >= 51 and code <= 57 then return "毛毛雨" end
    if code >= 61 and code <= 67 then return "下雨" end
    if code >= 71 and code <= 77 then return "下雪" end
    if code >= 80 and code <= 82 then return "阵雨" end
    if code == 85 or code == 86 then return "阵雪" end
    if code >= 95 then return "雷雨" end
    return "天气变化"
end

local function weatherIconName(code)
    code = tonumber(code) or -1
    if code == 0 or code == 1 then return "sun" end
    if code == 2 then return "partly-cloudy" end
    if code == 3 then return "cloud" end
    if code == 45 or code == 48 then return "fog" end
    if (code >= 71 and code <= 77) or code == 85 or code == 86 then return "snow" end
    if code >= 95 then return "storm" end
    if code >= 51 and code <= 82 then return "rain" end
    return "cloud"
end

local function weatherHeroIconName(code)
    return weatherIconName(code) .. "-hero"
end

local function priorityText(priority)
    priority = tonumber(priority) or 0
    if priority == 2 then return "紧急" end
    if priority == 1 then return "重要" end
    return "普通"
end

local function hourText(timestamp)
    if type(timestamp) ~= "string" then return "--" end
    return timestamp:match("T(%d%d):") or "--"
end

local function memoTime(item)
    if item and type(item.display_time) == "string" and item.display_time ~= "" then
        return item.display_time
    end
    local value = item and (item.starts_at or item.created_at)
    if type(value) ~= "string" then return "备忘" end
    return value:match("T(%d%d:%d%d)") or "备忘"
end

local function upcomingWeatherHours(hours)
    local upcoming = {}
    local cutoff = os.date("%Y-%m-%dT%H:00")
    for _, item in ipairs(hours or {}) do
        if type(item.time) == "string" and item.time >= cutoff then
            table.insert(upcoming, item)
        end
    end
    return upcoming
end

local function dayText(date, index)
    if index == 1 then return "今天" end
    if index == 2 then return "明天" end
    if type(date) == "string" then
        local year, month, day = date:match("(%d%d%d%d)%-(%d%d)%-(%d%d)")
        if year and month and day then
            local timestamp = os.time{
                year = tonumber(year),
                month = tonumber(month),
                day = tonumber(day),
                hour = 12,
            }
            local weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" }
            return weekdays[tonumber(os.date("%w", timestamp)) + 1]
        end
    end
    return "第" .. tostring(index) .. "天"
end

local function hasWeather(state)
    local config = (state or {}).config or {}
    local weather = (state or {}).weather or {}
    local updated = tostring(weather.updated_at or "")
    return config.weather_enabled
        and weather.temperature ~= nil
        and updated ~= ""
        and not updated:match("^0001")
        and updated:sub(1, 10) == os.date("%Y-%m-%d")
end

local function isRainCode(code)
    code = tonumber(code) or -1
    return (code >= 51 and code <= 67)
        or (code >= 80 and code <= 82)
        or code >= 95
end

local function rainAdvice(weather)
    weather = weather or {}
    local next_twelve_probability = 0
    local next_twelve_rain_code = false
    for index = 1, math.min(12, #(weather.hours or {})) do
        local item = weather.hours[index]
        next_twelve_probability = math.max(next_twelve_probability,
            tonumber(item.precipitation_probability) or 0)
        if isRainCode(item.weather_code) then next_twelve_rain_code = true end
    end
    if #(weather.hours or {}) == 0 then
        local first_day = (weather.days or {})[1] or {}
        next_twelve_probability = tonumber(first_day.precipitation_probability_max) or 0
    end

    local tomorrow = (weather.days or {})[2] or {}
    local tomorrow_probability = tonumber(tomorrow.precipitation_probability_max) or 0
    local soon_rain = next_twelve_probability >= 50
        or next_twelve_rain_code
        or isRainCode(weather.weather_code)
    local tomorrow_rain = tomorrow.date ~= nil
        and (tomorrow_probability >= 50 or isRainCode(tomorrow.weather_code))

    if soon_rain and tomorrow_rain then
        return "降雨 " .. tostring(next_twelve_probability) .. "% · 近期带伞，明天仍有雨", "rain"
    elseif soon_rain then
        return "降雨 " .. tostring(next_twelve_probability) .. "% · 近期有雨，出门带伞", "rain"
    elseif tomorrow_rain then
        return "明日降雨 " .. tostring(tomorrow_probability) .. "% · 记得准备雨伞", "rain"
    end
    return "降雨 " .. tostring(next_twelve_probability) .. "% · 未来 12 小时无明显降雨", "cloud"
end

local function weatherWarning(weather)
    weather = weather or {}
    local thunderstorm = false
    local heavy_rain = false
    for _, item in ipairs(weather.hours or {}) do
        local code = tonumber(item.weather_code) or -1
        if code >= 95 then thunderstorm = true end
        if code == 65 or code == 67 or code == 82 then heavy_rain = true end
    end
    if thunderstorm then
        return "雷雨天气提示 · 尽量减少户外活动"
    end
    if heavy_rain then
        return "强降雨天气提示 · 注意道路积水"
    end
    local today = (weather.days or {})[1] or {}
    if (tonumber(today.temperature_max) or 0) >= 37 then
        return "高温天气提示 · 注意防暑补水"
    end
end

local function batteryPercent()
    local ok, capacity = pcall(function() return Device:getPowerDevice():getCapacity() end)
    if ok and capacity then return tostring(capacity) end
    return "--"
end

local function textBox(text, width, height, size, bold, alignment, font)
    return TextBoxWidget:new{
        text = tostring(text or ""),
        width = width,
        height = height,
        face = Font:getFace(font or "cfont", size),
        bold = bold or false,
        alignment = alignment or "left",
        height_overflow_show_ellipsis = true,
    }
end

local function horizontalLine(width, thickness)
    return LineWidget:new{
        dimen = Geom:new{ w = width, h = thickness or 1 },
        background = Blitbuffer.COLOR_BLACK,
    }
end

local function verticalLine(height, thickness)
    return LineWidget:new{
        dimen = Geom:new{ w = thickness or 1, h = height },
        background = Blitbuffer.COLOR_BLACK,
    }
end

local function iconWidget(name, width, height)
    return IconWidget:new{
        file = ICON_DIR .. name .. ".svg",
        width = width,
        height = height,
        alpha = true,
    }
end

local function iconLabel(name, label, width, height, icon_size, font_size, bold)
    local group = HorizontalGroup:new{
        align = "center",
        iconWidget(name, icon_size, icon_size),
        HorizontalSpan:new{ width = 6 },
        TextWidget:new{
            text = tostring(label or ""),
            face = Font:getFace("cfont", font_size),
            bold = bold or false,
        },
    }
    return CenterContainer:new{
        dimen = Geom:new{ w = width, h = height },
        group,
    }
end

local function iconLabelLeft(name, label, width, height, icon_size, font_size, bold)
    local group = HorizontalGroup:new{
        align = "center",
        iconWidget(name, icon_size, icon_size),
        HorizontalSpan:new{ width = 7 },
        TextWidget:new{
            text = tostring(label or ""),
            face = Font:getFace("cfont", font_size),
            bold = bold or false,
        },
    }
    return LeftContainer:new{
        dimen = Geom:new{ w = width, h = height },
        group,
    }
end

local function weatherSummaryCell(label, temperature, condition, meta, icon_name,
        width, height, compact)
    local icon_width = compact and 104 or 116
    local horizontal_padding = compact and 14 or 16
    local copy_width = width - icon_width - horizontal_padding * 2
    local copy = VerticalGroup:new{
        align = "left",
        textBox(label, copy_width, compact and 24 or 28,
            compact and 17 or 19, true),
        VerticalSpan:new{ width = compact and 1 or 3 },
        textBox(temperature, copy_width, compact and 49 or 60,
            compact and 43 or 50, true),
        textBox(condition, copy_width, compact and 27 or 31,
            compact and 20 or 22, true),
        textBox(meta, copy_width, compact and 23 or 26,
            compact and 13 or 14, true),
    }
    return CenterContainer:new{
        dimen = Geom:new{ w = width, h = height },
        HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = horizontal_padding },
            copy,
            CenterContainer:new{
                dimen = Geom:new{ w = icon_width, h = height },
                iconWidget(icon_name, compact and 78 or 88, compact and 78 or 88),
            },
            HorizontalSpan:new{ width = horizontal_padding },
        },
    }
end

local function invertedBar(text, width, height)
    return FrameContainer:new{
        padding = 0,
        margin = 0,
        bordersize = 0,
        radius = 0,
        background = Blitbuffer.COLOR_WHITE,
        invert = true,
        CenterContainer:new{
            dimen = Geom:new{ w = width, h = height },
            TextWidget:new{
                text = text,
                face = Font:getFace("cfont", 16),
                bold = true,
            },
        },
    }
end

local function focusSourceLabel(source)
    if source == "urgent_memo" then return "紧急提醒" end
    if source == "important_memo" then return "重要提醒" end
    if source == "weather" then return "天气提醒" end
    return "此刻问候"
end

local function focusCard(focus, width, height)
    local inner_width = width - 28
    local detail = tostring((focus or {}).detail or "")
    local content = VerticalGroup:new{
        align = "center",
        textBox(focusSourceLabel((focus or {}).source), inner_width, 24, 13, true, "center"),
        VerticalSpan:new{ width = 5 },
        textBox(utf8Truncate((focus or {}).text or "", 40), inner_width,
            detail ~= "" and 76 or 104, 25, true, "center"),
    }
    if detail ~= "" then
        table.insert(content, VerticalSpan:new{ width = 5 })
        table.insert(content, textBox(utf8Truncate(detail, 54),
            inner_width, 42, 14, true, "center"))
    end
    return FrameContainer:new{
        padding = 0,
        margin = 0,
        bordersize = 2,
        radius = 10,
        background = Blitbuffer.COLOR_WHITE,
        invert = (focus or {}).inverted or false,
        CenterContainer:new{
            dimen = Geom:new{ w = width - 4, h = height - 4 },
            content,
        },
    }
end

local function focusBanner(focus, width, height)
    local inverted = (focus or {}).inverted or false
    local border = inverted and 0 or 2
    local inner_width = width - border * 2 - 28
    local detail_width = 210
    local text_width = inner_width - detail_width - 12
    local detail = tostring((focus or {}).detail or "")
    local hide_label = (focus or {}).source == "urgent_memo"
    local left = VerticalGroup:new{ align = "left" }
    if not hide_label then
        table.insert(left, textBox(focusSourceLabel((focus or {}).source),
            text_width, 22, 12, true))
    end
    table.insert(left, textBox(utf8Truncate((focus or {}).text or "", 38),
        text_width, hide_label and 44 or 42, hide_label and 25 or 23, true))
    local right = textBox(utf8Truncate(detail, 34), detail_width, 48, 15,
        true, "right")
    return FrameContainer:new{
        padding = 0,
        margin = 0,
        bordersize = border,
        radius = inverted and 0 or 10,
        background = Blitbuffer.COLOR_WHITE,
        invert = inverted,
        CenterContainer:new{
            dimen = Geom:new{ w = width - border * 2, h = height - border * 2 },
            HorizontalGroup:new{
                align = "center",
                left,
                HorizontalSpan:new{ width = 12 },
                right,
            },
        },
    }
end

local function calendarSlice(label, value, width, height)
    local content = VerticalGroup:new{
        CenterContainer:new{
            dimen = Geom:new{ w = width, h = 25 },
            TextWidget:new{
                text = label,
                face = Font:getFace("smallinfofont", 12),
            },
        },
        CenterContainer:new{
            dimen = Geom:new{ w = width, h = 36 },
            TextWidget:new{
                text = value,
                face = Font:getFace("cfont", 20),
                bold = true,
            },
        },
    }
    return CenterContainer:new{
        dimen = Geom:new{ w = width, h = height },
        content,
    }
end

local Panel = InputContainer:extend{
    width = 100,
    height = 100,
    padding = 14,
    callback = nil,
}

function Panel:init()
    local border = 2
    local inner_width = self.width - (self.padding + border) * 2
    local inner_height = self.height - (self.padding + border) * 2
    local content = TopContainer:new{
        dimen = Geom:new{ w = inner_width, h = inner_height },
        self.content,
    }
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self[1] = FrameContainer:new{
        padding = self.padding,
        margin = 0,
        bordersize = border,
        radius = 10,
        background = Blitbuffer.COLOR_WHITE,
        content,
    }
    if self.callback then
        self.ges_events.TapPanel = {
            GestureRange:new{ ges = "tap", range = self.dimen },
        }
    end
end

function Panel:onTapPanel()
    if self.callback then
        self.callback()
        return true
    end
end

local IconButton = InputContainer:extend{
    width = 40,
    height = 40,
    icon = "info",
    icon_size = 22,
    callback = nil,
}

function IconButton:init()
    local border = 1
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self[1] = FrameContainer:new{
        padding = 0,
        margin = 0,
        bordersize = border,
        radius = 7,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = self.width - border * 2, h = self.height - border * 2 },
            iconWidget(self.icon, self.icon_size, self.icon_size),
        },
    }
    self.ges_events.TapIconButton = {
        GestureRange:new{ ges = "tap", range = self.dimen },
    }
end

function IconButton:onTapIconButton()
    if self.callback then self.callback() end
    return true
end

local NavItem = InputContainer:extend{
    width = 100,
    height = 84,
    icon = "dashboard",
    label = "",
    selected = false,
    callback = nil,
}

function NavItem:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    local indicator
    if self.selected then
        indicator = horizontalLine(58, 4)
    else
        indicator = VerticalSpan:new{ width = 4 }
    end
    local content = VerticalGroup:new{
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = 40 },
            iconWidget(self.icon, 24, 24),
        },
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = 34 },
            TextWidget:new{
                text = self.label,
                face = Font:getFace("cfont", 16),
                bold = self.selected,
            },
        },
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = 10 },
            indicator,
        },
    }
    self[1] = CenterContainer:new{
        dimen = self.dimen,
        content,
    }
    self.ges_events.TapNavItem = {
        GestureRange:new{ ges = "tap", range = self.dimen },
    }
end

function NavItem:onTapNavItem()
    if self.callback then self.callback() end
    return true
end

local Dashboard = InputContainer:extend{
    covers_fullscreen = true,
    stop_events_propagation = true,
}

function Dashboard:init()
    self.dimen = Geom:new{ w = Screen:getWidth(), h = Screen:getHeight() }
    self.page = self.page or "home"
    self.ges_events.SwipeToClose = {
        GestureRange:new{ ges = "swipe", range = self.dimen },
    }
    self.ges_events.MultiSwipeToClose = {
        GestureRange:new{ ges = "multiswipe", range = self.dimen },
    }

    local footer = self:buildFooter()
    if self.page == "agent" then
        self.ink = require("agentscreen"):new{
            dashboard = self,
            dimen = Geom:new{ w = self.dimen.w, h = self.dimen.h - footer:getSize().h },
            data = self.agent_data,
        }
        self[1] = FrameContainer:new{
            padding = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            VerticalGroup:new{ self.ink, footer },
        }
        return
    end
    local header = self:buildHeader()
    local body_height = self.dimen.h - header:getSize().h - footer:getSize().h
    local page_widget = self:buildPage(body_height)
    local page_height = page_widget:getSize().h
    local body = TopContainer:new{
        dimen = Geom:new{ w = self.dimen.w, h = body_height },
        CenterContainer:new{
            dimen = Geom:new{ w = self.dimen.w, h = page_height },
            page_widget,
        },
    }

    self[1] = FrameContainer:new{
        padding = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            header,
            body,
            footer,
        },
    }
end

function Dashboard:showConnectionInfo()
    local state = self.state or {}
    local address = state.ip and state.ip ~= "" and state.ip or "Wi-Fi 尚未分配地址"
    UIManager:show(InfoMessage:new{
        text = "Tito KPW Board 在线信息\n\n"
            .. "面板  http://" .. address .. ":8787\n"
            .. "SSH   " .. address .. ":2222\n"
            .. "自动巡检  每 30 分钟\n"
            .. "定时提示  在时间边界自动刷新\n"
            .. "电量  " .. batteryPercent() .. "%\n\n"
            .. "点顶部“同步”可立即刷新。",
    })
end

function Dashboard:buildHeader()
    local width = self.dimen.w
    local content_width = width - 44
    local row_height = 70
    local action_width = 136
    local title_width = math.floor((content_width - action_width) / 2)
    local date_width = content_width - title_width - action_width
    local date = batteryPercent() .. "%"
    local title = ((self.state or {}).config or {}).title or "Tito KPW Board"

    local title_widget = textBox(utf8Truncate(title, 18), title_width, 32, 17, true, "left")

    local actions = HorizontalGroup:new{ align = "center" }
    table.insert(actions, IconButton:new{
        width = 40,
        height = 40,
        icon = "chevron-left",
        icon_size = 22,
        callback = function() self.plugin:closeDashboard() end,
    })
    table.insert(actions, HorizontalSpan:new{ width = 8 })
    table.insert(actions, IconButton:new{
        width = 40,
        height = 40,
        icon = "refresh",
        icon_size = 21,
        callback = function() self.plugin:refreshCurrent() end,
    })
    table.insert(actions, HorizontalSpan:new{ width = 8 })
    table.insert(actions, IconButton:new{
        width = 40,
        height = 40,
        icon = "info",
        icon_size = 22,
        callback = function() self:showConnectionInfo() end,
    })

    local date_widget = textBox(date, date_width, 32, 17, true, "right")
    local row = HorizontalGroup:new{
        align = "center",
        title_widget,
        CenterContainer:new{
            dimen = Geom:new{ w = action_width, h = 46 },
            actions,
        },
        CenterContainer:new{
            dimen = Geom:new{ w = date_width, h = 46 },
            date_widget,
        },
    }
    return VerticalGroup:new{
        CenterContainer:new{
            dimen = Geom:new{ w = width, h = row_height - 2 },
            row,
        },
        horizontalLine(width, 2),
    }
end

function Dashboard:buildFooter()
    local width = self.dimen.w
    local content_width = width - 44
    local footer_height = 96
    local items = {
        { "Agent", "agent", "agent" },
        { "看板", "home", "dashboard" },
        { "天气", "weather", "cloud" },
        { "备忘", "memos", "memo" },
    }
    local item_width = math.floor(content_width / #items)
    local tabs = HorizontalGroup:new{ align = "top" }
    for index, item in ipairs(items) do
        local selected = item[2] == self.page
            or (item[2] == "weather" and self.page:match("^weather") ~= nil)
        local current_width = index == #items and content_width - item_width * (index - 1) or item_width
        table.insert(tabs, NavItem:new{
            width = current_width,
            height = footer_height,
            label = item[1],
            icon = item[3],
            selected = selected,
            callback = function() self.plugin:showDashboard(item[2]) end,
        })
    end
    return VerticalGroup:new{
        horizontalLine(width, 2),
        CenterContainer:new{
            dimen = Geom:new{ w = width, h = footer_height },
            tabs,
        },
    }
end

function Dashboard:buildPage(body_height)
    if self.page:match("^weather") then
        return self:buildWeather(body_height)
    elseif self.page == "memos" then
        return self:buildMemos(body_height)
    end
    return self:buildHome(body_height)
end

function Dashboard:buildHome(body_height)
    local margin = 22
    local width = self.dimen.w - margin * 2
    local card_padding = 20
    local weather_inner = width - (card_padding + 2) * 2
    -- The memo section has no outer panel, so it should use the same outer
    -- edges as the weather card instead of inheriting its content padding.
    local memo_inner = width
    local state = self.state or {}
    local config = state.config or {}
    local weather = state.weather or {}
    local focus = state.focus
    local available = hasWeather(state)
    local today = (weather.days or {})[1] or {}
    local tomorrow = (weather.days or {})[2] or {}
    local hours = available and upcomingWeatherHours(weather.hours) or {}
    local calendar = Calendar.get()
    local advice, advice_icon
    if available then
        advice, advice_icon = rainAdvice(weather)
    else
        advice, advice_icon = "设置城市后自动生成出门提示", "info"
    end
    local warning = available and weatherWarning(weather) or nil
    if focus and focus.source == "weather" and focus.inverted then warning = nil end
    local compact_weather = focus ~= nil
    local weather_top_inset = compact_weather and 4 or (warning and 6 or 13)
    local top_row_height = compact_weather and (warning and 150 or 165)
        or (warning and 185 or 200)
    local hourly_height = compact_weather and (warning and 92 or 108)
        or (warning and 120 or 149)
    local hourly_time_height = compact_weather and 22 or (warning and 26 or 28)
    local hourly_icon_height = compact_weather and 48 or (warning and 56 or 72)
    local hourly_temp_height = compact_weather and 30 or (warning and 34 or 40)
    local divider_width = 2
    local left_width = math.floor((weather_inner - divider_width) / 2)
    local right_width = weather_inner - divider_width - left_width
    local tomorrow_condition = tomorrow.date and weatherText(tomorrow.weather_code) or "待更新"
    local tomorrow_temperature = tomorrow.date
        and (rounded(tomorrow.temperature_max) .. "°") or "--°"
    local tomorrow_meta = tomorrow.date and ("降雨 "
        .. tostring(tomorrow.precipitation_probability_max or 0) .. "%  ·  "
        .. rounded(tomorrow.temperature_min) .. "°—"
        .. rounded(tomorrow.temperature_max) .. "°") or "降雨 --%  ·  --°—--°"

    local top_row
    if available then
        top_row = CenterContainer:new{
            dimen = Geom:new{ w = weather_inner, h = top_row_height },
            HorizontalGroup:new{
                align = "center",
                weatherSummaryCell(config.location_name or "天气",
                    rounded(weather.temperature) .. "°",
                    weatherText(weather.weather_code),
                    "体感 " .. rounded(weather.apparent_temperature) .. "°  ·  "
                        .. rounded(today.temperature_min) .. "°—"
                        .. rounded(today.temperature_max) .. "°",
                    weatherHeroIconName(weather.weather_code), left_width,
                    top_row_height, compact_weather),
                verticalLine(top_row_height - 8, divider_width),
                weatherSummaryCell("明日天气", tomorrow_temperature,
                    tomorrow_condition, tomorrow_meta,
                    weatherHeroIconName(tomorrow.weather_code), right_width,
                    top_row_height, compact_weather),
            },
        }
    else
        top_row = CenterContainer:new{
            dimen = Geom:new{ w = weather_inner, h = top_row_height },
            HorizontalGroup:new{
                align = "center",
                weatherSummaryCell(config.location_name and "天气待刷新" or "天气尚未设置",
                    "--°", config.location_name and "点按立即更新" or "点按选择城市",
                    "体感 --°  ·  --°—--°", weatherHeroIconName(nil),
                    left_width, top_row_height, compact_weather),
                verticalLine(top_row_height - 8, divider_width),
                weatherSummaryCell("明日天气", "--°", "待更新",
                    "降雨 --%  ·  --°—--°", weatherHeroIconName(nil),
                    right_width, top_row_height, compact_weather),
            },
        }
    end

    local hourly = HorizontalGroup:new{ align = "top" }
    local cell_width = math.floor(weather_inner / 6)
    for display_index = 1, 6 do
        local index = (display_index - 1) * 2 + 1
        local item = hours[index] or {}
        local current_width = display_index == 6 and weather_inner - cell_width * 5 or cell_width
        local cell = VerticalGroup:new{
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = hourly_time_height },
                TextWidget:new{
                    text = hourText(item.time) .. ":00",
                    face = Font:getFace("cfont", 14),
                    bold = false,
                },
            },
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = hourly_icon_height },
                iconWidget(weatherIconName(item.weather_code), 42, 42),
            },
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = hourly_temp_height },
                TextWidget:new{
                    text = item.time and (rounded(item.temperature) .. "°") or "--",
                    face = Font:getFace("cfont", 19),
                    bold = true,
                },
            },
        }
        table.insert(hourly, cell)
    end

    local weather_content = VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = weather_top_inset },
        top_row,
        VerticalSpan:new{ width = 10 },
        horizontalLine(weather_inner, 2),
        iconLabelLeft(advice_icon, advice, weather_inner, 44, 18, 15, true),
        horizontalLine(weather_inner, 2),
    }
    if warning then
        table.insert(weather_content, VerticalSpan:new{ width = 8 })
        table.insert(weather_content, invertedBar(warning, weather_inner, 34))
        table.insert(weather_content, VerticalSpan:new{ width = 8 })
    else
        table.insert(weather_content, VerticalSpan:new{ width = 10 })
    end
    table.insert(weather_content, CenterContainer:new{
        dimen = Geom:new{ w = weather_inner, h = hourly_height },
        hourly,
    })

    local memos = state.memos or {}
    local tile_gap = 10
    local tile_width = math.floor((memo_inner - tile_gap * 2) / 3)
    local tile_height = 136
    local tile_inner_width = tile_width - 24
    local tile_inner_height = tile_height - 24
    local tiles = HorizontalGroup:new{ align = "center" }
    local tile_count = 0

    for index = 1, math.min(3, #memos) do
        local item = memos[index]
        local active = item.id == state.active_memo_id
        if tile_count > 0 then table.insert(tiles, HorizontalSpan:new{ width = tile_gap }) end
        table.insert(tiles, Panel:new{
            width = tile_width,
            height = tile_height,
            padding = 10,
            content = VerticalGroup:new{
                align = "left",
                textBox((active and "● 当前" or priorityText(item.priority))
                    .. " · " .. memoTime(item), tile_inner_width, 24, 12, true),
                VerticalSpan:new{ width = 4 },
                textBox(utf8Truncate(oneLine(item.text), 45),
                    tile_inner_width, tile_inner_height - 28, 16, active),
            },
            callback = function()
                UIManager:show(InfoMessage:new{ text = item.text or "" })
            end,
        })
        tile_count = tile_count + 1
    end

    if #memos <= 3 and tile_count < 3 then
        if tile_count > 0 then table.insert(tiles, HorizontalSpan:new{ width = tile_gap }) end
        table.insert(tiles, Panel:new{
            width = tile_width,
            height = tile_height,
            padding = 10,
            content = VerticalGroup:new{
                CenterContainer:new{
                    dimen = Geom:new{ w = tile_inner_width, h = 70 },
                    iconWidget("plus", 38, 38),
                },
                textBox("新建备忘", tile_inner_width, 34, 15, true, "center"),
            },
            callback = function() self.plugin:newMemo() end,
        })
    end

    local memo_group = VerticalGroup:new{
        align = "left",
        HorizontalGroup:new{
            align = "center",
            textBox("备忘", memo_inner - 120, 34, 23, true),
            textBox(#memos > 3 and ("···  共 " .. tostring(#memos) .. " 条")
                or (tostring(#memos) .. " 条"), 120, 34, 15, false, "right"),
        },
        VerticalSpan:new{ width = 6 },
        CenterContainer:new{
            dimen = Geom:new{ w = memo_inner, h = tile_height },
            tiles,
        },
    }

    local group = VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = 8 },
        Panel:new{
            width = width,
            height = 82,
            padding = 0,
            content = HorizontalGroup:new{
                align = "center",
                calendarSlice("日期", calendar.date, 235, 78),
                verticalLine(78, 2),
                calendarSlice(calendar.status, calendar.weekday, 235, 78),
                verticalLine(78, 2),
                calendarSlice(calendar.holiday_label, calendar.holiday_value, 236, 78),
            },
        },
    }
    if focus then
        table.insert(group, VerticalSpan:new{ width = 12 })
        table.insert(group, focusBanner(focus, width, 72))
    end
    table.insert(group, VerticalSpan:new{ width = focus and 12 or 14 })
    table.insert(group, Panel:new{
        width = width,
        height = compact_weather and 410 or 480,
        padding = card_padding,
        content = weather_content,
        callback = function()
            if available then
                self.plugin:showDashboard("weather")
            elseif config.location_name then
                self.plugin:refreshWeather()
            else
                self.plugin:editLocation()
            end
        end,
    })
    table.insert(group, VerticalSpan:new{ width = compact_weather and 14 or 18 })
    table.insert(group, CenterContainer:new{
        dimen = Geom:new{ w = width, h = 220 },
        memo_group,
    })
    return group
end

function Dashboard:buildWeather(body_height)
    local margin = 22
    local width = self.dimen.w - margin * 2
    local inner_width = width - 44
    local state = self.state or {}
    local config = state.config or {}
    local weather = state.weather or {}

    if not hasWeather(state) then
        local configured = config.location_name ~= nil and config.location_name ~= ""
        return VerticalGroup:new{
            align = "center",
            VerticalSpan:new{ width = 24 },
            Panel:new{
                width = width,
                height = 320,
                padding = 20,
                content = VerticalGroup:new{
                    align = "left",
                    textBox("天气", inner_width, 46, 28, true),
                    horizontalLine(inner_width, 1),
                    VerticalSpan:new{ width = 25 },
                    textBox(configured and "天气缓存需要更新" or "尚未设置城市",
                        inner_width, 54, 29, true),
                    VerticalSpan:new{ width = 12 },
                    textBox(configured and "缓存已经跨天；点按这里立即获取最新天气。"
                        or "点按这里输入城市名，之后可查看未来 12 小时和 5 天预报。",
                        inner_width, 100, 20, false),
                },
                callback = function()
                    if configured then self.plugin:refreshWeather()
                    else self.plugin:editLocation() end
                end,
            },
        }
    end

    local hours = upcomingWeatherHours(weather.hours)
    local days = weather.days or {}
    local today = days[1] or {}
    local group = VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = 16 },
    }

    local summary = HorizontalGroup:new{
        align = "center",
        VerticalGroup:new{
            align = "left",
            textBox(config.location_name or "天气", 390, 42, 25, true),
            textBox(rounded(weather.temperature) .. "°  " .. weatherText(weather.weather_code),
                390, 58, 35, true),
            textBox("体感 " .. rounded(weather.apparent_temperature) .. "°  ·  今日 "
                .. rounded(today.temperature_max) .. "° / " .. rounded(today.temperature_min) .. "°",
                430, 32, 17, false),
        },
        HorizontalSpan:new{ width = width - 430 - 125 },
        CenterContainer:new{
            dimen = Geom:new{ w = 125, h = 102 },
            iconWidget(weatherHeroIconName(weather.weather_code), 92, 92),
        },
    }
    table.insert(group, summary)
    table.insert(group, VerticalSpan:new{ width = 8 })
    table.insert(group, horizontalLine(width, 2))
    table.insert(group, VerticalSpan:new{ width = 12 })
    table.insert(group, textBox("未来 24 小时 · 每 2 小时", width, 34, 21, true))
    table.insert(group, VerticalSpan:new{ width = 6 })

    local hourly = HorizontalGroup:new{ align = "top" }
    local hour_width = math.floor(width / 12)
    for display_index = 1, 12 do
        local index = (display_index - 1) * 2 + 1
        local item = hours[index] or {}
        local current_width = display_index == 12 and width - hour_width * 11 or hour_width
        table.insert(hourly, VerticalGroup:new{
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = 20 },
                TextWidget:new{
                    text = hourText(item.time),
                    face = Font:getFace("cfont", 11),
                    bold = true,
                },
            },
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = 38 },
                iconWidget(weatherIconName(item.weather_code), 28, 28),
            },
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = 24 },
                TextWidget:new{
                    text = item.time and (rounded(item.temperature) .. "°") or "--",
                    face = Font:getFace("cfont", 15),
                    bold = true,
                },
            },
            CenterContainer:new{
                dimen = Geom:new{ w = current_width, h = 21 },
                TextWidget:new{
                    text = item.time and (tostring(item.precipitation_probability or 0) .. "%") or "--",
                    face = Font:getFace("cfont", 11),
                },
            },
        })
    end
    table.insert(group, hourly)
    table.insert(group, VerticalSpan:new{ width = 10 })
    table.insert(group, horizontalLine(width, 1))
    table.insert(group, VerticalSpan:new{ width = 10 })
    table.insert(group, textBox("未来 5 天", width, 34, 21, true))

    local day_row_height = 62
    for index = 1, 5 do
        local item = days[index] or {}
        local day_row = HorizontalGroup:new{
            align = "center",
            textBox(dayText(item.date, index), 110, 42, 19, true),
            CenterContainer:new{
                dimen = Geom:new{ w = 70, h = 42 },
                iconWidget(weatherIconName(item.weather_code), 32, 32),
            },
            textBox(item.date and weatherText(item.weather_code) or "--", 130, 42, 17, false),
            textBox(item.date and (rounded(item.temperature_max) .. "° / "
                .. rounded(item.temperature_min) .. "°") or "--", 170, 42, 19, true, "center"),
            iconLabel("droplet",
                item.date and (tostring(item.precipitation_probability_max or 0) .. "%") or "--",
                120, 42, 18, 16, false),
            CenterContainer:new{
                dimen = Geom:new{ w = width - 600, h = 42 },
                iconWidget("chevron-right", 22, 22),
            },
        }
        table.insert(group, CenterContainer:new{
            dimen = Geom:new{ w = width, h = day_row_height },
            day_row,
        })
        if index < 5 then table.insert(group, horizontalLine(width, 1)) end
    end

    table.insert(group, VerticalSpan:new{ width = 9 })
    table.insert(group, Button:new{
        text = "更换城市",
        width = width,
        height = 44,
        text_font_size = 16,
        radius = 0,
        margin = 0,
        padding_v = 4,
        callback = function() self.plugin:editLocation() end,
        show_parent = self,
    })
    return group
end

function Dashboard:buildMemos(body_height)
    local margin = 22
    local width = self.dimen.w - margin * 2
    local state = self.state or {}
    local memos = state.memos or {}
    local group = VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = 18 },
    }

    local half = math.floor(width / 2)
    table.insert(group, HorizontalGroup:new{
        align = "center",
        Button:new{
            text = "＋ 新建备忘",
            width = half,
            height = 52,
            text_font_size = 19,
            text_font_bold = true,
            radius = 0,
            margin = 0,
            padding_v = 5,
            callback = function() self.plugin:newMemo() end,
            show_parent = self,
        },
        Button:new{
            text = "切换下一条",
            width = width - half,
            height = 52,
            text_font_size = 18,
            radius = 0,
            margin = 0,
            padding_v = 5,
            callback = function() self.plugin:nextMemo() end,
            show_parent = self,
        },
    })
    table.insert(group, VerticalSpan:new{ width = 16 })

    if #memos == 0 then
        table.insert(group, Panel:new{
            width = width,
            height = 250,
            padding = 20,
            content = VerticalGroup:new{
                align = "left",
                textBox("还没有备忘", width - 42, 50, 27, true),
                VerticalSpan:new{ width = 14 },
                textBox("点上方“新建备忘”直接输入；保存后会立即回到列表。", width - 42, 100, 20, false),
            },
            callback = function() self.plugin:newMemo() end,
        })
        return group
    end

    local visible = math.min(5, #memos)
    local row_height = math.min(116, math.floor((body_height - 108) / visible))
    local delete_width = 86
    for index = 1, visible do
        local item = memos[index]
        local active = item.id == state.active_memo_id
        local content_width = width - delete_width - 24
        local row_content = VerticalGroup:new{
            align = "left",
            textBox((active and "● 当前显示  ·  " or "")
                .. priorityText(item.priority) .. "  ·  " .. memoTime(item),
                content_width, 28, 15, true),
            textBox(utf8Truncate(oneLine(item.text), 42), content_width, row_height - 48, 20, active),
        }
        local row = HorizontalGroup:new{
            align = "center",
            Panel:new{
                width = width - delete_width - 8,
                height = row_height,
                padding = 10,
                content = row_content,
                callback = function()
                    UIManager:show(InfoMessage:new{ text = item.text or "" })
                end,
            },
            HorizontalSpan:new{ width = 8 },
            Button:new{
                text = "删除",
                width = delete_width,
                height = row_height,
                text_font_size = 16,
                radius = 6,
                margin = 0,
                padding_h = 3,
                padding_v = 5,
                callback = function() self.plugin:deleteMemo(item.id) end,
                show_parent = self,
            },
        }
        table.insert(group, row)
        if index < visible then table.insert(group, VerticalSpan:new{ width = 8 }) end
    end
    if #memos > visible then
        table.insert(group, VerticalSpan:new{ width = 10 })
        table.insert(group, textBox("另有 " .. tostring(#memos - visible)
            .. " 条，可在局域网页面管理", width, 30, 15, false, "center"))
    end
    return group
end

function Dashboard:onShow()
    UIManager:setDirty(self, "full")
    self.plugin:markReady()
end

function Dashboard:onCloseWidget()
    UIManager:setDirty(nil, "full")
    if not self.replacing then self.plugin:onDashboardClosed(self) end
end

function Dashboard:onClose()
    self.plugin:closeDashboard()
    return true
end

function Dashboard:onReturn()
    return self:onClose()
end

function Dashboard:onSwipeToClose(_, ges)
    if ges and ges.direction == "south" then return self:onClose() end
    return false
end

function Dashboard:onMultiSwipeToClose()
    return self:onClose()
end

return Dashboard
