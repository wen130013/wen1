-- ============================================================================
-- WandererFound.lua — 侠客据地自立（2026-10-24，侠客批 5A）
--
-- 用户口径（2026-10-24）：
--   · 名声 ≥ 15、盘缠 ≥ 50 才能建国
--   · **不能用荒地（isWasteland）** —— 要"别人国家里的地"或"无主之地"
--   · 无主之地 = 非荒地 + 非海洋 + 没有领主
--
-- 与 CoreSystem.foundNewState 的区别：
--   那个是**叛乱**建国（省从某国脱离，标记 _isRebel，平叛有奖励）。
--   侠客建国是**占据无主地**，不抢任何人的地 → 不标 _isRebel。
--   复用 foundNewState 的骨架，但建国后要额外：把侠客转成国君。
--
-- ⚠️ 侠客建国后人物要从 gs.wanderers 移进新国家的 characters 表，
--   并成为该国的 leaderId —— 否则玩家失去控制权。
-- ============================================================================

local M = {}

--- 建国门槛
M.MIN_PRESTIGE = 15
M.MIN_GOLD = 50

--- 判断某省能否被侠客占据建国
---@param gs table
---@param pid number
---@return boolean ok
---@return string msg
function M.canFoundAt(gs, pid)
    local p = gs.provinces and gs.provinces[pid]
    if not p then return false, "省份不存在" end
    if p.isOcean then return false, "海洋不能建国" end
    -- ⚠️ 用户明确：荒地不能用
    if p.isWasteland then return false, "荒地（不毛之地）不能立国" end
    local owner = p.occupiedBy or p.ownerId
    if owner then
        local f = gs.factions and gs.factions[owner]
        return false, string.format("这里属于 %s，要先打下来", tostring(f and f.name or owner))
    end
    return true, nil
end

--- 检查侠客自身够不够条件
---@param c table
---@return boolean ok
---@return string msg
function M.canFoundWith(c)
    if not c or not c.isWanderer then return false, "只有布衣之身才能据地自立" end
    if c.personal and c.personal.travel then return false, "旅途中不能立国" end
    if c.personal and c.personal.wanderJob then return false, "手头有活时不能立国" end
    local prestige = c.prestige or 0
    if prestige < M.MIN_PRESTIGE then
        return false, string.format("名声不足（需 %d，现有 %d）", M.MIN_PRESTIGE, math.floor(prestige))
    end
    local gold = (c.personal and c.personal.gold) or 0
    if gold < M.MIN_GOLD then
        return false, string.format("盘缠不足（需 %d，现有 %d）", M.MIN_GOLD, math.floor(gold))
    end
    return true, nil
end

--- 列出当前所在地能否建国（给 UI 用）
---@param gs table
---@param c table
---@return boolean ok
---@return string msg
function M.checkCurrent(gs, c)
    if not c or not c.isWanderer then return false, "不是布衣身份" end
    local pid = c.personal and c.personal.provinceId
    if not pid then return false, "不知道你在哪" end
    local okSelf, msgSelf = M.canFoundWith(c)
    if not okSelf then return false, msgSelf end
    return M.canFoundAt(gs, pid)
end

--- 据地自立
---@param gs table
---@param c table 侠客
---@param provinceId number|nil 默认当前所在地
---@return boolean ok
---@return string msg
function M.found(gs, c, provinceId)
    if not c or not c.isWanderer then return false, "不是布衣身份" end
    local pid = provinceId or (c.personal and c.personal.provinceId)
    if not pid then return false, "不知道你在哪" end

    local okSelf, msgSelf = M.canFoundWith(c)
    if not okSelf then return false, msgSelf end
    local okHere, msgHere = M.canFoundAt(gs, pid)
    if not okHere then return false, msgHere end

    -- 建国（复用既有骨架；parentId = nil → 无主地自立，不标 _isRebel）
    local Core = require("systems.CoreSystem")
    local newId = Core.foundNewState(gs, pid, nil)
    if not newId then return false, "立国失败（内部错误）" end

    local f = gs.factions[newId]
    if not f then return false, "立国失败（新势力未建立）" end

    -- 侠客建国 = 自己打下来的，不是叛乱 → 清掉 _isRebel 标记
    --   （留着的话，被别国灭掉时对方会拿到"平叛"民心奖励，不合理）
    f._isRebel = nil

    -- 新国很穷：白手起家，不是叛乱政权那种启动资金
    f.gold = math.floor(M.MIN_GOLD * 0.4)     -- 建国花掉大部分盘缠
    f.food = 30
    f.armySize = 100
    f.stability = 50

    -- 把侠客转成该国国君
    local W = require("systems.WandererSystem")
    W.remove(gs, c.id)

    c.isWanderer = nil
    c.factionId = newId
    c.isRuler = true
    c.titleFrom = "布衣"
    c.prestige = 0            -- 名声清零（立国是一次性消费）
    c.loyalty = 100
    c.personal.gold = 0       -- 盘缠花光
    c.personal.travel = nil
    c.personal.wanderJob = nil

    f.characters = f.characters or {}
    f.characters[#f.characters + 1] = c
    f.leaderId = c.id

    local CS = require("systems.CharacterSystem")
    CS._index(gs, c)

    -- 玩家控制权移交
    local Context = require("core.PlayerContext")
    if gs.playerCharacterId == c.id then
        gs.playerFactionId = newId
        gs.viewFactionId = newId
        gs.isWandererRun = nil
        Context.sync(gs)
    end

    if gs.addMessage then
        gs.addMessage(string.format("%s 于 %s 据地立国，号「%s」！",
            tostring(c.name), tostring(gs.provinces[pid].name or pid), tostring(f.name)),
            "system", true)
    end
    print(string.format("[Found] %s 于省%s 立国 %s（id=%s）",
        tostring(c.name), tostring(pid), tostring(f.name), tostring(newId)))

    return true, string.format("你在 %s 立国，国号「%s」。从此不再是布衣。",
        tostring(gs.provinces[pid].name or pid), tostring(f.name))
end

-- ============================================================================
-- 模组开关（2026-11-15）：侠客立国归属「人物与官制」（模组 100007）
--
--   没有人物就没有侠客，也就没有侠客立国。关掉后模块整体返回空代理：
--   动作明确失败、查询返回中性值，不再空转。
-- ============================================================================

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

    -- 查询/动作：一律拒绝（没有侠客可立国）
    local refuse = function() return false, "人物模块未启用（侠客立国已关闭）" end
    proxy.canFoundAt = refuse
    proxy.canFoundWith = refuse
    proxy.checkCurrent = refuse
    proxy.found = refuse

    return proxy
end

if not M.isEnabled() then
    print("[WandererFound] 人物模组未启用 → 空代理模式（无侠客立国）")
    return makeDisabled()
end

return M
