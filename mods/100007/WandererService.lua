-- ============================================================================
-- WandererService.lua — 投靠仕进（2026-10-24，侠客批 4 · 功能 C）
--
-- 用户要求：侠客要能从布衣一路走到卿相。
--
-- 设计：投靠的主动权在**侠客这边**（不是国君花钱招人）。
--   条件（照 CK3 的"求仕"门槛，数值自定）：
--     ① 名声 ≥ BASE_MIN_PRESTIGE
--     ② 目标国有**空缺官职**
--   名声靠接活积累（巡查/护送完工加名声，见 WandererWork）。
--
-- ⚠️ 本文件不做"投靠后怎么升官"—— 那走现有的考课/升迁链
--   （AssessmentSystem + CommanderySystem），不另造一套。
-- ============================================================================

local M = {}

--- 投靠的基础名声门槛
M.BASE_MIN_PRESTIGE = 10

--- 每缺一个空缺席位，门槛再加多少名声
M.PRESTIGE_PER_MISSING_SLOT = 3

--- 取某国当前空缺的中央官职数量
---@param gs table
---@param factionId number
---@return number vacancies
function M.vacanciesOf(gs, factionId)
    local CS = require("systems.CharacterSystem")
    local n = 0
    for _, post in ipairs(CS.POSTS or {}) do
        if not CS.getHolder(gs, factionId, post.id) then n = n + 1 end
    end
    return n
end

--- 投靠某国需要多少名声
---   空缺越少，门槛越高（人家不缺人，你得更有名）。
---@param gs table
---@param factionId number
---@return number need
function M.prestigeNeeded(gs, factionId)
    local vac = M.vacanciesOf(gs, factionId)
    if vac <= 0 then return math.huge end
    -- 空缺 1 个 → 基础门槛；空缺越多越容易
    local extra = math.max(0, 3 - vac) * M.PRESTIGE_PER_MISSING_SLOT
    return M.BASE_MIN_PRESTIGE + extra
end

--- 列出侠客可以投靠的国家
---@param gs table
---@param c table 侠客
---@return table[] opts { factionId, name, vacancies, need, canJoin }
function M.availableFactions(gs, c)
    local result = {}
    if not c or not c.isWanderer then return result end
    local myPrestige = c.prestige or 0

    for fid, f in pairs(gs.factions or {}) do
        if f.alive ~= false then
            local vac = M.vacanciesOf(gs, fid)
            local need = M.prestigeNeeded(gs, fid)
            local wanted = f.wantedWanderers and
                (f.wantedWanderers[c.id] == true or f.wantedWanderers[tostring(c.id)] == true)
            result[#result + 1] = {
                factionId = fid,
                name = f.name or "未知",
                vacancies = vac,
                need = need,
                wanted = wanted == true,
                canJoin = not wanted and vac > 0 and myPrestige >= need,
            }
        end
    end

    -- 能投的排前面；再按空缺多、门槛低排
    table.sort(result, function(a, b)
        if a.canJoin ~= b.canJoin then return a.canJoin end
        if a.vacancies ~= b.vacancies then return a.vacancies > b.vacancies end
        return a.name < b.name
    end)
    return result
end

--- 投靠某国
---@param gs table
---@param c table 侠客
---@param factionId number
---@return boolean ok
---@return string msg
function M.join(gs, c, factionId)
    if not c or not c.isWanderer then return false, "不是侠客身份" end
    local f = gs.factions and gs.factions[factionId]
    if not f or f.alive == false then return false, "势力不存在或已灭亡" end
    if f.wantedWanderers and
        (f.wantedWanderers[c.id] == true or f.wantedWanderers[tostring(c.id)] == true) then
        return false, "该国正通缉你，普通投靠不能替代赦免招安"
    end

    local vac = M.vacanciesOf(gs, factionId)
    if vac <= 0 then return false, string.format("%s 没有空缺官职", tostring(f.name)) end

    local need = M.prestigeNeeded(gs, factionId)
    local myPrestige = c.prestige or 0
    if myPrestige < need then
        return false, string.format("名声不足（需 %d，现有 %d）",
            math.floor(need), math.floor(myPrestige))
    end

    local W = require("systems.WandererSystem")
    local ok, msg = W.joinFaction(gs, c.id, factionId)
    if not ok then return false, msg end

    -- 玩家扮演的是此人 → 立刻把国政控制权交给他（如果他当上了国君；通常不会）
    local Context = require("core.PlayerContext")
    if gs.playerCharacterId == c.id then
        Context.sync(gs)
    end

    -- 名声清零（投靠是一次性消费，避免反复横跳）
    c.prestige = 0

    return true, string.format("你已投效 %s，从此不再是布衣。", tostring(f.name))
end

--- 名声（侠客专属字段，普通人物没有）
---@param c table
---@return number
function M.getPrestige(c)
    return (c and c.prestige) or 0
end

--- 增加名声（夹在 0~100）
---@param c table
---@param delta number
function M.addPrestige(c, delta)
    if not c then return end
    c.prestige = math.max(0, math.min(100, (c.prestige or 0) + delta))
end

-- ============================================================================
-- 模组开关（2026-11-15）：侠客投靠归属「人物与官制」（模组 100007）
--
--   没有人物就没有侠客，也就没有侠客投靠。关掉后模块整体返回空代理：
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

    -- 数值/查询
    proxy.vacanciesOf = function() return 0 end
    proxy.prestigeNeeded = function() return math.huge end   -- 同"无空缺"
    proxy.availableFactions = function() return {} end
    proxy.getPrestige = function() return 0 end
    proxy.addPrestige = function() end
    -- 动作：明确失败
    proxy.join = function() return false, "人物模块未启用（侠客投靠已关闭）" end

    return proxy
end

if not M.isEnabled() then
    print("[WandererService] 人物模组未启用 → 空代理模式（无侠客投靠）")
    return makeDisabled()
end

return M
