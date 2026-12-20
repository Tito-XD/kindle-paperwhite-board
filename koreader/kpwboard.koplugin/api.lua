local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local http = require("socket.http")

local API = {
    base_url = "http://127.0.0.1:8787",
}

local function decodeBody(body)
    if body == "" then
        return {}
    end
    local value, err = rapidjson.decode(body)
    if value == nil then
        return nil, err or "invalid JSON response"
    end
    return value
end

function API:request(method, path, payload)
    local file = io.open("/mnt/us/kpw-board/board.token", "r")
    if not file then return nil, "缺少 board.token" end
    local token = file:read("*l")
    file:close()
    if not token or not token:match("^[!-~]+$") then return nil, "请检查 board.token" end
    local chunks = {}
    local body
    if payload ~= nil then
        local ok, encoded = pcall(rapidjson.encode, payload)
        if not ok then
            return nil, tostring(encoded)
        end
        body = encoded
    end

    local headers = {
        ["Accept"] = "application/json",
        ["Authorization"] = "Bearer " .. token,
    }
    if body then
        headers["Content-Type"] = "application/json; charset=utf-8"
        headers["Content-Length"] = tostring(#body)
    end

    local old_timeout = http.TIMEOUT
    http.TIMEOUT = 25
    local ok, code, _, status = http.request{
        url = self.base_url .. path,
        method = method,
        headers = headers,
        source = body and ltn12.source.string(body) or nil,
        sink = ltn12.sink.table(chunks),
    }
    http.TIMEOUT = old_timeout

    local response_body = table.concat(chunks)
    if not ok then
        return nil, tostring(status or code or "cannot reach Tito KPW Board")
    end
    code = tonumber(code)
    local decoded, decode_err = decodeBody(response_body)
    if not decoded then
        return nil, decode_err
    end
    if not code or code < 200 or code >= 300 then
        return nil, decoded.error or status or ("HTTP " .. tostring(code))
    end
    return decoded
end

function API:getState()
    local state, err = self:request("GET", "/api/v1/state")
    -- Empty Go slices arrive as JSON null. rapidjson.null is truthy userdata.
    if state then
        if type(state.memos) ~= "table" then state.memos = {} end
        if type(state.config) ~= "table" then state.config = {} end
        if type(state.config.focus_rules) ~= "table" then state.config.focus_rules = {} end
        if type(state.weather) ~= "table" then state.weather = {} end
        if type(state.weather.hours) ~= "table" then state.weather.hours = {} end
        if type(state.weather.days) ~= "table" then state.weather.days = {} end
        if type(state.focus) ~= "table" then state.focus = nil end
    end
    return state, err
end

function API:addMemo(text, priority)
    return self:request("POST", "/api/v1/message", {
        text = text,
        priority = priority or 0,
    })
end

function API:deleteMemo(id)
    return self:request("DELETE", "/api/v1/memos/" .. id)
end

function API:nextMemo()
    return self:request("POST", "/api/v1/next", {})
end

function API:setLocation(query)
    return self:request("POST", "/api/v1/weather/location", { query = query })
end

function API:refreshWeather()
    return self:request("POST", "/api/v1/weather/refresh", {})
end

function API:syncCloud()
    return self:request("POST", "/api/v1/cloud/sync", {})
end

function API:runMaintenance()
    return self:request("POST", "/api/v1/maintenance", {})
end

return API
