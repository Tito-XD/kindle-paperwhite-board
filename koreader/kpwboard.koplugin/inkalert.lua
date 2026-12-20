-- Only touch physical light levels. KOReader keeps its remembered intensity
-- and resume settings, and the e-ink panel is never redrawn by this timer.
local Alert = {}
Alert.__index = Alert

function Alert.pending(page)
    return type(page) == "table" and (page.state == "approval" or page.state == "question")
end

function Alert.new(power, ui)
    local self = setmetatable({ power = power, ui = ui }, Alert)
    self.tick = function()
        if self.original == nil then return end
        self.lit = not self.lit
        local level = self.lit and self.bright or 0
        if not pcall(power.setIntensityHW, power, level) then
            self:stop()
            return
        end
        ui:scheduleIn(1.5, self.tick)
    end
    return self
end

function Alert:stop()
    if self.original == nil then return end
    self.ui:unschedule(self.tick)
    local original = self.original
    self.original, self.lit = nil, false
    pcall(self.power.setIntensityHW, self.power, original)
end

function Alert:update(data)
    local pending = false
    if data and data.mode == "work" then
        for _, page in ipairs(data.pages) do
            if Alert.pending(page) then pending = true; break end
        end
    end
    if not pending then return self:stop() end
    local p = self.power
    if self.original ~= nil or not p or not p.lipc_handle or type(p.fl_max) ~= "number" then return end
    if p.device and not p.device:hasFrontlight() then return end
    -- PW2's native level 1 means the stock UI's dimmest step. Only KOReader
    -- level 0 switches the LEDs all the way off. Save the exact pre-alert step.
    local ok, level = pcall(p.frontlightIntensityHW, p)
    if not ok or type(level) ~= "number" or level < 0 or level > p.fl_max then return end
    self.original = level
    self.bright = math.min(p.fl_max, math.max(16, level))
    self.lit = level >= self.bright
    self.tick()
end

return Alert
