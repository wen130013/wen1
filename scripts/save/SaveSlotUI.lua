-- ============================================================================
-- SaveSlotUI.lua — 存档位界面（2026-10-11 从 main.lua 拆出，30 行）
--
-- 打开存档/读档页；读档时若"存档当时的模组 ≠ 当前游玩集"→ 弹窗确认
--   （直接进入 / 改回存档模组 / 取消），不默默切换游玩集。
--
-- 拆分模式：导出 M.show(mode)；依赖通过 setDeps 注入。
-- ============================================================================

local M = {}
local MonthWork = require("core.MonthWork")
local StartPreparation = require("core.StartPreparation")

---@type table<string, any>
local deps = {}

function M.show(mode)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false, "月结进行中，暂不能打开存读档" end
    deps.SaveSlotsPanel.show({
        mode = mode,
        root = deps.getUiRoot(),
        onSaveToSlot = function(slot)
            if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false, "月结进行中，暂不能保存" end
            return deps.SaveManager.saveToSlot(slot, deps.GameState, deps.TimeSystem.getState())
        end,
        onLoad = function(slot)
            if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false, "月结进行中，暂不能读档" end
            local data = deps.SaveManager.loadSlot(slot)
            if not data then
                print("[Main] 存档位 " .. tostring(slot) .. " 读取失败")
                return
            end
            print("[Main] 读取 " .. tostring(slot) .. " 号存档")

            -- 读档前确认（2026-09-14 · 用户设计）：
            --   存档当时启用的模组 ≠ 当前游玩集的模组 → **弹窗问**，别默默把游玩集切回去。
            --   三个按钮：直接进入（用现在的模组）/ 改回存档的模组并进入 / 取消
            local diff = deps.SaveManager.diffMods(data)
            if diff then
                print(string.format("[Main] 模组不一致：缺 %d / 多 %d / 版本变 %d → 弹窗确认",
                    #diff.missing, #diff.extra, #diff.versionChanged))
                if deps.MainMenu.confirmLoadMods(diff, data, function(d)
                    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
                    return deps.ContinueGame(d)
                end) then
                    return      -- 等玩家选
                end
            end
            deps.ContinueGame(data)
        end,
    })
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, TimeSystem, SaveManager, SaveSlotsPanel, MainMenu, ContinueGame, getUiRoot }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
