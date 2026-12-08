-- 军队详情面板拆分验收：确认 install() 把方法挂回了 GameUI 主表。
-- 拆分最常见的失败是"漏挂回 → GameUI.xxx 变 nil"，这里逐个断言，不需要玩家势力。
local GameUI = require("ui.GameUI")

function Start()
    local methods = {
        "moveWanted", "beginArmyMoveCount", "bumpMoveCount", "setMoveCountMax",
        "showUnitPanel", "hideUnitPanel", "refreshUnitPanel",
    }
    local missing = {}
    for _, m in ipairs(methods) do
        if type(GameUI[m]) ~= "function" then missing[#missing + 1] = m end
    end
    assert(#missing == 0, "拆分后未挂回的方法：" .. table.concat(missing, ", "))
    print("[UnitPanelSplit] PASS 7 个方法均已挂回 GameUI 主表")

    local UnitPanel = require("ui.panels.UnitPanel")
    assert(type(UnitPanel.create) == "function", "UnitPanel.create 缺失")
    assert(type(UnitPanel.install) == "function", "UnitPanel.install 缺失")
    print("[UnitPanelSplit] PASS UnitPanel 导出 create/install")

    -- 循环依赖检查在命令行用 grep 做（Lua 沙箱无 io/File 读取绝对路径的通用接口）
    print("[UnitPanelSplit] ALL PASS")
    engine:Exit()
end
