-- ============================================================================
-- KeyInputHandler.lua — 键盘输入（2026-10-11 从 main.lua 拆出，41 行）
--
-- 空格=暂停/继续、+/-=调速、D=外交面板、ESC=退出国交行动/逐级关面板。
--
-- 拆分模式：导出 M.handleKeyDown(eventType, eventData)；只读状态用 getter 注入。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

function M.handleKeyDown(eventType, eventData)
    if require("core.MonthWork").isBusy() then return end
    local key = eventData["Key"]:GetInt()

    if deps.getPhase() ~= "playing" then return end

    -- Space = toggle pause
    if key == KEY_SPACE then
        deps.TimeSystem.togglePause()
        local status = deps.TimeSystem.isPaused() and "暂停" or "继续"
        deps.GameState.addMessage(status, "system")
    end

    -- +/- = speed control
    if key == KEY_KP_PLUS or key == KEY_EQUALS then
        deps.TimeSystem.increaseSpeed()
    end
    if key == KEY_KP_MINUS or key == KEY_MINUS then
        deps.TimeSystem.decreaseSpeed()
    end

    -- D = toggle diplomacy
    if key == KEY_D then
        deps.GameUI.toggleDiplomacy(deps.GameState)
    end

    -- Escape = 取消国交行动模式 / 关面板
    if key == KEY_ESCAPE then
        if deps.GameUI.isActMode() then
            deps.ExitActMode()
        elseif deps.GameUI.isSettingsVisible() then
            deps.GameUI.hideSettings()
        elseif deps.GameUI.isDiplomacyVisible() then
            deps.GameUI.hideDiplomacy()
        elseif deps.GameUI.isProvincePanelVisible() then
            deps.GameUI.hideProvincePanel()
            if deps.getMapWidget() and deps.getMapWidget().setSelectedProvince then
                deps.getMapWidget():setSelectedProvince(nil)
            end
        end
    end
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, TimeSystem, ExitActMode, getPhase, getMapWidget }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
