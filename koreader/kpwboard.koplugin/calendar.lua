local Calendar = {}

-- 国务院办公厅关于 2026 年部分节假日安排的通知
-- 国办发明电〔2025〕7号。独立成表，方便每年替换而不改界面代码。
local years = {
    [2026] = {
        holidays = {
            { name = "元旦", start = "2026-01-01", finish = "2026-01-03" },
            { name = "春节", start = "2026-02-15", finish = "2026-02-23" },
            { name = "清明节", start = "2026-04-04", finish = "2026-04-06" },
            { name = "劳动节", start = "2026-05-01", finish = "2026-05-05" },
            { name = "端午节", start = "2026-06-19", finish = "2026-06-21" },
            { name = "中秋节", start = "2026-09-25", finish = "2026-09-27" },
            { name = "国庆节", start = "2026-10-01", finish = "2026-10-07" },
        },
        adjusted_workdays = {
            ["2026-01-04"] = true,
            ["2026-02-14"] = true,
            ["2026-02-28"] = true,
            ["2026-05-09"] = true,
            ["2026-09-20"] = true,
            ["2026-10-10"] = true,
        },
    },
}

local weekdays = {
    "星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六",
}

local function dateTimestamp(date)
    local year, month, day = date:match("(%d%d%d%d)%-(%d%d)%-(%d%d)")
    return os.time{
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = 12,
    }
end

local function daysBetween(from_date, to_date)
    return math.floor((dateTimestamp(to_date) - dateTimestamp(from_date)) / 86400 + 0.5)
end

function Calendar.get(timestamp)
    timestamp = timestamp or os.time()
    local now = os.date("*t", timestamp)
    local date = os.date("%Y-%m-%d", timestamp)
    local result = {
        date = tostring(now.month) .. "月" .. tostring(now.day) .. "日",
        weekday = weekdays[now.wday],
        status = (now.wday == 1 or now.wday == 7) and "休息日" or "工作日",
        note = "",
        holiday_label = "日历状态",
        holiday_value = (now.wday == 1 or now.wday == 7) and "休息日" or "工作日",
    }

    local data = years[now.year]
    if not data then return result end

    if data.adjusted_workdays[date] then
        result.status = "调休上班"
        result.holiday_label = "今日安排"
        result.holiday_value = "调休上班"
    end

    for _, holiday in ipairs(data.holidays) do
        if date >= holiday.start and date <= holiday.finish then
            result.status = holiday.name .. "假期"
            result.holiday_label = "今日节假日"
            result.holiday_value = holiday.name
            local position = daysBetween(holiday.start, date) + 1
            local total = daysBetween(holiday.start, holiday.finish) + 1
            result.note = "假期第 " .. tostring(position) .. " / " .. tostring(total) .. " 天"
            return result
        end
    end

    for _, holiday in ipairs(data.holidays) do
        if date < holiday.start then
            local remaining = daysBetween(date, holiday.start)
            result.note = "距" .. holiday.name .. " " .. tostring(remaining) .. " 天"
            result.holiday_label = "下一节假日"
            result.holiday_value = holiday.name .. " " .. tostring(remaining) .. "天"
            break
        end
    end
    return result
end

return Calendar
