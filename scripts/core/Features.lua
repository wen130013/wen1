-- ============================================================================
-- Features.lua — 玩法模块开关层（2026-11-12）
--
-- 为什么单独一层：
--   ModManager 目前只做"登记 + 界面勾选"，并不真正阻止模块运行
--   （见 ModManager.lua 文件头："本版不做真正的覆盖式加载"）。
--   要做"关掉科技树就不跑科技"，必须有一个所有系统都认的判定入口。
--
-- 语义：
--   Features.on("tech") == false  →  该玩法模块未启用
--     · 月结不跑它的结算
--     · 界面不显示它的入口
--     · 数值加成按"没有"处理（返回中性值，不是报错）
--
--   ✅ 关闭一个模块**永远不能**让游戏崩或存档读不回来。
--      所有调用点必须能在"模块不存在"的前提下继续工作。
--
-- 缺省：
--   没在 ModManager 里登记的模块 → 默认启用。
--   这样新加模块时不必先改这里，只有真要做成可关闭的才登记。
-- ============================================================================

local M = {}

--- 模块 id → 负责它的模组 id。
---   feature 是我们内部的名字；mod 是 mods/<id>/ 目录名。
---@type table<string, string>
local FEATURE_MOD = {
    tech = "100004",     -- 科技树
    -- covert 已于 2026-11-16 并入 100015 外交：阴谋不拥有自己的数据，
    --   它改的全是外交关系表和人物字段 → 归外交的子功能。
    --   保留这个键是为了兼容旧调用；它跟随 alliance 一起开关。
    covert = "100015",   -- 密谋（赠礼/暗杀/间谍/挑拨）—— 已并入外交
    people = "100007",   -- 人物与官制
    policy = "100008",   -- 变法与国策（政策光谱轴 + 变法改革）
    buildings = "100009",-- 建筑与营造（施工/升级/维护/城防）
    events = "100012",   -- 历史事件（随机事件 + 变法提议 + 临时修正）
    order = "100013",    -- 治安与民心（治安维护、民心、民变）
    alliance = "100015", -- 外交与联盟（结盟、改善关系、密谋；宣战/停战仍保留）
}

--- 地图包 id → 负责它的模组 id（2026-11-14）
---   地图是**数据模组**：不提供代码，只提供"一张图"。
---   关掉 = 这张图从可选列表消失（等价于旧的 MapPack.disable）。
---
---   ⚠️ 注意 id 的区分（用户 2026-11-14 定）：
---     eu4       = **项目自己用的那张**（有 15 国势力），不归任何模组管，永远可用
---     eu4_blank = 模组 100010 给玩家的空白图（同一份地理数据，无势力）
---     world     = 模组 100011 给玩家的世界地图（无势力）
---   这样"我们开发时用的"和"玩家下载到的"是两份独立数据，互不干扰。
---@type table<string, string>
local MAP_MOD = {
    eu4_blank = "100010",    -- 旧大陆地图（空白）
    world = "100011",        -- 世界地图（空白）
}

--- 某张地图是否启用。
---@param mapId string
---@return boolean
function M.onMap(mapId)
    local modId = MAP_MOD[mapId]
    if not modId then return true end       -- 未登记的地图一律启用
    local ok, ModManager = pcall(require, "mods.ModManager")
    if not ok or type(ModManager) ~= "table" or type(ModManager.isEnabled) ~= "function" then
        return true
    end
    local okE, enabled = pcall(ModManager.isEnabled, modId)
    if not okE then return true end
    return enabled == true
end

--- 该地图对应的模组 id（未登记返回 nil）。
---@param mapId string
---@return string|nil
function M.mapModIdOf(mapId)
    return MAP_MOD[mapId]
end

--- 该玩法模块是否启用。
---@param feature string
---@return boolean
function M.on(feature)
    local modId = FEATURE_MOD[feature]
    if not modId then return true end          -- 未登记的模块一律启用
    local ok, ModManager = pcall(require, "mods.ModManager")
    if not ok or type(ModManager) ~= "table" or type(ModManager.isEnabled) ~= "function" then
        return true                             -- ModManager 不可用时不误伤
    end
    local okE, enabled = pcall(ModManager.isEnabled, modId)
    if not okE then return true end
    return enabled == true
end

--- 是否已登记为可关闭模块。
---@param feature string
---@return boolean
function M.isToggleable(feature)
    return FEATURE_MOD[feature] ~= nil
end

--- 该模块对应的模组 id（未登记返回 nil）。
---@param feature string
---@return string|nil
function M.modIdOf(feature)
    return FEATURE_MOD[feature]
end

return M
