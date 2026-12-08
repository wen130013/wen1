-- 玩家扮演身份与查看国家分离；本模块只读/维护身份，不依赖UI或国家AI。
local PlayerContext = {}
local MonthWork = require("core.MonthWork")
local StartPreparation = require("core.StartPreparation")
-- 仅运行时的身份代号，不进存档；A→B→A 也必须使旧的个人行动确认失效。
---@type table<table, number>
local bindingEpochs = setmetatable({}, { __mode = "k" })

--- 人物模块是否启用（模组 100007）。
---   ⚠️ 关闭时"玩家 = 国家"，没有具体人物：
---     · playerCharacterId 恒为 nil，但 playerFactionId 仍然有效
---     · 所有 requireAction 一律放行（没有官员可查，不能卡住玩家）
---   这是"无人物模式"的地基，改动集中在本文件，46 个调用方不用改。
---@type boolean|nil
--- ⚠️ 不缓存：PlayerContext 可能在 ModManager 初始化之前就被 require，
---   那时读到的启用状态是错的。每次现读，代价只是一次 pcall + 表查。
---@return boolean
local function peopleOn()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then return true end
    return Features.on("people") == true
end
PlayerContext._peopleOn = peopleOn

--- 重读模块开关（切换模组后调用）。
function PlayerContext.resetFeatureCache() peopleOnCache = nil end

---@param gs table
---@return number
function PlayerContext.getBindingEpoch(gs)
    return bindingEpochs[gs] or 0
end

local function renewBinding(gs)
    bindingEpochs[gs] = PlayerContext.getBindingEpoch(gs) + 1
end

--- 只从当前世界人物表查找，不把旧索引中的同ID人物当成新世界角色。
---   2026-10-24 侠客：人物不一定属于任何国家 —— 无国籍者存在 gs.wanderers 里。
---   两处都要查，否则玩家扮演侠客时 find() 返回 nil，整个权限系统崩。
---@param gs table
---@param id number|nil
---@return table|nil
function PlayerContext.find(gs, id)
    if not gs or not id then return nil end
    -- 快路径：CharacterSystem 维护的全局 id 索引（含死者，故须排除 alive==false）。
    --   原实现每国每表线性扫描，月结里每月调用 700+ 次，单次约 20μs。
    --   索引未建/未收录时回退到原来的线性扫描（语义完全一致）。
    local idx = gs._charIndex
    if idx then
        local hit = idx[id]
        -- 索引保留死者；命中死者说明此人已不在任何活人表里，但仍须走原路径
        --   确认 gs.wanderers 等处没有同 id 的活人 —— 所以只在命中活人时短路。
        if hit and hit.alive ~= false then return hit end
    end
    for _, f in pairs(gs.factions or {}) do
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(list) do
                if c.id == id then return c end
            end
        end
    end
    -- 侠客（无国籍人物）
    for _, c in ipairs(gs.wanderers or {}) do
        if c.id == id then return c end
    end
    return nil
end

--- 所有人使用相同个人状态；默认资产不从国库复制，也不在初始化时扣国库。
---@param gs table
---@param c table
function PlayerContext.ensurePerson(gs, c)
    c.personal = c.personal or {}
    local p = c.personal
    if p.gold == nil then p.gold = 0 end
    p.history = p.history or {}
    if p.provinceId == nil then
        local f = gs.factions and gs.factions[c.factionId]
        if f and f.capitalId and gs.provinces and gs.provinces[f.capitalId] then
            p.provinceId = f.capitalId
        end
    end
end

--- 把人物搬到某个省（2026-10-22 人物移动）
---   用途：任命地方官 → 人就到任所；解职 → 回都城。
---   ⚠️ 只改 personal.provinceId，不动 personal.gold（搬家不花钱）。
---@param gs table
---@param c table|nil 人物
---@param provinceId number|nil 目标省（nil 或无效应视为"回都城"）
---@return boolean moved
function PlayerContext.relocate(gs, c, provinceId)
    if not c then return false end
    PlayerContext.ensurePerson(gs, c)
    local p = c.personal
    local target = provinceId
    -- 目标省无效 → 回本国都城
    if not target or not (gs.provinces and gs.provinces[target]) then
        local f = gs.factions and gs.factions[c.factionId]
        target = f and f.capitalId
    end
    if not target then return false end
    if p.provinceId == target then return false end
    local previous = p.provinceId
    p.provinceId = target
    -- 所在地变化会影响两省的“同地”判定；只失效这两省。
    -- ⚠️ 所在地本身不进入收入公式，这里保守失效是因为县令加成依赖在位者。
    local Economy = require("systems.EconomySystem")
    Economy.dropProvince(gs, previous)
    Economy.dropProvince(gs, target)
    return true
end

--- 取人物当前所在地（省 id）
---@param gs table
---@param c table|nil
---@return number|nil
function PlayerContext.locationOf(gs, c)
    if not c then return nil end
    PlayerContext.ensurePerson(gs, c)
    return c.personal and c.personal.provinceId
end

--- 取人物当前所在地的省名
---@param gs table
---@param c table|nil
---@return string
function PlayerContext.locationNameOf(gs, c)
    local pid = PlayerContext.locationOf(gs, c)
    if not pid then return "—" end
    local prov = gs.provinces and gs.provinces[pid]
    local Provinces = require("data.Provinces")
    local stat = Provinces and Provinces.byId and Provinces.byId[pid]
    return (prov and prov.name) or (stat and stat.name) or ("省" .. tostring(pid))
end

--- 新局显式绑定国君；旧档只迁移一次，失效/死亡人物不能自动变成下一位国君。
---@param gs table
function PlayerContext.restore(gs)
    -- 无人物模式：开局准备阶段就要把"玩家=国家"钉住。
    --   ⚠️ 不能受 canMutate 限制 —— 准备阶段正是这个字段最容易被清零的时候。
    if not peopleOn() then
        if gs.playerFactionIdDirect == nil then gs.playerFactionIdDirect = gs.playerFactionId end
        if gs.playerFactionIdDirect == nil then gs.playerFactionIdDirect = gs.viewFactionId end
        gs.playerFactionId = gs.playerFactionIdDirect
        gs.playerCharacterId = nil
        gs.playerCharacterRecord = nil
        gs.allyViewFactionId = gs.viewFactionId
        gs.playerContextVersion = gs.playerContextVersion or 1
        return true
    end
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    renewBinding(gs)
    for _, f in pairs(gs.factions or {}) do
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(list) do
                if c.id == f.leaderId and c.age == nil and f.leader and type(f.leader.age) == "number" then c.age = f.leader.age end
                PlayerContext.ensurePerson(gs, c)
            end
        end
    end
    if gs.playerContextVersion == nil then
        local f = gs.playerFactionId and gs.factions[gs.playerFactionId]
        gs.playerCharacterId = f and f.leaderId or nil
        gs.viewFactionId = gs.playerFactionId
        gs.playerContextVersion = 1
    end
    -- 无人物模式：把"当前控制的国家"固化成 playerFactionIdDirect，
    --   后面 controlledFactionId 直接返回它（不再通过人物推导）。
    if not peopleOn() then
        -- ⚠️ 顺序很重要：必须先固化再读，且如果 playerFactionId 被清空过，
        --   这里要把 playerFactionIdDirect 补回来（读档/重开都会走到）。
        if gs.playerFactionIdDirect == nil then gs.playerFactionIdDirect = gs.playerFactionId end
        if gs.playerFactionIdDirect == nil then gs.playerFactionIdDirect = gs.viewFactionId end
        gs.playerCharacterRecord = nil
        gs.playerCharacterId = nil
        gs.allyViewFactionId = gs.viewFactionId
        gs.playerFactionId = gs.playerFactionIdDirect
        gs.playerContextVersion = gs.playerContextVersion or 1
        return
    end
    local c = PlayerContext.find(gs, gs.playerCharacterId)
    gs.playerCharacterRecord = c or gs.playerCharacterRecord
    gs.allyViewFactionId = gs.viewFactionId
    -- 兼容字段只代表实际国政控制，不以所属国或查看国阻止国家AI。
    gs.playerFactionId = PlayerContext.controlledFactionId(gs)
end

---@param gs table
---@param charId number|nil nil为旁观
---@return boolean
---@return string|nil
function PlayerContext.bind(gs, charId)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false, "月结进行中，暂不能切换人物" end
    if charId == nil then
        renewBinding(gs)
        gs.playerCharacterId, gs.playerFactionId, gs.playerCharacterRecord = nil, nil, nil
        gs.playerContextVersion = 1
        print("[PlayerContext] 已转旁观；世界与查看国家保留")
        return true, nil
    end
    local c = PlayerContext.find(gs, charId)
    if not c or c.alive == false then return false, "人物不存在或已亡故" end
    renewBinding(gs)
    PlayerContext.ensurePerson(gs, c)
    gs.playerCharacterId, gs.playerCharacterRecord = c.id, c
    gs.playerFactionId = PlayerContext.controlledFactionId(gs)
    gs.viewFactionId, gs.allyViewFactionId, gs.playerContextVersion = c.factionId, c.factionId, 1
    print(string.format("[PlayerContext] 扮演 %s（人物%s，所属%s）", c.name or "?", tostring(c.id), tostring(c.factionId)))
    return true, nil
end

---@param gs table
---@param factionId number|nil
---@return boolean
---@return string|nil
function PlayerContext.view(gs, factionId)
    if factionId ~= nil and not (gs.factions and gs.factions[factionId]) then
        return false, "国家不存在"
    end
    gs.viewFactionId = factionId
    gs.allyViewFactionId = factionId
    return true, nil
end

--- 同步兼容控制字段，死亡/离任立即交还国家AI；不重绑主角、不重新扫描全员状态。
---@param gs table
function PlayerContext.sync(gs)
    -- 无人物模式：没有主角可死亡/继承，每次 sync 都把"玩家=国家"重新钉回去。
    --   ⚠️ 放在 canMutate 之前 —— 开局准备阶段也允许写这个"只读推导"字段，
    --      否则准备期间 playerFactionId 被清零后就再也补不回来。
    if not peopleOn() then
        if gs.playerFactionIdDirect == nil then gs.playerFactionIdDirect = gs.viewFactionId end
        gs.playerFactionId = gs.playerFactionIdDirect
        gs.playerCharacterId = nil
        gs.playerCharacterRecord = nil
        return
    end
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return end
    if gs.playerContextVersion ~= nil then
        gs.playerFactionId = PlayerContext.controlledFactionId(gs)
        local id = gs.playerCharacterId
        local current = id and PlayerContext.find(gs, id)
        local archived = id and gs.familyState and gs.familyState.deceased
            and gs.familyState.deceased[string.format("%.0f", id)]
        if id and (not current or current.alive == false) and not (archived and archived.alive == false and archived.deathMonth ~= nil) then
            PlayerContext.bind(gs, nil)
        end
    end
    -- 每帧只查当前主角死亡/显式pending，年度事务内绝不提前接续或分遗产。
    local dead = gs.playerCharacterId and gs.familyState and gs.familyState.deceased
        and gs.familyState.deceased[string.format("%.0f", gs.playerCharacterId)]
    if not gs._successionYearInProgress and not gs._successionProcessing
        and (gs._successionPending or (dead and dead.alive == false and dead.deathMonth ~= nil
            and not (gs.successionState and gs.successionState.playerReceipts
                and gs.successionState.playerReceipts[string.format("%.0f:%.0f", dead.id, dead.deathMonth)]))) then
        require("systems.PersonSuccession").process(gs)
    end
end

---@param gs table
---@return table|nil
function PlayerContext.getPerson(gs)
    local current = PlayerContext.find(gs, gs.playerCharacterId)
    if current then return current end
    local record = gs.playerCharacterRecord
    if record and record.id == gs.playerCharacterId then return record end
    return nil
end

--- 真实国政代理：成年在位国君，或幼主当前有效的同国摄政。政治成年为16，家庭成年仍为18。
---@param gs table
---@param factionId number|nil
---@return table|nil
function PlayerContext.actualGovernor(gs, factionId)
    local f = factionId and gs.factions and gs.factions[factionId]
    if not f or f.alive == false then return nil end
    local ruler = PlayerContext.find(gs, f.leaderId)
    if not ruler or ruler.alive == false or ruler.factionId ~= f.id then return nil end
    if type(ruler.age) ~= "number" or ruler.age ~= ruler.age or ruler.age == math.huge or ruler.age == -math.huge then return nil end
    if ruler.age >= 16 and not ruler.training_ then return ruler end
    if ruler.age >= 16 then return nil end
    local regent = PlayerContext.find(gs, f.regentId)
    if regent and regent.alive ~= false and regent.factionId == f.id and regent.id ~= ruler.id
        and type(regent.age) == "number" and regent.age == regent.age
        and regent.age > -math.huge and regent.age < math.huge
        and regent.age >= 16 and not regent.training_ then return regent end
    return nil
end

---@param gs table
---@param c table|nil
---@param factionId? number
---@return boolean
function PlayerContext.isGovernor(gs, c, factionId)
    if not c then return false end
    local fid = factionId or c.factionId
    local f = fid and gs.factions and gs.factions[fid]
    -- 真实代理只能是当前国君或摄政；普通人物无需每次全世界找国君。
    -- 这里只排除不可能者，候选仍按实时对象/年龄/存活/历练完整复验。
    if not f or (c.id ~= f.leaderId and c.id ~= f.regentId) then return false end
    return PlayerContext.actualGovernor(gs, fid) == c
end

--- 国政控制按真实代理，不以君主/摄政标签、所属国或备份记录授予全国权。
---@param gs table
---@return number|nil
function PlayerContext.controlledFactionId(gs)
    -- 无人物模式：玩家直接就是"所选国家"，不需要通过人物推导。
    if not peopleOn() then return gs.playerFactionIdDirect end
    local c = PlayerContext.find(gs, gs.playerCharacterId)
    if not c or not PlayerContext.isGovernor(gs, c) then return nil end
    return c.factionId
end

--- 玩家命令边界。国家AI调用原系统API，不经过此边界；未来身份AI共用canAct规则。
--- 本批不猜测地方官/军团授权，尚无授权的国政命令拒绝执行。
---@param gs table
---@param action string
---@param factionId number|nil
---@return boolean
---@return string|nil
function PlayerContext.canAct(gs, action, factionId)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false, "月结进行中，暂不能提交命令" end
    -- 无人物模式：玩家就是国家本身，没有官员可查 —— 只要目标国家是自己就放行。
    if not peopleOn() then
        local fid = gs.playerFactionIdDirect
        if fid and (factionId == nil or fid == factionId) then return true, nil end
        return false, "当前没有该国的" .. action .. "授权"
    end
    local c = PlayerContext.getPerson(gs)
    if not c then return false, "当前为旁观，不能执行人物命令" end
    if c.alive == false then return false, "当前人物已亡故，不能执行命令" end
    local fid = PlayerContext.controlledFactionId(gs)
    if fid and fid == factionId then return true, nil end
    return false, "当前人物没有该国的" .. action .. "授权"
end

---@param gs table
---@param action string
---@param factionId number|nil
---@return boolean
function PlayerContext.requireAction(gs, action, factionId)
    local ok, reason = PlayerContext.canAct(gs, action, factionId)
    if not ok then
        print("[PlayerContext] 拒绝 " .. action .. "：" .. tostring(reason))
        if gs.addMessage then gs.addMessage(reason, "warning") end
    end
    return ok
end

return PlayerContext
