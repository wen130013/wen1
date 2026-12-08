-- 验证编辑器阶段 FrameLoop 是否真的驱动 ScenarioEditor.onUpdate
--   直接检查 getPhase 与 tick 列表状态，不用图形。
--   SHOT_MODE=1 <runtime> tests/PhaseTickProbe.lua -tool_mode -graphicsheadless -nosound
local function log(...) print("[Phase]", ...) end

-- 1) getPhase 是否可用
local okPhase = _G.__getPhase ~= nil
log("__getPhase 存在 = " .. tostring(okPhase))
if okPhase then
    log("当前 phase = " .. tostring(_G.__getPhase()))
end

-- 2) ScenarioEditor.onUpdate 是否可调用
local okReq, SE = pcall(require, "ui.ScenarioEditor")
log("ScenarioEditor 加载 = " .. tostring(okReq))
if okReq and SE then
    log("onUpdate 存在 = " .. tostring(SE.onUpdate ~= nil))
    log("_ticks 是表 = " .. tostring(type(SE._ticks) == "table"))
    log("当前 tick 数量 = " .. tostring(SE._ticks and #SE._ticks or -1))
    log("addTick 存在 = " .. tostring(SE.addTick ~= nil))

    -- 3) 实际挂一个 tick，看它会不会被 onUpdate 驱动
    local fired = 0
    if SE.addTick then
        local cancel = SE.addTick(function(dt) fired = fired + 1 end)
        for i = 1, 5 do
            if SE.onUpdate then SE.onUpdate(0.016) end
        end
        log("手动调 onUpdate 5 次 → tick 触发 " .. fired .. " 次")
        cancel()
        log("注销后 tick 数量 = " .. tostring(#SE._ticks))
    end
end

-- 4) FrameLoop 的 getPhase 依赖链
local okFL, FL = pcall(require, "systems.FrameLoop")
log("FrameLoop 加载 = " .. tostring(okFL))
