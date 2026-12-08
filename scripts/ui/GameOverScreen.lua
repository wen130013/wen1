-- ============================================================================
-- GameOverScreen.lua — 胜负结算画面（2026-10-10 从 main.lua 拆出，44 行）
--
-- 全屏遮罩 + 标题（天下一统／社稷倾覆）+ 日期 + "重新开始"按钮。
--
-- 拆分模式：导出 M.show(victory)；依赖通过 setDeps 注入。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

function M.show(victory)
    local title = victory and "天下一统！" or "社稷倾覆…"
    local subtitle = victory
        and "你统一了天下，成为真正的霸主！"
        or "你的势力已被消灭，历史将铭记你的尝试…"
    local titleColor = victory and {255, 215, 0, 255} or {200, 60, 60, 255}

    local overlay = deps.UI.Panel {
        position = "absolute",
        top = 0, left = 0, right = 0, bottom = 0,
        justifyContent = "center",
        alignItems = "center",
        backgroundColor = {0, 0, 0, 180},
        children = {
            deps.UI.Panel {
                padding = 40,
                gap = 16,
                backgroundColor = {20, 25, 35, 240},
                borderRadius = 16,
                borderWidth = 2,
                borderColor = titleColor,
                alignItems = "center",
                children = {
                    deps.UI.Label { text = title, fontSize = 32, fontColor = titleColor },
                    deps.UI.Label { text = subtitle, fontSize = 16, fontColor = {200, 210, 230, 220} },
                    deps.UI.Label { text = deps.TimeSystem.getShortDate(), fontSize = 14, fontColor = {160, 170, 190, 200} },
                    deps.UI.Button {
                        text = "重新开始",
                        variant = "primary",
                        marginTop = 16,
                        onClick = function()
                            deps.StartGame(deps.GameState.playerFactionId)
                        end,
                    },
                }
            }
        }
    }

    -- Add overlay to current root
    if deps.getUiRoot() and deps.getUiRoot().AddChild then
        deps.getUiRoot():AddChild(overlay)
    end
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, TimeSystem, UI, getUiRoot, StartGame }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
