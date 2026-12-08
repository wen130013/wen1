-- ============================================================================
-- Ranks.lua — 地方官官阶阶梯（2026-10-19，考课制 · 批 4）
--
-- 用户拍板（交接文档 2.0）：
--   #3 官阶：**做，一次性做完**（县令 → 郡守 → 刺史 → 入朝）
--   #4 郡：按 `neighbors` 邻接 BFS 聚类（地理连片）
--
-- 阶梯（tier 越大越高）：
--   tier 1  县令 —— 管 1 省（已有：Finance.appointment）
--   tier 2  郡守 —— 管 1 个「郡」（若干相邻省）
--   tier 3  刺史 —— 管 1 个「州」（若干相邻郡）
--   tier 4  入朝 —— 升任中央官职（复用 CharacterSystem.POSTS）
--
-- 结构照 `CharacterSystem.POSTS`（{ id, name, attr, mod }），便于同口径取加成。
-- ============================================================================

local Ranks = {}

--- 官阶定义（数组，顺序 = 从低到高）
---@type table[]
Ranks.LIST = {
    {
        id = "xianling", name = "县令", tier = 1, scope = "province",
        attr = "management", mod = { key = "goldIncome", per = 0.05 },
        desc = "管一省之政；考课以四格评其优劣",
    },
    {
        id = "junshou", name = "郡守", tier = 2, scope = "commandery",
        attr = "management", mod = { key = "goldIncome", per = 0.04 },
        desc = "统数县之政；考课优者由县令升任",
    },
    {
        id = "cishi", name = "刺史", tier = 3, scope = "prefecture",
        attr = "intrigue", mod = { key = "stabilityDelta", per = 0.3, op = "flat" },
        desc = "监数郡之政；考课优者由郡守升任",
    },
    {
        id = "rutchao", name = "入朝", tier = 4, scope = "court",
        attr = "management", mod = { key = "goldIncome", per = 0.03 },
        desc = "入朝为官（授中央官职）；刺史考课优者升任",
    },
}

--- id → 定义
---@type table<string, table>
Ranks.BY_ID = {}
for _, r in ipairs(Ranks.LIST) do
    Ranks.BY_ID[r.id] = r
end

--- 按 id 取定义
---@param id string
---@return table|nil
function Ranks.get(id)
    return Ranks.BY_ID[id]
end

--- 按 tier 取定义
---@param tier number
---@return table|nil
function Ranks.byTier(tier)
    for _, r in ipairs(Ranks.LIST) do
        if r.tier == tier then return r end
    end
    return nil
end

--- 下一个更高官阶（到顶返回 nil）
---@param id string
---@return table|nil
function Ranks.next(id)
    local cur = Ranks.BY_ID[id]
    if not cur then return nil end
    return Ranks.byTier(cur.tier + 1)
end

--- 每个「郡」/「州」的规模（几个下级单位拼一个）
Ranks.COMMANDERY_SIZE = 3     -- 郡 = 3 省
Ranks.PREFECTURE_SIZE = 3     -- 州 = 3 郡

return Ranks
