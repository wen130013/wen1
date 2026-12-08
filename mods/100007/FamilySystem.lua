-- 家谱、同住家庭与宗族分开保存；亲属字段只存ID，查询不修改历史。
local Config = require("data.FamilyConfig")
local Context = require("core.PlayerContext")
local StartPreparation = require("core.StartPreparation")
local MonthWork = require("core.MonthWork")
local Family = {}
-- CharacterSystem 与 FamilySystem 互相 require（不能提到模块顶部，会成环）；
--   processYear 的生育循环对每个人物访问它，用惰性缓存避免逐人 pcall(require)。
local CS
local function characters()
    if not CS then CS = require("systems.CharacterSystem") end
    return CS
end
-- TimeSystem.month 被热路径反复调用（经济逐省经 auditBonus 走 Family.month），
--   原来每次 t 缺省都 pcall(require)。提到模块级（TimeSystem 不反向依赖本模块）。
local TimeSystem = require("core.TimeSystem")
-- 运行时索引不进入familyState/JSON，换世界或每轮ensure时重建。
---@type table<table, table>
local indexes = setmetatable({}, { __mode = "k" })

-- 宗族成员索引（见 Family.houseMembers；与 indexFor 同生共死）
---@type table<table, table<table, table[]>>
local houseIndexes = setmetatable({}, { __mode = "k" })

-- 「对象仍在册」的身份集合（见 rosterSet；与 indexFor 同生共死）
---@type table<table, table<table, boolean>>
local liveSets = setmetatable({}, { __mode = "k" })

local function indexFor(gs)
    local idx = indexes[gs]
    if not idx or idx.factions ~= gs.factions then
        idx = { factions = gs.factions, people = {} }
        for _, f in pairs(gs.factions or {}) do
            for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
                for _, c in ipairs(list) do if c.id then idx.people[c.id] = c end end
            end
        end
        indexes[gs] = idx
        liveSets[gs] = nil          -- 身份集合与人物索引同生共死
        houseIndexes[gs] = nil
    end
    return idx.people
end

-- 🔴 2026-11-18：「对象仍在册」的集合索引。
--
--   为什么需要：`Family.live` 原来在按 id 找到对象后，还要**线性扫描**该国的
--   characters/consorts 数组确认它真的还在册（防止 hash 索引拿到已移除的旧对象）。
--   这个校验本身是对的，但它是 O(该国人数)；household-settle 对每户每成员
--   都要调好几次 → 实测单月出现过 48ms 的不可让出单元。
--
--   改成：按"人物表容器"建一次身份集合（key 是对象本身），校验变成 O(1)。
--   ⚠️ 索引只在容器引用或某国数组长度变化时重建 —— 数组增删都会改变长度，
--      所以不会漏掉"同一长度下换了人"以外的情形；那一种由 idx.people 的
--      对象相等判定兜住（见 live 的双重校验）。
---@param gs table
---@param f table
---@return table<table, boolean>|nil
local function rosterSet(gs, f)
    local entry = liveSets[gs]
    if not entry or entry.factions ~= gs.factions then
        entry = { factions = gs.factions, byFaction = {} }
        liveSets[gs] = entry
    end
    local rec = entry.byFaction[f]
    local chars, consorts = f.characters or {}, f.consorts or {}
    local stamp = #chars * 1000003 + #consorts
    if rec and rec.stamp == stamp then return rec.set end
    local set = {}
    for _, list in ipairs({ chars, consorts }) do
        for _, c in ipairs(list) do set[c] = true end
    end
    entry.byFaction[f] = { stamp = stamp, set = set }
    return set
end

---@param value number
---@return string
function Family.key(value)
    return string.format("%.0f", value)
end

---@param t? table
---@return number
function Family.month(t)
    t = t or TimeSystem.getState()
    return math.floor(t.year * 12 + t.month)
end

---@param gs table
---@return table
local function state(gs)
    gs.familyState = gs.familyState or {}
    local s = gs.familyState
    s.version = 1
    -- 登记热路径不再为固定键创建临时数组；保持逐字段读写次序及元表语义。
    s.deceased = s.deceased or {}
    s.households = s.households or {}
    s.houses = s.houses or {}
    s.relations = s.relations or {}
    s.tasks = s.tasks or {}
    s.programs = s.programs or {}
    s.consumption = s.consumption or {}
    s.proposals = s.proposals or {}
    s.nextTaskId = s.nextTaskId or 1
    return s
end

---@param gs table
---@param id number|nil
---@return table|nil
function Family.live(gs, id)
    if not id then return nil end
    local c = indexFor(gs)[id]
    if not c or c.alive == false then return nil end
    local f = gs.factions and gs.factions[c.factionId]
    if not f then return nil end
    -- 索引只加速定位；行动仍要求对象真实留在所属国当前人物表。
    -- O(1) 身份集合（原来是线性扫描，实测单月 48ms 尖峰）。
    local set = rosterSet(gs, f)
    if set[c] then return c end
    return nil
end

---@param gs table
---@param id number|nil
---@return table|nil
function Family.find(gs, id)
    if not id then return nil end
    local c = indexFor(gs)[id]
    if c then return c end
    return gs.familyState and gs.familyState.deceased and gs.familyState.deceased[Family.key(id)] or nil
end

---@param gs table
---@param includeDead? boolean
---@return table[]
function Family.people(gs, includeDead)
    local out, seen = {}, {}
    for _, f in pairs(gs.factions or {}) do
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(list) do
                if c.id and not seen[c.id] and (includeDead or c.alive ~= false) then
                    seen[c.id] = true
                    out[#out + 1] = c
                end
            end
        end
    end
    if includeDead then
        for _, c in pairs(state(gs).deceased) do
            if not seen[c.id] then seen[c.id] = true; out[#out + 1] = c end
        end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end
-- 仅用于辨认原实现；公开people仍按ID排序，包装/替换后必须调用公开入口。
local defaultPeople = Family.people

local TRAIT_WEIGHTS = {
    ["勤勉"] = { responsibility = 20, ambition = 10 }, ["懒惰"] = { responsibility = -20 },
    ["慷慨"] = { thrift = -25, responsibility = 10 }, ["贪婪"] = { thrift = 25 },
    ["诚实"] = { trust = 20 }, ["狡诈"] = { trust = -15 },
    ["勇敢"] = { courage = 25 }, ["怯懦"] = { courage = -25 },
    ["野心勃勃"] = { ambition = 25 }, ["知足"] = { ambition = -20 },
    ["仁慈"] = { responsibility = 15, grudge = -15 }, ["冷酷"] = { grudge = 15 },
    ["暴躁"] = { grudge = 25 }, ["冷静"] = { grudge = -20 },
    ["多疑"] = { trust = -20, grudge = 10 }, ["信任"] = { trust = 15 },
    ["节制"] = { thrift = 10 }, ["放纵"] = { thrift = -10 },
}

---@param gs table
---@param c table
---@param t? table
function Family.register(gs, c, t)
    if not c or not c.id then return end
    local s = state(gs)
    if c.alive ~= false then indexFor(gs)[c.id] = c end
    Context.ensurePerson(gs, c)
    local p = c.personal
    p.stress = p.stress or 0
    p.living = p.living or 50
    p.practice = p.practice or 0
    p.reason = p.reason or "尚未选择个人行动"
    if not p.personality then
        p.personality = { responsibility = 50, ambition = 50, thrift = 50, trust = 50, courage = 50, grudge = 50 }
        for _, trait in ipairs(c.traits or {}) do
            for key, delta in pairs(TRAIT_WEIGHTS[trait] or {}) do
                p.personality[key] = math.max(0, math.min(100, p.personality[key] + delta))
            end
        end
    end
    -- 有明确父母才继承宗族；姓名/同姓绝不构造血缘。
    local parent = Family.find(gs, c.parentId) or Family.find(gs, c.motherId)
    if not c.houseId then c.familyHouseDerived = true end
    if not c.householdId then c.familyHomeDerived = true end
    c.houseId = c.houseId or (parent and parent.houseId) or ("house:" .. Family.key(c.id))
    local house = s.houses[c.houseId]
    if not house then
        -- ⚠️ 2026-10-23 家族领地（照 CK3 的 House Seat）：
        --   seatId = 该家族的根基省份，**创建时固定，永不改变**（用户拍板）。
        --   首次创建时取家族始祖当前所在地；没有则取所属势力都城。
        --   作用：家族声望 + 招兵上限（见 Family.houseSeatBonus）。
        local seat
        local rp = c.personal and c.personal.provinceId
        if rp and gs.provinces and gs.provinces[rp] then
            seat = rp
        else
            local f = gs.factions and gs.factions[c.factionId]
            seat = f and f.capitalId
        end
        house = {
            id = c.houseId, name = (c.name or "无名") .. "氏族", headId = c.id,
            gold = 0, prestige = 0,
            seatId = seat,          -- 家族领地（固定不变）
        }
        s.houses[c.houseId] = house
    end
    c.householdId = c.householdId or (parent and (c.age or 0) < Config.adultAge and parent.householdId) or ("home:" .. Family.key(c.id))
    local home = s.households[c.householdId]
    if not home then
        home = { id = c.householdId, headId = c.id, members = {}, gold = 0 }
        s.households[c.householdId] = home
    end
    if c.alive ~= false then
        local present = false
        for _, id in ipairs(home.members) do if id == c.id then present = true; break end end
        if not present then home.members[#home.members + 1] = c.id end
    end
    c.familyInitialized = true
end

-- 🔴 2026-11-18：宗族成员索引。
--   为什么需要：`requestSupport` 原来用 `Family.people(gs)` 遍历**全世界人物**
--   只为算一个宗族的储备，生活水平低的人一多就出现 50ms 级不可让出单元。

--- 某宗族的全部活人成员。
---@param gs table
---@param houseId string|number
---@return table[]
function Family.houseMembers(gs, houseId)
    if not houseId then return {} end
    local byHouse = houseIndexes[gs]
    if not byHouse or byHouse.factions ~= gs.factions then
        byHouse = { factions = gs.factions, map = {} }
        for _, f in pairs(gs.factions or {}) do
            for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
                for _, c in ipairs(list) do
                    if c.id and c.alive ~= false and c.houseId then
                        local bucket = byHouse.map[c.houseId]
                        if not bucket then bucket = {}; byHouse.map[c.houseId] = bucket end
                        bucket[#bucket + 1] = c
                    end
                end
            end
        end
        houseIndexes[gs] = byHouse
    end
    return byHouse.map[houseId] or {}
end

---@param gs table
---@param t? table
function Family.ensure(gs, t)
    local s = state(gs)
    indexes[gs] = nil
    local people = Family.people(gs, true)
    StartPreparation.checkpoint("family.people")
    indexFor(gs)
    for _, c in ipairs(people) do
        Family.register(gs, c, t)
        StartPreparation.checkpoint("family.register-person")
    end
    -- 派生旧档归属按谱系递归解析，不依赖人物ID或注册顺序；显式婚后/分支归属不覆盖。
    local resolved, visiting = {}, {}
    local function resolve(c)
        if resolved[c.id] or visiting[c.id] then return end
        visiting[c.id] = true
        local parent = Family.find(gs, c.parentId) or Family.find(gs, c.motherId)
        if parent then
            resolve(parent)
            if c.familyHouseDerived then c.houseId = parent.houseId end
            if c.familyHomeDerived and (c.age or 0) < Config.adultAge and c.alive ~= false and parent.alive ~= false and parent.householdId ~= c.householdId then
                local old, home = s.households[c.householdId], s.households[parent.householdId]
                if old and home then
                    -- 仅单人派生家庭可搬共同金，不能把多人共有的钱跟一个孩子搬走。
                    if #old.members <= 1 then home.gold = home.gold + old.gold; old.gold = 0 end
                    for i = #old.members, 1, -1 do if old.members[i] == c.id then table.remove(old.members, i) end end
                    c.householdId = parent.householdId
                    local present = false
                    for _, id in ipairs(home.members) do if id == c.id then present = true; break end end
                    if not present then home.members[#home.members + 1] = c.id end
                end
            end
        end
        visiting[c.id] = nil
        resolved[c.id] = true
    end
    for _, c in ipairs(people) do
        resolve(c)
        StartPreparation.checkpoint("family.resolve-person")
    end

    -- ⚠️ 2026-10-23 旧档兼容：老存档的家族没有 seatId（家族领地字段是后加的）。
    --   这里给缺 seatId 的家族补一个（取族长当前所在地，没有则取首都）。
    --   只补一次 —— 补过之后就不再变（用户拍板：领地固定不变）。
    for hid, house in pairs(s.houses or {}) do
        if house.seatId == nil then
            local seat
            local head = house.headId and Family.find(gs, house.headId)
            if head and head.personal and head.personal.provinceId then
                seat = head.personal.provinceId
            else
                -- 找该家族任意在世成员
                for _, c in ipairs(people) do
                    if c.houseId == hid and c.alive ~= false and c.personal and c.personal.provinceId then
                        seat = c.personal.provinceId
                        break
                    end
                end
            end
            if not seat and head then
                local f = gs.factions and gs.factions[head.factionId]
                seat = f and f.capitalId
            end
            house.seatId = seat
        end
        StartPreparation.checkpoint("family.house-seat")
    end

    -- 死亡、失效或三个月未答复的提议自动结束；不替玩家同意。
    local now = Family.month(t)
    for key, proposal in pairs(s.proposals) do
        local from, to = Family.live(gs, proposal.fromId), Family.live(gs, proposal.toId)
        if not from or not to or now - proposal.month > 3 then
            s.proposals[key] = nil
            if from and from.pendingMarriageId == proposal.toId then
                from.pendingMarriageId = nil
                Family.record(gs, from, "婚配提议因过期或对象失效结束", t)
            end
        end
        StartPreparation.checkpoint("family.proposal")
    end
end

---@param gs table
---@param c table
---@return table|nil
function Family.task(gs, c)
    local task = c and c.personal and c.personal.taskId and gs.familyState and gs.familyState.tasks[c.personal.taskId]
    return task and task.status == "active" and task.workerId == c.id and task or nil
end

---@param gs table
---@param c table
---@return table|nil
function Family.household(gs, c)
    return c and gs.familyState and gs.familyState.households[c.householdId] or nil
end
local defaultHousehold = Family.household

-- 错峰单事务的候选结构，不缓存人物/位置/余额。公开people/household或动态数据走原路径。
-- 先全域首活ID去重，再筛同省∪同家庭，最后只排序K；Person原有聚合仍按ID顺序执行。
local personQueryProfiling = false
---@type table
local personQueryProfile = {}
function Family.beginPersonQueryProfile()
    personQueryProfile = { calls = 0, fastCalls = 0, fallbackCalls = 0, scanned = 0,
        unique = 0, returned = 0, sortItems = 0, cpuMs = 0, maxCallMs = 0 }
    personQueryProfiling = true
end
function Family.endPersonQueryProfile() personQueryProfiling = false end
function Family.getPersonQueryProfile()
    local out = {}; for k, v in pairs(personQueryProfile) do out[k] = v end; return out
end
local function queryPlain(v) return type(v) == "table" and getmetatable(v) == nil end
local function queryKey(v) return v == nil or type(v) == "number" or type(v) == "string" or type(v) == "boolean" end
local function queryNumber(v) return v == nil or type(v) == "number" end
local function selectedPeople(gs, homeId, pid)
    if getmetatable(Family) ~= nil or Family.people ~= defaultPeople or Family.household ~= defaultHousehold
        or not queryPlain(gs) or not queryKey(homeId) or not queryKey(pid) or getmetatable(Config) ~= nil
        or type(Config.adultAge) ~= "number" or type(Config.adultCost) ~= "number"
        or type(Config.childCost) ~= "number" then return nil, 0, 0 end
    local factions, s = gs.factions, gs.familyState
    if not queryPlain(factions) or not queryPlain(s) or not queryPlain(s.households) then return nil, 0, 0 end
    -- 聚合中的home.gold算术也可能触发模组；不能在这种回调之前预筛后续人物。
    local home = homeId ~= nil and s.households[homeId] or nil
    if home and (not queryPlain(home) or not queryNumber(home.gold)) then return nil, 0, 0 end
    local out, seen, scanned, unique, idType = {}, {}, 0, 0, ""
    for _, f in pairs(factions) do
        if not queryPlain(f) then return nil, scanned, unique end
        for which = 1, 2 do
            local list = f.characters
            if which == 2 then list = f.consorts end
            if list then
                if not queryPlain(list) then return nil, scanned, unique end
                for _, c in ipairs(list) do
                    scanned = scanned + 1
                    if type(c) ~= "table" or getmetatable(c) ~= nil then return nil, scanned, unique end
                    local id = c.id
                    if id and not seen[id] and c.alive ~= false then
                        local kind = type(id)
                        if (kind ~= "number" and kind ~= "string") or id ~= id
                            or (idType ~= "" and idType ~= kind) then return nil, scanned, unique end
                        idType, seen[id], unique = kind, true, unique + 1
                        local p = c.personal
                        if type(p) ~= "table" or getmetatable(p) ~= nil then return nil, scanned, unique end
                        local sameHome = homeId ~= nil and c.householdId == homeId
                        if sameHome and (not queryNumber(c.age) or not queryNumber(p.gold)) then return nil, scanned, unique end
                        if sameHome or pid ~= nil and p.provinceId == pid then out[#out + 1] = c end
                    end
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out, scanned, unique
end

--- 内部候选入口；不改变公开people，fallback保持其副作用/顺序/重复项，不自行再过滤。
function Family.personDecisionPeople(gs, homeId, pid)
    local started = personQueryProfiling and MonthWork.clock() or 0
    local out, scanned, unique = selectedPeople(gs, homeId, pid)
    local fast = out ~= nil
    if not out then out = Family.people(gs) end
    if personQueryProfiling then
        local elapsed = math.max(0, (MonthWork.clock() - started) * 1000)
        local p = personQueryProfile
        p.calls, p.scanned, p.unique = p.calls + 1, p.scanned + scanned, p.unique + unique
        p.returned, p.sortItems = p.returned + #out, p.sortItems + (fast and #out or 0)
        p.fastCalls, p.fallbackCalls = p.fastCalls + (fast and 1 or 0), p.fallbackCalls + (fast and 0 or 1)
        p.cpuMs, p.maxCallMs = p.cpuMs + elapsed, math.max(p.maxCallMs, elapsed)
    end
    return out
end

---@param gs table
---@param c table
---@return table|nil
function Family.house(gs, c)
    return c and gs.familyState and gs.familyState.houses[c.houseId] or nil
end

---@param gs table
---@param home table
---@return number
function Family.cost(gs, home)
    local cost = 0
    for _, id in ipairs(home.members or {}) do
        local c = Family.live(gs, id)
        if c then cost = cost + ((c.age or 0) >= Config.adultAge and Config.adultCost or Config.childCost) end
    end
    return cost
end

---@param gs table
---@param c table
---@param text string
---@param t? table
function Family.record(gs, c, text, t)
    Family.register(gs, c, t)
    local p = c.personal
    p.history[#p.history + 1] = { month = Family.month(t), text = text }
    p.reason = text
end

---@param gs table
---@param c table
---@param t? table
function Family.archive(gs, c, t)
    if not c or not c.id then return end
    Family.register(gs, c, t)
    local s = state(gs)
    if s.deceased[Family.key(c.id)] then return end
    c.alive = false
    c.deathMonth = Family.month(t)
    local f = gs.factions and gs.factions[c.factionId]
    c.deathAge = f and f.leaderId == c.id and f.leader and f.leader.age or c.age
    c.age = c.deathAge
    s.deceased[Family.key(c.id)] = c
    for key, proposal in pairs(s.proposals) do
        if proposal.fromId == c.id or proposal.toId == c.id then
            s.proposals[key] = nil
            local from = Family.live(gs, proposal.fromId)
            if from and from.pendingMarriageId == proposal.toId then from.pendingMarriageId = nil end
        end
    end
    local spouse = Family.find(gs, c.spouseId)
    if spouse and spouse.spouseId == c.id then
        spouse.formerSpouseIds = spouse.formerSpouseIds or {}
        spouse.formerSpouseIds[#spouse.formerSpouseIds + 1] = c.id
        spouse.spouseId = nil
    end
    local home = Family.household(gs, c)
    if home then
        for i = #home.members, 1, -1 do if home.members[i] == c.id then table.remove(home.members, i) end end
        if home.headId == c.id then home.headId = home.members[1] end
    end
    local house = Family.house(gs, c)
    if house and house.headId == c.id then
        house.headId = nil
        for _, member in ipairs(Family.people(gs)) do
            if member.id ~= c.id and member.houseId == house.id and (member.age or 0) >= Config.adultAge then
                house.headId = member.id; break
            end
        end
    end
    -- 🔴 2026-11-17 性能（用户："每月会卡顿，越玩越卡"）：
    --   归档后**从在朝名单 f.characters 移除**。
    --
    --   为什么必须移：原来 archive 只做 alive=false + 塞进 deceased，
    --   人还留在 f.characters 里。于是每次月结遍历「全部国家 × 全部人物」时
    --   要把**所有历史死人**也走一遍（只是 `if c.alive ~= false` 跳过）。
    --   实测 29 个月：人物AI 16.4ms → 38.7ms（+136%），就是被死人拖的。
    --
    --   安全性（已逐个核实依赖点）：
    --     · 血缘追溯走 gameState._charIndex，而 rebuildIndex 会**先**从
    --       familyState.deceased 收录死者 → 移除后索引不丢。
    --     · getById 的遍历兜底只在索引未建时用；正常路径命中索引。
    --     · 全家福聚合（FamilySystem 里扫 characters 那段）本来就有 alive 过滤。
    --     · 存档只序列化 f.characters 与 familyState；deceased 完整保留。
    --     · 代码里已有先例：CharacterSystem:1287 / MilitarySystem:1293
    --       都在用 table.remove 从 characters 移除人物。
    --   ⚠️ 只移 f.characters，**不动 deceased** —— 族谱/人物档案仍能查到他。
    do
        local owner = gs.factions and gs.factions[c.factionId]
        local list = owner and owner.characters
        if list then
            for i = #list, 1, -1 do
                if list[i] and list[i].id == c.id then
                    table.remove(list, i)
                    break
                end
            end
        end
    end
    print("[Family] 归档亡故人物 " .. Family.key(c.id) .. " " .. (c.name or "?"))
end

---@param gs table
---@param c table
---@return table<string, number>, boolean
local function ancestors(gs, c)
    local out, visiting, visited = {}, {}, {}
    local complete = true
    local function walk(person, depth)
        if not person then complete = false; return end
        if visiting[person.id] then complete = false; return end
        if visited[person.id] and visited[person.id] <= depth then return end
        visited[person.id] = depth
        visiting[person.id] = true
        if not person.parentId and not person.motherId then
            if person.ancestryKnown ~= true then complete = false end
        else
            for _, key in ipairs({ "parentId", "motherId" }) do
                local id = person[key]
                if not id then complete = false
                else
                    local sid = Family.key(id)
                    out[sid] = math.min(out[sid] or depth, depth)
                    walk(Family.find(gs, id), depth + 1)
                end
            end
        end
        visiting[person.id] = nil
    end
    walk(c, 1)
    return out, complete
end

---@param gs table
---@param aId number
---@param bId number
---@return string, number
function Family.kinship(gs, aId, bId)
    local a, b = Family.find(gs, aId), Family.find(gs, bId)
    if not a or not b then return "关系未明", 0 end
    if aId == bId then return "本人", 0 end
    if a.parentId == bId then return "父亲", 20 end
    if a.motherId == bId then return "母亲", 20 end
    if b.parentId == aId or b.motherId == aId then return "子女", 20 end
    if (a.parentId and a.parentId == b.parentId) or (a.motherId and a.motherId == b.motherId) then return "兄弟姐妹", 10 end
    if a.spouseId == bId then return "配偶", 0 end
    local aa = ancestors(gs, a)
    local bb = ancestors(gs, b)
    if aa[Family.key(bId)] == 2 then return "祖父母", 10 end
    if bb[Family.key(aId)] == 2 then return "孙辈", 10 end
    for id, depth in pairs(aa) do if depth <= 2 and (bb[id] or 99) <= 2 then return "近亲旁系", 5 end end
    if a.houseId and a.houseId == b.houseId then return "同宗", 2 end
    return "无已知亲属关系", 0
end

---@param gs table
---@param aId number
---@param bId number
---@return number
function Family.opinion(gs, aId, bId)
    local _, base = Family.kinship(gs, aId, bId)
    local r = state(gs).relations[Family.key(aId) .. ":" .. Family.key(bId)] or {}
    return math.max(-100, math.min(100, base + (r.affection or 0) + (r.care or 0)))
end

---@param gs table
---@param a table
---@param b table
---@return boolean, string|nil
function Family.canMarry(gs, a, b)
    if not a or not b or a.id == b.id or not Family.live(gs, a.id) or not Family.live(gs, b.id) then return false, "双方须是现世界存活人物" end
    if (a.age or 0) < Config.adultAge or (b.age or 0) < Config.adultAge then return false, "婚配双方须满18岁" end
    if a.spouseId or b.spouseId then return false, "双方须无当前配偶" end
    if a.gender == b.gender then return false, "当前版本仅实现男女婚配" end
    if a.factionId ~= b.factionId then return false, "跨国婚配与迁籍尚未开放" end
    if not a.personal or not b.personal or not a.personal.provinceId or a.personal.provinceId ~= b.personal.provinceId then return false, "双方须在同一地点，尚未接跨省旅行" end
    local aa, ac = ancestors(gs, a)
    local bb, bc = ancestors(gs, b)
    if aa[Family.key(b.id)] or bb[Family.key(a.id)] then return false, "直系亲属不可婚配" end
    for id, depth in pairs(aa) do
        if depth <= 3 and (bb[id] or 99) <= 3 then return false, "已知近亲不可婚配" end
    end
    if not ac or not bc then return false, "祖先资料不完整，无法排除近亲；不自动判定无亲属" end
    return true, nil
end

---@param gs table
---@param father table|nil
---@param mother table|nil
---@param t? table
---@return boolean, string|nil
function Family.canBirth(gs, father, mother, t, isConcubine)
    if not father or not mother or not Family.live(gs, father.id) or not Family.live(gs, mother.id) then return false, "父母须存活" end
    if father.gender ~= "男" or mother.gender ~= "女" then return false, "性别不符" end
    if isConcubine then
        -- ⚠️ 2026-10-22 妃嫔生育（照 CK3 的最简版）：
        --   CK3 的妃嫔就是"额外的生育渠道"，不要求正式婚配关系。
        --   这里只校验"她确实是这位国君的妃嫔"，其余条件（同国、年龄、间隔）照旧。
        if father.isRuler ~= true then return false, "只有国君可有妃嫔" end
        if mother.concubineOf ~= father.id then return false, "她不是这位国君的妃嫔" end
    else
        if father.spouseId ~= mother.id or mother.spouseId ~= father.id then return false, "须是双方同意的当前配偶" end
    end
    if father.factionId ~= mother.factionId or not father.personal.provinceId or father.personal.provinceId ~= mother.personal.provinceId then return false, "配偶须在同一国同一地点" end
    if (father.age or 0) < 18 or (mother.age or 0) < 18 or (mother.age or 99) > 45 then return false, "不符合生育年龄" end
    if father.wantsChildren == false or mother.wantsChildren == false then return false, "双方须愿意生育" end
    local now = Family.month(t)
    if (father.lastBirthMonth and now - father.lastBirthMonth < Config.birthInterval) or (mother.lastBirthMonth and now - mother.lastBirthMonth < Config.birthInterval) then return false, "生育间隔不足24个月" end
    local aa, ac = ancestors(gs, father)
    local bb, bc = ancestors(gs, mother)
    if aa[Family.key(mother.id)] or bb[Family.key(father.id)] then return false, "直系亲属不可生育" end
    for id, depth in pairs(aa) do if depth <= 3 and (bb[id] or 99) <= 3 then return false, "已知近亲不可生育" end end
    if not ac or not bc then return false, "祖先资料不完整" end
    return true, nil
end

---@param gs table
---@param child table
---@param father table
---@param mother table
---@param t? table
function Family.onBirth(gs, child, father, mother, t)
    child.houseId, child.householdId = father.houseId, mother.householdId
    child.familyHouseDerived, child.familyHomeDerived = false, false
    child.birthMonth = Family.month(t)
    child.ancestryKnown = true
    for _, parent in ipairs({ father, mother }) do
        parent.childIds = parent.childIds or {}
        local present = false
        for _, id in ipairs(parent.childIds) do if id == child.id then present = true; break end end
        if not present then parent.childIds[#parent.childIds + 1] = child.id end
    end
    father.lastBirthMonth, mother.lastBirthMonth = child.birthMonth, child.birthMonth
    Family.register(gs, child, t)
    -- _index可能已建临时独居家庭；出生后只留真实共同生活成员。
    for id, home in pairs(state(gs).households) do
        if id ~= child.householdId then
            for i = #home.members, 1, -1 do if home.members[i] == child.id then table.remove(home.members, i) end end
        end
    end
    Family.record(gs, father, "子女出生：" .. (child.name or "?"), t)
    Family.record(gs, mother, "子女出生：" .. (child.name or "?"), t)
end

--- 强制触发一次年度生育判定（调试用，2026-10-22）
---   与 processYear 的区别：**跳过"今年已跑过"的检查**，也不消耗年度标记。
---   用途：验证妃嫔/正妻生育链路，不用等真实年份推进。
---   ⚠️ 仍然遵守生育间隔、年龄、同地点等真实条件 —— 这是"加速"不是"作弊"。
---@param gs table
---@param t? table
---@return integer 本次出生人数
function Family.forceBirthOnce(gs, t)
    Family.ensure(gs, t)
    local count = 0
    local CS = require("systems.CharacterSystem")
    for _, father in ipairs(Family.people(gs)) do
        if father.gender == "男" then
            -- ① 正妻
            if father.spouseId then
                local mother = Family.live(gs, father.spouseId)
                local ok, why = Family.canBirth(gs, father, mother, t)
                if ok then
                    local f = gs.factions[father.factionId]
                    if f and CS.bearChild(gs, f, father, mother, t) then
                        count = count + 1
                        print(string.format("[Family] 调试生育：正妻 %s 为 %s 诞下一子（嫡出）",
                            tostring(mother and mother.name), tostring(father.name)))
                    end
                else
                    print(string.format("[Family]   正妻 %s 未孕：%s",
                        tostring(mother and mother.name), tostring(why)))
                end
            end
            -- ② 妃嫔
            if father.isRuler == true then
                local f = gs.factions[father.factionId]
                CS.ensureConcubineLinks(gs, father.factionId)
                for _, cm in ipairs((f and f.consorts) or {}) do
                    if cm.concubineOf == father.id and Family.live(gs, cm.id) then
                        local ok = Family.canBirth(gs, father, cm, t, true)
                        if ok and f and CS.bearChild(gs, f, father, cm, t) then
                            count = count + 1
                            local kids = CS.childrenOf and CS.childrenOf(gs, father) or {}
                            local newest = kids[#kids]
                            local birthTag = ""
                            if newest and newest.traits then
                                for _, tid in ipairs(newest.traits) do
                                    if tid == "庶出" or tid == "嫡出" then
                                        birthTag = "（" .. tid .. "）"
                                        break
                                    end
                                end
                            end
                            print(string.format("[Family] 调试生育：妃嫔 %s 为 %s 诞下 %s%s",
                                tostring(cm.name), tostring(father.name),
                                tostring(newest and newest.name or "?"), birthTag))
                        end
                    end
                end
            end
        end
    end
    return count
end

---@param gs table
---@param t? table
function Family.processYear(gs, t)
    Family.ensure(gs, t)
    local s = state(gs)
    local now = Family.month(t)
    if s.lastBirthYear == math.floor(now / 12) then return end
    s.lastBirthYear = math.floor(now / 12)
    local count = 0
    for _, father in ipairs(Family.people(gs)) do
        -- ① 正妻（原有逻辑）
        if father.gender == "男" and father.spouseId then
            local mother = Family.live(gs, father.spouseId)
            if Family.canBirth(gs, father, mother, t) and math.random() < Config.birthChance then
                local f = gs.factions[father.factionId]
                if f and characters().bearChild(gs, f, father, mother, t) then count = count + 1 end
            end
        end
        -- ② 妃嫔（2026-10-22，照 CK3 的最简版：妃嫔 = 额外的生育渠道）
        --   只有国君有妃嫔；随机挑一位（本来就有生育间隔约束，不会爆人口）
        if father.gender == "男" and father.isRuler == true then
            local f = gs.factions[father.factionId]
            -- 先补全 concubineOf（历史数据可能没有这个字段）
            characters().ensureConcubineLinks(gs, father.factionId)
            local pool = {}
            for _, cm in ipairs((f and f.consorts) or {}) do
                if cm.concubineOf == father.id and Family.live(gs, cm.id) then
                    pool[#pool + 1] = cm
                end
            end
            if #pool > 0 then
                local mother = pool[math.random(#pool)]
                -- 妃嫔的生育概率略低于正妻（0.7 倍），体现"正妻优先"
                if Family.canBirth(gs, father, mother, t, true)
                    and math.random() < Config.birthChance * 0.7 then
                    if f and characters().bearChild(gs, f, father, mother, t) then count = count + 1 end
                end
            end
        end
    end
    print("[Family] 年度家庭生育 " .. count .. "（含正妻与妃嫔）；未改变省份聚合人口")
end

-- ---------------------------------------------------------------------------
-- 家族领地加成（2026-10-23）
--
--   照 CK3 的 House Seat：每个家族有一块固定的根基省份，提供：
--     ① 家族声望   —— 每月名声 +N
--     ② 招兵上限   —— recruit 修正（提升兵源）
--
--   ⚠️ 加成按**势力**聚合（不是按家族各注册一条规则）——
--     否则势力里有几十个家族就要注册几十条，每月结算遍历爆炸。
--     做法：算"本国所有在世家族的领地加成之和"，注册成一条规则。
-- ---------------------------------------------------------------------------

--- 单个家族领地的加成（基础值，未计声望等级）
Family.HOUSE_SEAT_PRESTIGE = 1      -- 每月名声 +1（基础）
Family.HOUSE_SEAT_RECRUIT  = 0.03   -- 招兵 +3%（基础）

-- 仅运行时诊断，不挂世界/存档；关闭后不读取时钟。记录包含资格预检与fallback全部成本。
---@type table|nil
local seatProfile = nil
local seatProfiling = false
function Family.beginProfile()
    seatProfile = { calls = 0, fastCalls = 0, fallbackCalls = 0, emptyCalls = 0,
        peopleVisited = 0, preflightVisited = 0, preflightMs = 0, maxPreflightMs = 0,
        cpuMs = 0, maxCallMs = 0 }
    seatProfiling = true
end
function Family.endProfile() seatProfiling = false end
---@return table
function Family.getProfile()
    local out = {}
    for k, v in pairs(seatProfile or {}) do out[k] = v end
    return out
end

-- 资格检查与raw临时聚合融合为一遍；不触发getter，不写世界，不创建排序中间数组。
-- 任何相关元表（含受保护元表）/混合ID使临时结果丢弃，走原公开people路径。
-- 整遍不yield：未知后缀可能有元表，不能在公开回调之前新增内部yield。
-- 成功后只在函数尾共享安全点；本函数不承诺全局pairs恶意副作用或绕过月结锁的修改。
-- profile的preflightVisited/preflightMs现在表示这同一遍融合扫描，与peopleVisited/cpuMs不可相加。
local function plainTable(t) return type(t) == "table" and getmetatable(t) == nil end
local function rawSeatHouses(gs, s, factionId, profile)
    if getmetatable(Family) ~= nil or not plainTable(gs) or not plainTable(s)
        or not plainTable(rawget(s, "houses")) then return nil end
    local factions = rawget(gs, "factions")
    if factions == nil or factions == false then return {}, 0 end
    if not plainTable(factions) then return nil end
    local houses = rawget(s, "houses")
    local idsSeen, housesSeen, visited, idType = {}, {}, 0, ""
    -- 用pairs保持调用方受控遍历顺序，不能改next或按本国先过滤同ID。
    for _, f in pairs(factions) do
        if not plainTable(f) then return nil end
        local characters, consorts = rawget(f, "characters"), rawget(f, "consorts")
        for which = 1, 2 do
            local list = characters
            if which == 2 then list = consorts end
            if list then
                if not plainTable(list) then return nil end
                for _, c in ipairs(list) do
                    visited = visited + 1
                    -- 普通表确认一次后直读字段；不能为了检查资格反复调用rawget。
                    if type(c) ~= "table" or getmetatable(c) ~= nil then return nil end
                    local id = c.id
                    -- 只检查people真正选入、会参与sort的ID；死亡/重复不应扩大fallback范围。
                    if id and not idsSeen[id] and c.alive ~= false then
                        local kind = type(id)
                        if kind ~= "number" and kind ~= "string" then return nil end
                        if idType ~= "" and idType ~= kind then return nil end
                        idType = kind
                        idsSeen[id] = true
                        -- 全世界首活人先占ID，再筛目标国；死亡不占seen，洞后人物不访问。
                        if c.factionId == factionId then
                            local hid = c.houseId
                            if hid then
                                local house = houses[hid]
                                if house then
                                    if type(house) ~= "table" or getmetatable(house) ~= nil then return nil end
                                    if house.seatId then housesSeen[hid] = true end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    -- 只计完整成功扫描；失败前缀不逐人写profile，失败整段CPU仍计入preflightMs/cpuMs。
    if profile then profile.preflightVisited = profile.preflightVisited + visited end
    return housesSeen, visited
end

local function finishSeatProfile(profile, started, prestige, recruit)
    if profile then
        local ms = (MonthWork.clock() - started) * 1000
        profile.cpuMs = profile.cpuMs + ms
        profile.maxCallMs = math.max(profile.maxCallMs, ms)
    end
    return prestige, recruit
end

--- 某势力的全部家族领地加成合计
---@param gs table
---@param factionId number
---@return number prestigeDelta 每月名声增量
---@return number recruitBonus 招兵倍率增量
function Family.houseSeatTotals(gs, factionId)
    local profile = seatProfiling and seatProfile or nil
    local started = profile and MonthWork.clock() or 0
    if profile then profile.calls = profile.calls + 1 end
    local s = gs and gs.familyState
    if not s or not s.houses then
        if profile then profile.emptyCalls = profile.emptyCalls + 1 end
        return finishSeatProfile(profile, started, 0, 0)
    end

    local people = Family.people
    local housesSeen = nil --[[@as table?]]
    local visited = 0
    if people == defaultPeople then
        local scanStarted = profile and MonthWork.clock() or 0
        local result, count = rawSeatHouses(gs, s, factionId, profile)
        housesSeen, visited = result, count or 0
        if profile then
            local ms = (MonthWork.clock() - scanStarted) * 1000
            profile.preflightMs = profile.preflightMs + ms
            profile.maxPreflightMs = math.max(profile.maxPreflightMs, ms)
        end
    end
    if housesSeen then
        if profile then
            profile.fastCalls = profile.fastCalls + 1
            profile.peopleVisited = profile.peopleVisited + visited
        end
        -- 不在未知元表后缀之前yield；只在融合扫描成功的整组尾检查一次共享预算。
        if visited > 0 then MonthWork.checkpoint("economy.family.house-seat") end
    else
        if profile then profile.fallbackCalls = profile.fallbackCalls + 1 end
        -- 丢弃纯临时结果；保公开替换/元表读取、排序和副作用原序，本分支不加yield。
        housesSeen, visited = {}, 0
        for _, c in ipairs(people(gs)) do
            if c.factionId == factionId and c.alive ~= false and c.houseId then
                local h = s.houses[c.houseId]
                if h and h.seatId then housesSeen[c.houseId] = true end
            end
            visited = visited + 1
        end
        if profile then profile.peopleVisited = profile.peopleVisited + visited end
    end
    local n = 0
    for _ in pairs(housesSeen) do n = n + 1 end
    -- 仍遍历完所有人后封顶；公开常数每次求值，不跨prestige/recruit回调缓存。
    if n > 10 then n = 10 end
    return finishSeatProfile(profile, started, Family.HOUSE_SEAT_PRESTIGE * n, Family.HOUSE_SEAT_RECRUIT * n)
end

--- 取家族的领地省份名（UI 用）
---@param gs table
---@param houseId string
---@return string
function Family.seatNameOf(gs, houseId)
    local s = gs and gs.familyState
    local house = s and s.houses and s.houses[houseId]
    if not house or not house.seatId then return "—" end
    local prov = gs.provinces and gs.provinces[house.seatId]
    if prov and prov.name then return tostring(prov.name) end
    local Provinces = require("data.Provinces")
    local stat = Provinces and Provinces.byId and Provinces.byId[house.seatId]
    return stat and tostring(stat.name) or ("省" .. tostring(house.seatId))
end

--- 注册家族领地加成到修正器管道（幂等）
function Family.registerModifiers()
    if Family._modsReady then return end
    Family._modsReady = true
    local Modifiers = require("systems.Modifiers")

    Modifiers.rule {
        scope = "faction", key = "prestigeDelta", op = "flat",
        source = "house:seat:prestige",
        value = function(gs, ctx)
            local f = ctx and ctx.faction
            if not f then return 0 end
            local prestige = Family.houseSeatTotals(gs, f.id)
            return prestige
        end,
    }
    Modifiers.rule {
        scope = "faction", key = "recruit", op = "scale",
        source = "house:seat:recruit",
        value = function(gs, ctx)
            local f = ctx and ctx.faction
            if not f then return 1 end
            local _, recruit = Family.houseSeatTotals(gs, f.id)
            return 1 + recruit
        end,
    }
    print("[Family] 家族领地加成已注册（名声 +1/家族、招兵 +3%/家族，上限 10 家）")
end

-- =========================================================================
-- 模组开关（2026-11-15）：家族/婚姻/生育**归属「人物与官制」**（模组 100007）
--
--   跟的是 Features.on("people")，与 CharacterSystem 同一开关。
--   用户："我记得我们还有什么家族什么结婚生孩子这些都算是人物里的吗"
--     → 是。没有人物就没有家族，没有家族就没有婚姻生育。
--
--   关掉后：没有家族索引、没有年度生育、没有家族领地加成；已有数据保留。
--   ⚠️ 之前**没有空代理**，关掉人物后这个模块照常跑（只是拿到空数据），
--      12 个调用方每帧都走一遍真实代码 —— 纯浪费 CPU。
-- =========================================================================

---@return boolean
function Family.isEnabled()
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
    for k, v in pairs(Family) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 集合查询：给空表（调用方会 ipairs/pairs，nil 会崩）
    proxy.people = function() return {} end
    proxy.household = function() return {} end
    proxy.house = function() return nil end
    proxy.personDecisionPeople = function() return {} end
    proxy.houseSeatTotals = function() return {} end
    proxy.kinship = function() return nil end

    -- 单点查询
    proxy.live = function() return nil end
    proxy.find = function() return nil end
    proxy.task = function() return nil end
    proxy.record = function() return nil end
    proxy.seatNameOf = function() return nil end

    -- 数值
    proxy.cost = function() return 0 end
    proxy.opinion = function() return 0 end

    -- 判定：一律 false
    proxy.canMarry = function() return false end
    proxy.canBirth = function() return false end

    -- 写入/月度/年度：空操作
    proxy.register = function() end
    proxy.ensure = function() end
    proxy.archive = function() end
    proxy.onBirth = function() end
    proxy.forceBirthOnce = function() return 0 end
    proxy.processYear = function() end

    -- 性能剖析：给空结构
    proxy.beginProfile = function() end
    proxy.endProfile = function() end
    proxy.getProfile = function() return {} end
    proxy.beginPersonQueryProfile = function() end
    proxy.endPersonQueryProfile = function() end
    proxy.getPersonQueryProfile = function() return {} end

    return proxy
end

if not Family.isEnabled() then
    print("[FamilySystem] 人物模组未启用 → 空代理模式（无家族、无婚姻生育、无家族加成）")
    return makeDisabled()
end

return Family
