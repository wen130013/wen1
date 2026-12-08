-- ============================================================================
-- WandererSystem.lua — 侠客（无国籍人物）（2026-10-24）
--
-- 背景：现有所有人物都挂在某个国家的 f.characters 里。
--   玩家想扮演"不属于任何国家的自由人"，必须有地方存这种人。
--   方案（用户 2026-10-24 拍板）：新建 gs.wanderers 表，
--   PlayerContext.find 也查它 —— 不造"假国家"，不污染国家列表。
--
-- 侠客能做什么（分四批实现，本文件是批 1 的地基）：
--   A 游历  —— 在各国之间移动（复用 PlayerContext.relocate）
--   B 接活  —— 护送/授业/巡查赚钱（复用 FamilyActions 的 work/study）
--   C 投靠  —— 被某国招募当官（复用 CharacterSystem.recruitGuest）
--   D 自立  —— 占一块地建国（复用 CoreSystem.foundNewState）
--
-- 本批只做：创建侠客 / 增删查 / 入仕 / 存读档。
-- ============================================================================

local M = {}

--- 只接受有限正整数人物ID，兼容JSON读回的字符串。
---@param value any
---@return number|nil
local function positiveId(value)
    if type(value) ~= "number" and type(value) ~= "string" then return nil end
    local id = tonumber(value)
    if id and id == id and id > 0 and id < math.huge and id % 1 == 0 then
        return math.floor(id)
    end
    return nil
end

--- 复制普通数据，去掉函数、引擎对象、非有限数和循环；不共享嵌套表、不带元表。
---@param value any
---@param ancestors? table
---@return any
local function copyData(value, ancestors)
    local kind = type(value)
    if kind == "string" or kind == "boolean" then return value end
    if kind == "number" then
        if value == value and value > -math.huge and value < math.huge then return value end
        return nil
    end
    if kind ~= "table" then return nil end
    ancestors = ancestors or {}
    if ancestors[value] then return nil end
    ancestors[value] = true
    local out = {}
    for key, item in pairs(value) do
        if type(key) == "string" or (type(key) == "number" and key == key
            and key > -math.huge and key < math.huge) then
            out[key] = copyData(item, ancestors)
        end
    end
    ancestors[value] = nil
    return out
end

---@class Wanderer
---@field id number
---@field name string
---@field age number
---@field gender string
---@field isWanderer boolean 标记：不属于任何国家
---@field factionId nil     侠客没有所属国
---@field loyalty number    对"当前所在国"的好感

--- 侠客姓名素材（简单取自现有姓氏表；不引入新依赖）
local SURNAMES = { "赵", "钱", "孙", "李", "周", "吴", "郑", "王", "冯", "陈", "褚", "卫" }
local GIVEN = { "无咎", "子期", "伯牙", "季札", "叔向", "子产", "墨翟", "庄周", "惠施", "公孙" }

---@return string
local function randomName()
    return SURNAMES[math.random(#SURNAMES)] .. GIVEN[math.random(#GIVEN)]
end

--- 确保 gs.wanderers 存在
---@param gs table
---@return table[]
function M.ensure(gs)
    gs.wanderers = gs.wanderers or {}
    return gs.wanderers
end

--- 取全部侠客
---@param gs table
---@return table[]
function M.list(gs)
    return gs and gs.wanderers or {}
end

--- 按 id 找侠客（只在侠客表里找）
---@param gs table
---@param id number
---@return table|nil
function M.get(gs, id)
    for _, c in ipairs(M.list(gs)) do
        if c.id == id then return c end
    end
    return nil
end

--- 造一个侠客（无国籍）
---@param gs table
---@param opts? table { name, age, gender, provinceId }
---@return table wanderer
function M.create(gs, opts)
    opts = opts or {}
    local list = M.ensure(gs)

    -- 复用 CharacterSystem 的 id 计数器，避免与正规人物撞号
    local CS = require("systems.CharacterSystem")
    local id = CS._nextId or 1
    CS._nextId = id + 1

    ---@type table
    local c = {
        id = id,
        name = opts.name or randomName(),
        age = opts.age or math.random(18, 40),
        gender = opts.gender or "男",
        isWanderer = true,
        factionId = nil,          -- 关键：不属于任何国家
        diplomacy = math.random(2, 5),
        military = math.random(2, 5),
        management = math.random(2, 5),
        intrigue = math.random(2, 5),
        learning = math.random(2, 5),
        loyalty = math.random(40, 70),
        prestige = 0,          -- 侠客名声（批 4 投靠用；普通人没有这个字段）
        alive = true,
        posts = nil,
        personal = { gold = opts.gold or 20, history = {} },
    }

    -- 起始位置：指定省，否则随便找一个有主的陆地省
    local pid = opts.provinceId
    if not pid then
        for id2, p in pairs(gs.provinces or {}) do
            if not p.isOcean and not p.isWasteland and p.ownerId then pid = id2 break end
        end
    end
    c.personal.provinceId = pid

    -- 特质（照 CK3：1~2 个）
    local okT, Traits = pcall(require, "data.Traits")
    if okT and Traits then
        Traits.roll(c, 2)
        Traits.applyAttrs(c)
    end

    list[#list + 1] = c
    print(string.format("[Wanderer] 侠客 %s 入世（id=%s，所在地 %s）",
        tostring(c.name), tostring(c.id), tostring(pid)))
    return c
end

--- 把侠客从侠客表移除（入仕或死亡时调）
---@param gs table
---@param id number
---@return table|nil removed
function M.remove(gs, id)
    local list = M.list(gs)
    for i = #list, 1, -1 do
        if list[i].id == id then
            local c = list[i]
            table.remove(list, i)
            return c
        end
    end
    return nil
end

--- 侠客入仕：加入某国，转成正常人物
---   走的是既有的"从原势力移出 → 加入新势力"那套（见 CharacterSystem.recruitGuest），
---   但侠客没有原势力，所以这里自己实现。
---@param gs table
---@param wandererId number
---@param factionId number
---@return boolean ok
---@return string msg
function M.joinFaction(gs, wandererId, factionId)
    local c = M.get(gs, wandererId)
    if not c then return false, "此人不是侠客" end
    local f = gs.factions and gs.factions[factionId]
    if not f or f.alive == false then return false, "势力不存在" end
    -- 普通投效不能绕过通缉；只拒目标国，绝不顺手清通缉或提供招安。
    local wanted = f.wantedWanderers
    if type(wanted) == "table" and (wanted[c.id] == true or wanted[tostring(c.id)] == true) then
        return false, "此国正在通缉你，不能投效"
    end

    M.remove(gs, wandererId)

    c.isWanderer = nil
    c.factionId = factionId
    c.loyalty = math.max(c.loyalty or 50, 55)   -- 主动来投，忠诚略高于路人
    c.titleFrom = c.titleFrom or "布衣"
    f.characters = f.characters or {}
    f.characters[#f.characters + 1] = c

    local CS = require("systems.CharacterSystem")
    CS._index(gs, c)

    if gs.addMessage then
        gs.addMessage(string.format("%s 投效 %s。", tostring(c.name), tostring(f.name)),
            "system", factionId == gs.playerFactionId)
    end
    print(string.format("[Wanderer] %s 入仕 %s（id=%s）",
        tostring(c.name), tostring(f.name), tostring(c.id)))
    return true, string.format("%s 已投效 %s", tostring(c.name), tostring(f.name))
end

--- 存档快照（纯数据，供 SaveManager 调）
---@param gs table
---@return table[]
function M.capture(gs)
    local out = {}
    for _, c in ipairs(M.list(gs)) do
        out[#out + 1] = {
            id = c.id, name = c.name, age = c.age, gender = c.gender,
            diplomacy = c.diplomacy, military = c.military, management = c.management,
            intrigue = c.intrigue, learning = c.learning, loyalty = c.loyalty,
            prestige = c.prestige,
            alive = c.alive,
            traits = copyData(c.traits),
            personal = copyData(c.personal),   -- 部曲/粮/行程/突袭冷却与战报整块独立快照
            titleFrom = c.titleFrom,
            houseId = c.houseId,
        }
    end
    return out
end

--- 读档替换整张侠客表；先到者保留，非法/重复/与正规人物撞ID的条目不恢复。
---@param gs table
---@param data table[]|nil
function M.restore(gs, data)
    local list, seen = {}, {}
    gs.wanderers = list -- 旧档缺项和空名单也必须清掉前局，不走追加。
    local CS = require("systems.CharacterSystem")
    local nextId = positiveId(CS._nextId) or 1
    -- 不删改NPC索引；读档后仍由CharacterSystem.ensureInit重建正规人物索引。
    for _, f in pairs(gs.factions or {}) do
        for _, c in ipairs(f.characters or {}) do
            local id = positiveId(c.id)
            if id then seen[id] = true; nextId = math.max(nextId, id + 1) end
        end
        for _, c in ipairs(f.consorts or {}) do
            local id = positiveId(c.id)
            if id then seen[id] = true; nextId = math.max(nextId, id + 1) end
        end
    end
    for _, c in pairs((gs.familyState and gs.familyState.deceased) or {}) do
        local id = positiveId(c.id)
        -- 谱系副本不当作国家人物，不能因此丢掉同ID侠客；只预留历史ID。
        if id then nextId = math.max(nextId, id + 1) end
    end
    for _, rec in ipairs(type(data) == "table" and data or {}) do
        local id = type(rec) == "table" and positiveId(rec.id) or nil
        if id and not seen[id] then
            seen[id] = true
            local c = {
                id = id,
                name = rec.name,
                age = rec.age,
                gender = rec.gender,
                isWanderer = true,
                factionId = nil,
                diplomacy = rec.diplomacy, military = rec.military,
                management = rec.management, intrigue = rec.intrigue,
                learning = rec.learning,
                loyalty = rec.loyalty,
                prestige = rec.prestige or 0,
                alive = rec.alive ~= false,
                traits = copyData(rec.traits),
                personal = type(rec.personal) == "table" and copyData(rec.personal) or { gold = 0, history = {} },
                titleFrom = rec.titleFrom,
                houseId = rec.houseId,
            }
            list[#list + 1] = c
            nextId = math.max(nextId, id + 1)
        end
    end
    CS._nextId = nextId
    print(string.format("[Wanderer] 读档恢复 %d 名侠客", #list))
end

-- =========================================================================
-- 模组开关（2026-11-15）：游侠**归属「人物与官制」**（模组 100007）
--
--   用户 2026-11-14："游侠依赖人物系统（投靠要复用 CharacterSystem.recruitGuest），
--   没有人物就没有侠客这个玩法"。
--   关掉后：没有侠客、不能创建/投靠/捕获；存档读写不处理游侠数据。
-- =========================================================================

---@return boolean
function M.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "people")
    if not okOn then return true end
    return on == true
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(M) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 集合/单点查询：空
    proxy.list = function() return {} end
    proxy.get = function() return nil end
    proxy.capture = function() return {} end
    proxy.ensure = function() end
    proxy.restore = function() end

    -- 创建/删除/投靠：明确失败
    proxy.create = function() return nil end
    proxy.remove = function() return false, "人物模块未启用" end
    proxy.joinFaction = function() return false, "人物模块未启用" end

    return proxy
end

if not M.isEnabled() then
    print("[WandererSystem] 人物模组未启用 → 空代理模式（无侠客）")
    return makeDisabled()
end

return M
