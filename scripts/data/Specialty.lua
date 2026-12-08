-- ============================================================================
-- Specialty.lua — 省份特产（2026-10-21）
--
-- 干什么：「资源」地图模式下，每个省显示它的**特产**（铁/马/盐/木材…），
--   取代原来的「金X 粮Y」产出数字（那个与顶栏金钱/粮草重复，信息价值低）。
--
-- 设计（照 CK3/EU4 的思路）：特产**从地形推导** —— 零数据改动。
--   CK3 的地图上从不标数字，而是标「地形 + 特殊建筑图标」；EU4 标「贸易品」。
--   我们的地形数据（TerrainReal.lua）已齐全 → 直接映射即可。
--
-- 时代口径（2026-10-21 用户）：**不是只有春秋** —— 游戏从远古可玩到近代，
--   所以选的是"古代→近代通行的物资"，不局限春秋。
--
-- ⚠️ 本批（A）**只做显示**，不给实际效果（产量/兵种/贸易）。
--   将来做效果时，在这里加 effect 字段即可。
-- ============================================================================

local M = {}

--- 地形 → 特产
---   name  = 显示名（1-2 字，地图标签用）
---   icon  = 图标路径（assets 下，可 nil 表示只用文字）
---   desc  = 说明（面板 tooltip 用）
M.BY_TERRAIN = {
    ["山地"]   = { name = "铁",   desc = "铁矿，兵器之基" },
    ["丘陵"]   = { name = "铜",   desc = "铜矿，铸器通商" },
    ["草原"]   = { name = "马",   desc = "牧马之地，骑战之源" },
    ["平原"]   = { name = "粮",   desc = "产粮沃土" },
    ["农田"]   = { name = "丝",   desc = "农桑之利" },
    ["森林"]   = { name = "木",   desc = "木材，营造舟车" },
    ["针叶林"] = { name = "皮",   desc = "皮草，北方林产" },
    ["沙漠"]   = { name = "盐",   desc = "盐池之利" },
    ["沼泽"]   = { name = "鱼",   desc = "渔猎之所" },
    ["冻土"]   = { name = "兽皮", desc = "极北苦寒，兽皮御冬" },
    ["丛林"]   = { name = "香料", desc = "南方香料，后世通商" },
    ["沿海"]   = { name = "海盐", desc = "煮海为盐" },
}

--- 默认（地形未知时）
M.DEFAULT = { name = "粮", desc = "产粮沃土" }

--- 取某地形的特产
---@param terrain string|nil
---@return table { name, desc }
function M.of(terrain)
    return M.BY_TERRAIN[terrain] or M.DEFAULT
end

--- 列出全部特产（去重，按 name 排序；供生成图标/面板用）
---@return table[] { name, desc }
function M.list()
    local seen, out = {}, {}
    for _, v in pairs(M.BY_TERRAIN) do
        if not seen[v.name] then
            seen[v.name] = true
            out[#out + 1] = v
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

return M
