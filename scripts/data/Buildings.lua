-- 建筑首版平衡参数：名称驱动，无美术依赖；金额为游戏金，工期为月。
local Buildings = {}
Buildings.list = {
    -- ========================================================================
    -- 2026-10-26 建筑等级（用户："先做集市、水利、衙署这三个的升级功能，每种3级"）
    --
    -- 有等级的三种建筑，用 `levels = { {..}, {..}, {..} }` 描述 1~3 级：
    --   gold/food/orderBonus 都是**该等级的最终值**（不是增量），
    --   这样读代码时一眼能看出每级多少，不用心算累加。
    --   cost 是该级**升级需要再花的钱**（Lv1 的 cost 就是建造价）。
    --   months 是该级的工期。
    --
    -- 没有 levels 字段的建筑 = 单级建筑（行为完全不变）。
    -- 升级走 Buildings.upgrade()，队列 kind = "upgrade"。
    -- ========================================================================
    { id = "market", name = "集市", category = "经济", cost = 60, months = 3, upkeep = 0.5, gold = 3, food = 0, defense = 0, research = 0, description = "组织地方交易，增加本省财政收入；不是个人工资。",
      levelMax = 3,
      levels = {
          { cost = 60,  months = 3, gold = 3,  name = "草市" },
          { cost = 150, months = 4, gold = 7,  name = "集市" },
          { cost = 320, months = 6, gold = 14, name = "都会" },
      } },
    { id = "workshop", name = "工坊", category = "经济", cost = 90, months = 4, upkeep = 0.75, gold = 0, food = 0, defense = 0, research = 0,
      description = "地方手工业设施；完整产业原料、经营与雇佣后续接入。",
      levelMax = 3,
      levels = {
          { cost = 90, months = 4, gold = 4.5, name = "作坊" },
          { cost = 200, months = 5, gold = 10, name = "工坊" },
          { cost = 430, months = 7, gold = 21, name = "百工院" },
      } },
    { id = "irrigation", name = "水利", category = "民生", cost = 80, months = 4, upkeep = 0.5, gold = 0, food = 8, defense = 0, research = 0, description = "改善本省耕作，新增粮食仍受季节影响。",
      levelMax = 3,
      levels = {
          { cost = 80,  months = 4, food = 8,  name = "沟渠" },
          { cost = 180, months = 5, food = 18, name = "水利" },
          { cost = 380, months = 7, food = 38, name = "都江堰式" },
      } },
    { id = "granary", name = "仓廪", category = "民生", cost = 50, months = 2, upkeep = 0.25, gold = 0, food = 0, defense = 0, research = 0,
      description = "降低粮食损失，折算为本省可用粮食；非额外人口。",
      levelMax = 3,
      levels = {
          { cost = 50, months = 2, food = 3, name = "小仓" },
          { cost = 120, months = 3, food = 7, name = "仓廪" },
          { cost = 260, months = 5, food = 15, name = "太仓" },
      } },
    { id = "walls", name = "城垣", category = "防御", cost = 100, months = 5, upkeep = 0.75, gold = 0, food = 0, defense = 0, research = 0,
      description = "本省守方防御最多+15%；没有守军不会凭空产生兵力。",
      levelMax = 3,
      levels = {
          { cost = 100, months = 5, defense = 0.15, name = "夯土墙" },
          { cost = 230, months = 6, defense = 0.32, name = "砖石城" },
          { cost = 490, months = 8, defense = 0.55, name = "坚城" },
      } },
    { id = "school", name = "学舍", category = "研究", cost = 100, months = 5, upkeep = 1, gold = 0, food = 0, defense = 0, research = 0,
      description = "支持本国在研科技，每所最多+10%，全国总加速上限50%。",
      levelMax = 3,
      levels = {
          { cost = 100, months = 5, research = 0.1, name = "蒙学" },
          { cost = 220, months = 6, research = 0.22, name = "学舍" },
          { cost = 460, months = 8, research = 0.4, name = "国子监" },
      } },
    -- 2026-10-25 新增：衙署 —— 治安恢复加成（用户："用衙署建筑加恢复速度"）
    --   orderBonus 表示"治安月增益 × (1 + orderBonus)"，与维护档位相乘。
    { id = "yamen", name = "衙署", category = "治安", cost = 90, months = 4, upkeep = 0.6,
      gold = 0, food = 0, defense = 0, research = 0, orderBonus = 0.5,
      description = "县衙捕快与乡勇驻地；本省治安恢复速度 +50%。仍需付维护费涨治安。",
      levelMax = 3,
      levels = {
          { cost = 90,  months = 4, orderBonus = 0.5,  name = "县衙" },
          { cost = 200, months = 5, orderBonus = 1.0,  name = "郡衙" },
          { cost = 420, months = 7, orderBonus = 1.8,  name = "按察司" },
      } },

    -- ========================================================================
    -- 2026-10-26 扩充建筑种类（用户："这建筑也太少了多加一点"）
    --   按玩法线分组：经济 / 民生 / 军事 / 治安 / 研究 / 特殊。
    --   新增效果通道（与 BuildingSystem.effects 对应）：
    --     popCap      — 人口承载力上限 ×(1+x)（换算成"产粮等效增量"）
    --     recruit     — 本省招兵速度 ×(1+x)
    --     morale      — 本省驻军士气恢复 ×(1+x)
    --     moodFlat    — 民心每月 +x（固定值）
    --     tradeGold   — 按**邻接省数量**加金（港口/商路）
    -- ========================================================================

    -- ── 经济 ──────────────────────────────────────────────────────────
    { id = "saltworks", name = "盐场", category = "经济", cost = 110, months = 5, upkeep = 0.8, gold = 0, food = 0, defense = 0, research = 0,
      description = "煮海为盐，利薄而广；本省金收入 +6/月。",
      levelMax = 3,
      levels = {
          { cost = 110, months = 5, gold = 6, name = "小盐场" },
          { cost = 240, months = 6, gold = 13, name = "盐场" },
          { cost = 500, months = 8, gold = 28, name = "盐铁使" },
      } },
    { id = "ironworks", name = "铁冶", category = "经济", cost = 130, months = 6, upkeep = 1.0, gold = 0, food = 0, defense = 0, research = 0,
      description = "冶铁铸兵，兼供农具；金 +7/月，招兵速度 +15%。",
      levelMax = 3,
      levels = {
          { cost = 130, months = 6, gold = 7, recruit = 0.15, name = "铁匠炉" },
          { cost = 280, months = 7, gold = 15, recruit = 0.32, name = "铁冶" },
          { cost = 580, months = 9, gold = 32, recruit = 0.6, name = "铁官" },
      } },
    { id = "customs", name = "市舶司", category = "经济", cost = 150, months = 6, upkeep = 1.2, gold = 0, food = 0, defense = 0, research = 0,
      description = "掌海外贸易；基础金 +4，且按**相邻省数**每省再 +1（沿海省收益最高）。",
      levelMax = 3,
      levels = {
          { cost = 150, months = 6, gold = 4, tradeGold = true, name = "税关" },
          { cost = 320, months = 7, gold = 9, tradeGold = true, name = "市舶司" },
          { cost = 660, months = 9, gold = 20, tradeGold = true, name = "提举市舶" },
      } },
    { id = "mint", name = "铸钱坊", category = "经济", cost = 140, months = 5, upkeep = 1.0, gold = 0, food = 0, defense = 0, research = 0,
      description = "铸币便民，但民间苦于钱轻物贵；金 +5/月，民心 -0.3/月。",
      levelMax = 3,
      levels = {
          { cost = 140, months = 5, gold = 5, moodFlat = -0.3, name = "小炉" },
          { cost = 300, months = 6, gold = 11, moodFlat = -0.5, name = "铸钱坊" },
          { cost = 620, months = 8, gold = 24, moodFlat = -0.8, name = "钱监" },
      } },

    -- ── 民生 ──────────────────────────────────────────────────────────
    { id = "evernormal", name = "常平仓", category = "民生", cost = 90, months = 3, upkeep = 0.4, gold = 0, food = 0, defense = 0, research = 0,
      description = "丰年收籴、荒年平粜；粮 +6/月，民心 +0.3/月（灾年缓冲）。",
      levelMax = 3,
      levels = {
          { cost = 90, months = 3, food = 6, moodFlat = 0.3, name = "小仓" },
          { cost = 200, months = 4, food = 13, moodFlat = 0.6, name = "常平仓" },
          { cost = 420, months = 6, food = 28, moodFlat = 1.0, name = "太仓令" },
      } },
    { id = "wells", name = "井渠", category = "民生", cost = 70, months = 3, upkeep = 0.4, gold = 0, food = 0, defense = 0, research = 0,
      description = "掘井引渠，聚落可增；粮 +5/月，本地人口承载力 +15%。",
      levelMax = 3,
      levels = {
          { cost = 70, months = 3, food = 5, popCap = 0.15, name = "水井" },
          { cost = 160, months = 4, food = 11, popCap = 0.3, name = "井渠" },
          { cost = 340, months = 6, food = 24, popCap = 0.5, name = "灌渠" },
      } },
    { id = "mulberry", name = "桑园", category = "民生", cost = 85, months = 4, upkeep = 0.5, gold = 0, food = 0, defense = 0, research = 0,
      description = "植桑养蚕，农桑并举；金 +2 粮 +2，承载力 +10%。",
      levelMax = 3,
      levels = {
          { cost = 85, months = 4, gold = 2, food = 2, popCap = 0.1, name = "桑圃" },
          { cost = 190, months = 5, gold = 5, food = 5, popCap = 0.2, name = "桑园" },
          { cost = 400, months = 7, gold = 11, food = 11, popCap = 0.35, name = "织造局" },
      } },
    { id = "roadpost", name = "驿传", category = "民生", cost = 75, months = 3, upkeep = 0.4, gold = 0, food = 0, defense = 0, research = 0,
      description = "驿路通达，政令畅行；治安恢复 +30%，驻军士气恢复 +10%。",
      levelMax = 3,
      levels = {
          { cost = 75, months = 3, orderBonus = 0.3, morale = 0.1, name = "驿站" },
          { cost = 170, months = 4, orderBonus = 0.6, morale = 0.2, name = "驿传" },
          { cost = 360, months = 6, orderBonus = 1.1, morale = 0.4, name = "驿道" },
      } },

    -- ── 军事 ──────────────────────────────────────────────────────────
    { id = "drillground", name = "校场", category = "军事", cost = 100, months = 4, upkeep = 0.8, gold = 0, food = 0, defense = 0, research = 0,
      description = "练兵之所；招兵速度 +25%，守方防御 +5%。",
      levelMax = 3,
      levels = {
          { cost = 100, months = 4, defense = 0.05, recruit = 0.25, name = "操场" },
          { cost = 220, months = 5, defense = 0.12, recruit = 0.5, name = "校场" },
          { cost = 470, months = 7, defense = 0.22, recruit = 0.9, name = "演武场" },
      } },
    { id = "stable", name = "马厩", category = "军事", cost = 120, months = 5, upkeep = 0.9, gold = 0, food = 0, defense = 0, research = 0,
      description = "豢养战马；守方防御 +8%，驻军士气恢复 +15%。",
      levelMax = 3,
      levels = {
          { cost = 120, months = 5, defense = 0.08, morale = 0.15, name = "小厩" },
          { cost = 260, months = 6, defense = 0.18, morale = 0.32, name = "马厩" },
          { cost = 540, months = 8, defense = 0.32, morale = 0.6, name = "牧监" },
      } },
    { id = "armory", name = "兵械坊", category = "军事", cost = 110, months = 4, upkeep = 0.7, gold = 0, food = 0, defense = 0, research = 0,
      description = "打造甲兵；守方防御 +10%，招兵速度 +10%。",
      levelMax = 3,
      levels = {
          { cost = 110, months = 4, defense = 0.1, recruit = 0.1, name = "铁匠铺" },
          { cost = 240, months = 5, defense = 0.22, recruit = 0.22, name = "兵械坊" },
          { cost = 500, months = 7, defense = 0.38, recruit = 0.45, name = "军器监" },
      } },
    { id = "watchtower", name = "烽燧", category = "军事", cost = 70, months = 3, upkeep = 0.35, gold = 0, food = 0, defense = 0, research = 0,
      description = "烽火预警，边患早知；守方防御 +6%，治安恢复 +20%。",
      levelMax = 3,
      levels = {
          { cost = 70, months = 3, defense = 0.06, orderBonus = 0.2, name = "烽台" },
          { cost = 160, months = 4, defense = 0.14, orderBonus = 0.45, name = "烽燧" },
          { cost = 340, months = 6, defense = 0.25, orderBonus = 0.8, name = "边镇" },
      } },

    -- ── 治安 ──────────────────────────────────────────────────────────
    { id = "patrol", name = "巡检司", category = "治安", cost = 80, months = 3, upkeep = 0.5, gold = 0, food = 0, defense = 0, research = 0,
      description = "缉捕盗匪；治安恢复 +40%，民心 +0.2/月。",
      levelMax = 3,
      levels = {
          { cost = 80, months = 3, orderBonus = 0.4, moodFlat = 0.2, name = "乡勇" },
          { cost = 180, months = 4, orderBonus = 0.85, moodFlat = 0.45, name = "巡检司" },
          { cost = 380, months = 6, orderBonus = 1.5, moodFlat = 0.8, name = "按察分司" },
      } },
    { id = "prison", name = "狱讼", category = "治安", cost = 95, months = 4, upkeep = 0.6, gold = 0, food = 0, defense = 0, research = 0,
      description = "严刑峻法，盗贼绝迹但民有怨言；治安恢复 +35%，民心 -0.2/月。",
      levelMax = 3,
      levels = {
          { cost = 95, months = 4, orderBonus = 0.35, moodFlat = -0.2, name = "县狱" },
          { cost = 210, months = 5, orderBonus = 0.75, moodFlat = -0.4, name = "狱讼" },
          { cost = 440, months = 7, orderBonus = 1.35, moodFlat = -0.7, name = "大理寺" },
      } },

    -- ── 研究 ──────────────────────────────────────────────────────────
    { id = "academy", name = "书院", category = "研究", cost = 160, months = 6, upkeep = 1.4, gold = 0, food = 0, defense = 0, research = 0,
      description = "聚徒讲学；科技 +18%，民心 +0.2/月（学舍的上位建筑）。",
      levelMax = 3,
      levels = {
          { cost = 160, months = 6, research = 0.18, moodFlat = 0.2, name = "精舍" },
          { cost = 340, months = 7, research = 0.36, moodFlat = 0.45, name = "书院" },
          { cost = 700, months = 9, research = 0.6, moodFlat = 0.8, name = "太学" },
      } },
    { id = "observatory", name = "观星台", category = "研究", cost = 130, months = 5, upkeep = 1.0, gold = 0, food = 0, defense = 0, research = 0,
      description = "观天授时，历法精进；科技 +12%，另微调农时（粮 +2/月）。",
      levelMax = 3,
      levels = {
          { cost = 130, months = 5, food = 2, research = 0.12, name = "观星台" },
          { cost = 290, months = 6, food = 5, research = 0.26, name = "灵台" },
          { cost = 600, months = 8, food = 11, research = 0.45, name = "司天监" },
      } },

    -- ── 特殊 ──────────────────────────────────────────────────────────
    { id = "ancestral", name = "宗庙", category = "特殊", cost = 140, months = 6, upkeep = 0.8, gold = 0, food = 0, defense = 0, research = 0,
      description = "祭祀先祖，凝聚人心；民心 +0.6/月（本省最强民心建筑）。",
      levelMax = 3,
      levels = {
          { cost = 140, months = 6, moodFlat = 0.6, name = "家庙" },
          { cost = 300, months = 7, moodFlat = 1.2, name = "宗庙" },
          { cost = 620, months = 9, moodFlat = 2.0, name = "太庙" },
      } },
    { id = "altar", name = "社稷坛", category = "特殊", cost = 120, months = 5, upkeep = 0.7, gold = 0, food = 0, defense = 0, research = 0,
      description = "祈年于社，劝课农桑；粮 +3/月，民心 +0.4/月，承载力 +5%。",
      levelMax = 3,
      levels = {
          { cost = 120, months = 5, food = 3, popCap = 0.05, moodFlat = 0.4, name = "社坛" },
          { cost = 260, months = 6, food = 7, popCap = 0.12, moodFlat = 0.8, name = "社稷坛" },
          { cost = 540, months = 8, food = 15, popCap = 0.22, moodFlat = 1.4, name = "大社" },
      } },
    { id = "relief", name = "义仓", category = "特殊", cost = 60, months = 2, upkeep = 0.2, gold = 0, food = 0, defense = 0, research = 0,
      description = "乡绅共济，凶年赈济；粮 +2/月，民心 +0.5/月，造价低廉。",
      levelMax = 3,
      levels = {
          { cost = 60, months = 2, food = 2, moodFlat = 0.5, name = "义仓" },
          { cost = 140, months = 3, food = 5, moodFlat = 1.0, name = "社仓" },
          { cost = 300, months = 5, food = 11, moodFlat = 1.8, name = "常平义仓" },
      } },
}
-- 每省建筑槽位（2026-10-26 用户："沙漠最少两个，农田最多六个"）
--
-- 照 CK3 的「男爵领数量是郡的固有属性」思路，但用**地形**当依据：
--   平原/农田/盆地 = 6（最富庶，设施齐全）
--   丘陵/沿海/草原 = 5
--   森林/丛林/沼泽 = 4
--   山地/针叶林    = 3
--   沙漠/冻土      = 2（最贫瘠，但至少留两个）
--   未知地形       = 4（兜底）
--
-- ⚠️ 与 maintenanceLimit 的区别（别再混淆）：
--    buildingSlotsByTerrain  = **能建几座建筑**（座数）
--    maintenanceLimit        = **每月自动修复的金钱预算**（金额）
Buildings.SLOT_TABLE = {
    ["平原"] = 6, ["农田"] = 6, ["盆地"] = 6,
    ["丘陵"] = 5, ["沿海"] = 5, ["草原"] = 5,
    ["森林"] = 4, ["丛林"] = 4, ["沼泽"] = 4,
    ["山地"] = 3, ["针叶林"] = 3,
    ["沙漠"] = 2, ["冻土"] = 2,
}
Buildings.DEFAULT_SLOTS = 4
Buildings.MIN_SLOTS = 2
Buildings.MAX_SLOTS = 6

--- 该地形能建几座建筑
---@param terrain string|nil
---@return number
function Buildings.slotsFor(terrain)
    local n = Buildings.SLOT_TABLE[terrain or "平原"] or Buildings.DEFAULT_SLOTS
    if n < Buildings.MIN_SLOTS then n = Buildings.MIN_SLOTS end
    if n > Buildings.MAX_SLOTS then n = Buildings.MAX_SLOTS end
    return n
end

-- 每省建筑上限（2026-10-26：种类从 7 增到 25，上限同步抬到 16）
--   ⚠️ 不设成"无限"：上限是玩法约束（每省要取舍），也防止 AI 把钱全砸进建筑。
--   16 座 ≈ 能让一省把三条主线（经济/民生/军事）都走完，但走不完所有支线。
Buildings.maintenanceLimit = 16
Buildings.reserve = 100
Buildings.researchCap = 0.5
function Buildings.get(id)
    for _, def in ipairs(Buildings.list) do if def.id == id then return def end end
    return nil
end

--- 有等级的建筑：取指定等级的定义（2026-10-26）
---   没 levels 的建筑 → 返回 nil（单级建筑，调用方自己处理）。
---   ⚠️ levels 里的数值是**该等级的最终值**，不是增量，所以直接返回、不要累加。
---@param id string
---@param level number 1~levelMax
---@return table|nil
function Buildings.levelOf(id, level)
    local def = Buildings.get(id)
    if not def or not def.levels then return nil end
    local lv = math.max(1, math.min(#def.levels, math.floor(tonumber(level) or 1)))
    return def.levels[lv]
end

--- 该建筑的最高等级（单级建筑返回 1）
---@param id string
---@return number
function Buildings.maxLevelOf(id)
    local def = Buildings.get(id)
    if not def or not def.levels then return 1 end
    return #def.levels
end

--- 该建筑在某等级下的显示名（有 levels 用 levels[i].name，否则用 def.name）
---@param id string
---@param level number|nil
---@return string
function Buildings.nameOf(id, level)
    local def = Buildings.get(id)
    if not def then return id end
    if not def.levels then return def.name end
    local ld = Buildings.levelOf(id, level or 1)
    return (ld and ld.name) or def.name
end

--- 某等级的实际效果（有 levels 取该级；单级建筑取 def 本身）
---@param id string
---@param level number|nil
---@return table
function Buildings.effectAt(id, level)
    local def = Buildings.get(id)
    if not def then return {} end
    if not def.levels then return def end
    return Buildings.levelOf(id, level or 1) or def
end

return Buildings
