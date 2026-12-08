-- 玩家血缘接续、私人遗产和死亡收据；王位由Character/Leader独立处理。
-- archive只保存死亡事实。年度全部判死后/月首补偿处理，不每帧扫描世界。
local Context = require("core.PlayerContext")
local Family = require("systems.FamilySystem")
local MonthWork = require("core.MonthWork")
local Succ = {}

local function finite(v) return type(v) == "number" and v == v and v > -math.huge and v < math.huge end
local function idKey(id) return Family.key(id) end
local function deathKey(c) return idKey(c.id) .. ":" .. idKey(c.deathMonth) end

---@param gs table
---@return table
function Succ.ensure(gs)
    gs.successionState = gs.successionState or {}
    local s = gs.successionState
    s.version = 1
    s.estates, s.playerReceipts = s.estates or {}, s.playerReceipts or {}
    return s
end

-- 当前活表和正式死亡档案为唯一事实源；索引/playerRecord只作别名，不另算资产。
local function graph(gs, t)
    local people, live, children, copies = {}, {}, {}, {}
    local dead = gs.familyState and gs.familyState.deceased or {}
    local function addCopy(c)
        if not c or not c.id then return end
        copies[c.id] = copies[c.id] or {}
        copies[c.id][#copies[c.id] + 1] = c
    end
    for _, f in pairs(gs.factions or {}) do
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(list) do
                addCopy(c)
                if c.id and not people[c.id] then people[c.id] = c end
                if c.id and c.alive ~= false and c.factionId == f.id then live[c.id] = c end
                MonthWork.checkpoint("succession.people")
            end
        end
        MonthWork.checkpoint("succession.faction")
    end
    -- 侠客同样是当前世界真实人物；索引/玩家档案副本不能代替这张活表。
    for _, c in ipairs(gs.wanderers or {}) do
        addCopy(c)
        if c.id and c.isWanderer then
            if not people[c.id] then people[c.id] = c end
            if c.alive ~= false and people[c.id] == c then live[c.id] = c end
        end
        MonthWork.checkpoint("succession.wanderer")
    end
    for _, c in pairs(dead) do
        if c.id and c.alive == false and finite(c.deathMonth) then
            addCopy(c)
            people[c.id], live[c.id] = c, nil
        end
    end
    addCopy(gs.playerCharacterRecord)
    for _, c in pairs(gs._charIndex or {}) do addCopy(c) end
    local now = Family.month(t)
    local function birth(c)
        if finite(c.birthMonth) then return c.birthMonth end
        return (finite(c.deathMonth) and c.deathMonth or now) - (c.deathAge or c.age or 0) * 12
    end
    local function older(a, b)
        if a.gender ~= b.gender then
            if a.gender == "男" then return true end
            if b.gender == "男" then return false end
        end
        local aa, bb = birth(a), birth(b)
        if aa ~= bb then return aa < bb end
        return a.id < b.id
    end
    local seenEdges = {}
    local function link(parentId, child)
        if not parentId or not people[parentId] or not child or parentId == child.id then return end
        local k = idKey(parentId) .. ":" .. idKey(child.id)
        if seenEdges[k] then return end
        seenEdges[k] = true
        children[parentId] = children[parentId] or {}
        children[parentId][#children[parentId] + 1] = child
    end
    for _, c in pairs(people) do
        link(c.parentId, c); link(c.motherId, c)
        for _, cid in ipairs(c.childIds or {}) do
            local child = people[cid]
            -- 明确双亲与childIds冲突时不造亲；仅旧单向childIds可补谱系事实。
            if child and (child.parentId == c.id or child.motherId == c.id
                or (not child.parentId and not child.motherId)) then link(c.id, child) end
        end
    end
    for _, list in pairs(children) do table.sort(list, older) end
    return { people = people, live = live, children = children, copies = copies, older = older }
end

---@return table[]
local function descendants(g, id, factionId)
    if not id then return {} end
    ---@type table[]
    local out = {}
    local visited = { [id] = true }
    local function walk(parentId)
        for _, c in ipairs(g.children[parentId] or {}) do
            if not visited[c.id] then
                visited[c.id] = true
                local current = g.live[c.id]
                if current and (not factionId or current.factionId == factionId) then out[#out + 1] = current end
                -- 死亡/外国分支仍可有本国活孙辈；活后代也列入供玩家明确预选。
                walk(c.id)
            end
        end
    end
    walk(id)
    return out
end

---@param gs table
---@param actorId number
---@return table[]
function Succ.candidates(gs, actorId)
    if not actorId then return {} end
    return descendants(graph(gs), actorId)
end

-- 国家用同一谱系和稳定排序，但资格限定本国真实活人。
---@param gs table
---@param actorId number
---@param factionId number
---@return table[]
function Succ.countryCandidates(gs, actorId, factionId)
    return descendants(graph(gs), actorId, factionId)
end

---@param gs table
---@param actorId number
---@param heirId number|nil
---@return boolean, string|nil
function Succ.prefer(gs, actorId, heirId)
    local actor = Context.find(gs, actorId)
    if not actor or actor.alive == false or gs.playerCharacterId ~= actorId then return false, "只能由当前存活主角选择本人后代" end
    if heirId ~= nil then
        local allowed = false
        for _, c in ipairs(Succ.candidates(gs, actorId)) do if c.id == heirId then allowed = true; break end end
        if not allowed then return false, "须选择当前世界存活的真实后代" end
    end
    Context.ensurePerson(gs, actor)
    actor.personal.preferredSuccessorId = heirId
    return true, heirId and "已预选人物接续；不授王位、公款或公职" or "已恢复稳定默认接续"
end

local function choose(gs, g, source)
    local list = descendants(g, source.id)
    local preferred = source.personal and source.personal.preferredSuccessorId
    for _, c in ipairs(list) do if c.id == preferred then return c end end
    return list[1]
end

---@param gs table
---@param t? table
---@return table
function Succ.reconcile(gs, t)
    Succ.ensure(gs)
    local g = graph(gs, t)
    for id, c in pairs(g.people) do
        if c.alive == false and finite(c.deathMonth) then
            if gs._charIndex then gs._charIndex[id] = c end
            if gs.playerCharacterId == id then gs.playerCharacterRecord = c end
            for _, copy in ipairs(g.copies[id] or {}) do
                copy.alive, copy.deathMonth, copy.deathAge = false, c.deathMonth, c.deathAge
                copy.posts, copy.training_ = nil, nil
                copy.personal = c.personal
            end
        end
    end
    return g
end

local function captureSource(gs, g, c, estate)
    Context.ensurePerson(gs, c)
    local refunds = gs.familyState and gs.familyState.professions and gs.familyState.professions.refunds or {}
    local newKeys = {}
    for key, r in pairs(refunds) do
        if r.status == "paid" and r.payerKind == "personal" and r.payerId == c.id and not estate.refundKeys[key] then
            newKeys[#newKeys + 1] = key
        end
    end
    table.sort(newKeys)
    -- 首次收实有私产；此后只有真实私人退款新凭据才捕获新增钱包，不从receipt.amount发钱。
    if estate.capturedSources.initial and #newKeys == 0 then return end
    local gold = finite(c.personal.gold) and math.max(0, c.personal.gold) or 0
    local goods = c.personal.goods
    local grain = goods and finite(goods.grain) and math.max(0, goods.grain) or 0
    estate.remainingGold = estate.remainingGold + gold
    estate.remainingGoods.grain = (estate.remainingGoods.grain or 0) + grain
    estate.capturedSources.initial = true
    for _, key in ipairs(newKeys) do estate.refundKeys[key], estate.capturedSources[key] = true, true end
    c.personal.gold = 0
    if goods then goods.grain = 0 end
    for _, copy in ipairs(g.copies[c.id] or {}) do
        if copy.personal then
            copy.personal.gold = 0
            if copy.personal.goods then copy.personal.goods.grain = 0 end
        end
    end
end

local function transfer(gs, g, c, estate, t, stats)
    captureSource(gs, g, c, estate)
    if not estate.heirChosen then
        local chosen = choose(gs, g, c)
        estate.heirChosen, estate.heirId = true, chosen and chosen.id
    end
    local visited = {}
    local function forward(id)
        if not id or visited[id] then return nil end
        visited[id] = true
        if g.live[id] then return g.live[id] end
        local dead = g.people[id]
        if not dead or dead.alive ~= false or not finite(dead.deathMonth) then return nil end
        local nextEstate = gs.successionState.estates[deathKey(dead)]
        if not nextEstate or not nextEstate.heirChosen then return nil end
        return forward(nextEstate.heirId)
    end
    local target = forward(estate.heirId)
    if not target then estate.status = "unallocated"; return end
    -- 原承接者死亡后仅沿其血缘链，不因晚退款改挑别支或再次绑玩家。
    estate.recipientId = target.id
    estate.status = "allocated"
    Context.ensurePerson(gs, target)
    target.personal.goods = target.personal.goods or {}
    local gold, grain = estate.remainingGold, estate.remainingGoods.grain or 0
    local oldGrain = target.personal.goods.grain or 0
    if not finite(target.personal.gold + gold) or not finite(oldGrain) or not finite(oldGrain + grain) then return end
    target.personal.gold = target.personal.gold + gold
    target.personal.goods.grain = oldGrain + grain
    estate.remainingGold, estate.remainingGoods.grain = 0, 0
    estate.transferredGold = estate.transferredGold + gold
    estate.transferredGoods.grain = (estate.transferredGoods.grain or 0) + grain
    if gold > 0 or grain > 0 then
        stats.gold, stats.grain = stats.gold + gold, stats.grain + grain
        Family.record(gs, target, string.format("承接%s私人遗产：%.2f金、%.2f粮；公库与公职不继承", c.name or "先人", gold, grain), t)
    end
end

-- 只在已确认死亡时处理玩家；既有receipt绝不因读档/迟退款再次绑人。
local function bindPlayer(gs, g, t, stats)
    local actorId = gs.playerCharacterId
    local c = actorId and g.people[actorId]
    -- 单独失效/死亡副本无正式archive：只退出扮演，不伪造钱、血缘或新王绑定。
    if actorId and (not c or (c.alive == false and not finite(c.deathMonth))) then
        Context.bind(gs, nil)
        stats.bound = stats.bound + 1
        return
    end
    if not c or c.alive ~= false or not finite(c.deathMonth) then return end
    local key = deathKey(c)
    local receipts = gs.successionState.playerReceipts
    if receipts[key] then return end
    local heir = choose(gs, g, c)
    local ok = Context.bind(gs, heir and heir.id or nil)
    if ok then
        receipts[key] = { personId = c.id, deathMonth = c.deathMonth, heirId = heir and heir.id,
            month = Family.month(t), status = heir and "continued" or "spectating" }
        stats.bound = stats.bound + 1
        if gs.addMessage then gs.addMessage(heir and ((c.name or "主角") .. "亡故，由后代" .. (heir.name or "?") .. "接续人物身份")
            or ((c.name or "主角") .. "亡故，无合法活后代，转为旁观；世界继续"), "system") end
    end
end

---@param gs table
---@param t? table
---@return table
function Succ.process(gs, t)
    local stats = { deaths = 0, gold = 0, grain = 0, bound = 0 }
    if gs._successionProcessing or gs._successionYearInProgress then stats.deferred = true; return stats end
    gs._successionProcessing = true
    local s = Succ.ensure(gs)
    local g = Succ.reconcile(gs, t)
    require("systems.LeaderSystem").reconcileDeaths(gs, t)
    require("systems.CharacterSystem").processRegency(gs)
    g = Succ.reconcile(gs, t)
    local dead = {}
    for _, c in pairs(gs.familyState and gs.familyState.deceased or {}) do
        if c.id and c.alive == false and finite(c.deathMonth) then dead[#dead + 1] = c end
    end
    table.sort(dead, function(a, b) return a.deathMonth == b.deathMonth and a.id < b.id or a.deathMonth < b.deathMonth end)
    -- 全部死者合同先退真实原payer，之后才处理余额，避免同年度父子死亡退款顺序造钱。
    if #dead > 0 then
        local Prof = require("systems.ProfessionSystem")
        for _, c in ipairs(dead) do Prof.cancelPerson(gs, c.id, t, "人物亡故，未赚托管款退原付款方") end
    end
    g = Succ.reconcile(gs, t)
    -- 先预建所有死亡收据并锁定继承链，再任何资金转移；同次晚退款无需第二次process才到位。
    for _, c in ipairs(dead) do
        local key = deathKey(c)
        local estate = s.estates[key]
        if not estate then
            estate = { personId = c.id, deathMonth = c.deathMonth, transferredGold = 0,
                transferredGoods = {}, remainingGold = 0, remainingGoods = {}, capturedSources = {},
                refundKeys = {}, status = "unallocated" }
            s.estates[key] = estate
            stats.deaths = stats.deaths + 1
        end
        if not estate.heirChosen then
            local chosen = choose(gs, g, c)
            estate.heirChosen, estate.heirId = true, chosen and chosen.id
        end
    end
    for _, c in ipairs(dead) do transfer(gs, g, c, s.estates[deathKey(c)], t, stats) end
    bindPlayer(gs, g, t, stats)
    gs._successionPending = nil
    gs._successionProcessing = nil
    gs.playerFactionId = Context.controlledFactionId(gs)
    return stats
end

-- =========================================================================
-- 模组开关（2026-11-15）：人物继承**归属「人物与官制」**（模组 100007）
--
--   跟 Features.on("people")。关掉后没有继承候选、没有摄政交接；
--   月度 process 直接返回空统计。
--   ⚠️ 之前没有空代理 → 关掉人物后 MonthlyTick 仍调 process（已同时加开关）。
-- =========================================================================

---@return boolean
function Succ.isEnabled()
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
    for k, v in pairs(Succ) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 候选列表：给空表（调用方会 ipairs）
    proxy.candidates = function() return {} end
    proxy.countryCandidates = function() return {} end
    -- 指定继承人：明确失败
    proxy.prefer = function() return false, "人物模块未启用" end
    -- ⚠️ 2026-11-16 修：ensure 必须返回可写表，不能是空函数。
    --   调用方 LeaderSystem.processYear 直接写 `s.lastLeaderYear = year`，
    --   返回 nil 会崩（真机报错：LeaderSystem:257 attempt to index a nil value）。
    --   ensure 的语义是"给我一份可用的继承状态"，所以关掉时也要给一份空壳。
    proxy.ensure = function(gs)
        if type(gs) == "table" then
            gs.successionState = gs.successionState or {}
            return gs.successionState
        end
        return {}
    end
    proxy.reconcile = function() end
    proxy.process = function()
        return { succeeded = 0, regencies = 0, reconciled = 0 }
    end

    return proxy
end

if not Succ.isEnabled() then
    print("[PersonSuccession] 人物模组未启用 → 空代理模式（无继承、无摄政）")
    return makeDisabled()
end

return Succ
