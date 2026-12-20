-- Run from the repository root with lua tools/test_kpw2_alert.lua.
-- Use a private Lua environment. No Kindle files, shell commands or settings.
local root = "koreader/kpwboard.koplugin/"
local function noop() end
local function fail() error("simulated hardware failure") end
local function identity(_, t) return t end
local function instance(class, fields)
    return setmetatable(fields or {}, { __index = class })
end

local ui, shared, device = {}, {}, {}
local modules = {
    device = device, pluginshare = shared, ["ui/uimanager"] = ui,
    ["ui/widget/container/widgetcontainer"] = { extend = identity },
    ["ui/widget/container/inputcontainer"] = { extend = identity },
    ["ui/gesturerange"] = { new = identity },
}
local commands = {}
local env = {
    assert = assert, type = type, setmetatable = setmetatable, pcall = pcall,
    math = math, ipairs = ipairs, require = function(name) return modules[name] or {} end,
    os = {
        remove = noop,
        execute = function(command)
            commands[#commands + 1] = assert(command:match("preventScreenSaver ([01])"))
            return true
        end,
    },
}
local function plugin(name)
    local chunk = assert(loadfile(root .. name .. ".lua", "t", env))
    if setfenv then setfenv(chunk, env) end
    return chunk()
end

local Alert = plugin("inkalert")
modules.inkalert = Alert
local Ink, Board = plugin("agentscreen"), plugin("main")

function ui:scheduleIn(seconds, fn)
    assert(seconds == 1.5 and not self.pending, "expected one 1.5 s timer")
    self.pending = fn
end
function ui:unschedule(fn)
    if self.pending == fn then self.pending = nil end
end
function ui:advance()
    local fn = assert(self.pending, "missing next pulse")
    self.pending = nil
    fn()
end

local function setup(level)
    assert(not ui.pending, "previous timer leaked")
    local power = { lipc_handle = {}, fl_max = 25, level = level, writes = 0 }
    function power:frontlightIntensityHW() return self.level end
    function power:setIntensityHW(new)
        self.level, self.writes = new, self.writes + 1
    end
    device.getPowerDevice = function() return power end
    local ink = instance(Ink, { ges_events = {}, visible = true })
    ink:init()
    return ink.alert, power, ink
end

local function work(...)
    local pages = {}
    for i, state in ipairs({ ... }) do pages[i] = { state = state } end
    return { mode = "work", pages = pages }
end

for _, level in ipairs({ 0, 1, 16, 25 }) do
    local alert, power, ink = setup(level)
    alert:update(work("working", "error", "done", "idle", "unknown"))
    assert(power.writes == 0 and not ui.pending)
    alert:update(work("working", "question"))
    local first = level >= 16 and 0 or 16
    assert(power.level == first and ui.pending)
    alert:update(work("question"))
    alert:update(work("approval", "question"))
    assert(power.writes == 1, "a pending request restarted the pulse")
    ui:advance()
    assert(power.level == (first == 0 and level or 0))
    ui:advance()
    assert(power.level == first)
    alert:update(work("working"))
    assert(power.level == level and not ui.pending)
    for _, mode in ipairs({ "offline", "away", "paused", "quiet", "sleep" }) do
        local data = work("approval")
        alert:update(data)
        assert(ui.pending and power.level == first)
        data.mode = mode
        alert:update(data)
        assert(power.level == level and not ui.pending, mode)
    end
    alert:update(work("approval"))
    local late = ui.pending
    ink:setVisible(false)
    late()
    assert(not ui.pending and power.level == level)
end

for _, broken in ipairs({
    { lipc_handle = false }, { frontlightIntensityHW = fail },
    { frontlightIntensityHW = noop }, { setIntensityHW = fail },
    { frontlightIntensityHW = function() return 26 end },
}) do
    local alert, power = setup(7)
    for key, value in pairs(broken) do power[key] = value end
    alert:update(work("approval"))
    assert(not ui.pending and power.writes == 0)
end

-- If the next pulse fails, cancel it and retry the original setting.
local alert, power = setup(7)
alert:update(work("question"))
local write = power.setIntensityHW
function power:setIntensityHW(value)
    if value == 0 then fail() end
    write(self, value)
end
ui:advance()
assert(power.level == 7 and not ui.pending)

local function awake(previous)
    shared.pause_auto_suspend = previous
    local a, p, ink = setup(1)
    local board = instance(Board, { widget = {} })
    local count = #commands
    board:setAgentAwake(true)
    board.widget.ink, board.sleeping = ink, true
    board:setAgentAwake(true)
    assert(#commands == count, "unexpected sleep inhibitor")
    board.sleeping = false
    board:setAgentAwake(true)
    board:setAgentAwake(true)
    assert(shared.keepalive and shared.pause_auto_suspend)
    a:update(work("approval"))
    board:onExit()
    board:stopInk()
    assert(not ui.pending and p.level == 1 and not ink.visible)
    assert(not shared.keepalive and shared.pause_auto_suspend == previous)
    assert(#commands == count + 2 and commands[count + 1] == "1" and commands[count + 2] == "0")
end
awake(nil)
awake(false)
awake(true)
print("KPW2 alert, brightness restoration and sleep cleanup checks passed")
