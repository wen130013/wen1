-- 侠客5C：打了就跑的小型劫掠，不进入国家军令、战争或占领系统。
-- 数值是本项目首测参数；复用兵种数据，不照搬正规会战的每日士气公式。
local Units = require("data.Units")
local Host = require("systems.WandererHost")
local Trade = require("systems.WandererTrade")
local Time = require("core.TimeSystem")
local M = {}

M.MIN_MEN = 50
M.PERSON_COOLDOWN_DAYS = 7
M.PROVINCE_COOLDOWN_DAYS = 90
M.LOOT_MULT = 2
M.PRESTIGE_GAIN = 3
M.GOLD_LOSS_RATIO = 0.25

---@param value any
---@param fallback number|nil
---@return number
local function finite(value, fallback)
    if type(value) ~= "number" or value ~= value or math.abs(value) == math.huge then
        return fallback or 0
    end
    return value
end

--- 游戏日序允许负值；nil 表示从未发动，不能用0代替缺记录。
---@return number
function M.nowDay()
    local st = Time.getState()
    return st.year * 360 + (st.month - 1) * 30 + st.day
end

---@param lastDay number|nil
---@param duration number
---@return number
function M.remainingDays(lastDay, duration)
    if type(lastDay) ~= "number" or lastDay ~= lastDay or math.abs(lastDay) == math.huge then return 0 end
    return math.max(0, math.ceil(duration - (M.nowDay() - lastDay)))
end

---@param faction table|nil
---@param charId number|nil
---@return boolean
function M.isWanted(faction, charId)
    local wanted = faction and faction.wantedWanderers
    return wanted ~= nil and charId ~= nil
        and (wanted[charId] == true or wanted[tostring(charId)] == true)
end

--- 对双方使用同一标尺：人数/兵种尺寸 × damage与toughness的几何平均。
---@param detail table<string, number>
---@param morale number|nil
---@return number
function M.powerOf(detail, morale)
    local power = 0
    for _, def in ipairs(Units.defs) do
        local men = math.max(0, finite(detail[def.id]))
        power = power + men / def.size * math.sqrt(def.damage * def.toughness)
    end
    return power * math.max(0, math.min(100, finite(morale, 80))) / 100
end

---@param attack number
---@param defense number
---@return number
function M.winChance(attack, defense)
    if attack <= 0 then return 0 end
    if defense <= 0 then return 1 end
    -- 比值形式避免大数平方溢出；仍等价于 A²/(A²+D²)。
    local ratio = defense / attack
    return 1 / (1 + ratio * ratio)
end

--- 独立纯结算：同一战前快照推导双方伤亡，不读写世界。
---@param attMen number
---@param defMen number
---@param attack number
---@param defense number
---@param roll number
---@param lossRoll number
---@return table
function M.resolve(attMen, defMen, attack, defense, roll, lossRoll)
    local chance = M.winChance(attack, defense)
    local won = attMen > 0 and attack > 0 and (defMen == 0 or roll < chance)
    local t = math.max(0, math.min(1, lossRoll))
    local attRatio = won and (0.10 + 0.15 * t) or (0.60 + 0.20 * t)
    local defRatio = won and (0.30 + 0.30 * t) or (0.05 + 0.10 * t)
    local attLoss = defMen == 0 and won and 0 or math.min(attMen, math.ceil(attMen * attRatio))
    local defLoss = math.min(defMen, math.ceil(defMen * defRatio))
    return { won = won, chance = chance, attLoss = attLoss, defLoss = defLoss,
        attRemaining = attMen - attLoss, defRemaining = defMen - defLoss }
end

--- 随机源独立导出供隔离专项替换；预估绝不调用随机源。
---@return number
function M.roll()
    return math.random()
end

--- 有效驻军只用于展示；交战省不许把battle.def复制出来再打一仗。
---@param gs table
---@param p table|nil
---@return number
function M.garrisonOf(gs, p)
    if not p then return 0 end
    local b = gs.battles and gs.battles[p.id]
    local count = b and b.def and b.def.size or p.garrison
    return math.max(0, math.floor(finite(count)))
end

--- 只读预估，与实际发动共用资格检查。
---@param gs table
---@param c table|nil
---@param targetPid number|nil
---@return table
function M.preview(gs, c, targetPid)
    local personal = c and c.personal or {}
    local pid = targetPid or personal.provinceId
    local p = gs.provinces and gs.provinces[pid]
    local fid = p and (p.occupiedBy or p.ownerId)
    local f = fid and gs.factions and gs.factions[fid]
    local men = Host.totalOf(c)
    local defenders = M.garrisonOf(gs, p)
    local battle = p and gs.battles and gs.battles[p.id]
    local attPower = M.powerOf(Host.detailOf(c), personal.hostMorale)
    local defDetail = p and Units.detailOf(p, f, defenders) or {}
    local defPower = M.powerOf(defDetail, p and p.morale or 100)
    if p and f and not battle then
        defPower = defPower * require("systems.BuildingSystem").defenseMultiplier(gs, p.id)
    end
    local personWait = M.remainingDays(personal.raidLastDay, M.PERSON_COOLDOWN_DAYS)
    local provinceWait = M.remainingDays(p and p.raidLastDay, M.PROVINCE_COOLDOWN_DAYS)
    local room = math.max(0, Trade.capacityOf(c) - Trade.loadOf(c))
    local gold = f and math.min(math.max(0, finite(f.gold)),
        math.max(0, finite(p and p.baseGold)) * M.LOOT_MULT) or 0
    local food = f and math.floor(math.min(math.max(0, finite(f.food)),
        math.max(0, finite(p and p.baseFood)) * M.LOOT_MULT, room)) or 0
    local reason = ""
    local actual = c and require("systems.WandererSystem").get(gs, c.id)
    if not c or not c.isWanderer or c.alive == false or actual ~= c then
        reason = "当前人物不是本局存活侠客"
    elseif pid ~= personal.provinceId then reason = "必须站在目标省，不能远程劫掠"
    elseif not p or p.isOcean or p.isWasteland then reason = "这里不是可劫掠的陆地"
    elseif not f or f.alive == false then reason = "此地无有效领主"
    elseif personal.travel then reason = "旅途中不能劫掠"
    elseif personal.wanderJob then reason = "先结束手头营生，不能一边受雇一边劫掠"
    elseif men < M.MIN_MEN then reason = string.format("至少需要%d人部曲（现有%d人）", M.MIN_MEN, men)
    elseif battle then reason = "本省正在正规交战，不能重复使用参战守军"
    elseif attPower <= 0 then reason = "部曲士气全无，无法发动劫掠"
    elseif personWait > 0 then reason = string.format("部曲尚需休整%d天", personWait)
    elseif provinceWait > 0 then reason = string.format("本省刚被劫掠，尚需恢复%d天", provinceWait)
    end
    return { canRaid = reason == "", reason = reason, provinceId = pid, factionId = fid,
        factionName = f and f.name or "无主", men = men, garrison = defenders,
        attackPower = attPower, defensePower = defPower, chance = M.winChance(attPower, defPower),
        gold = gold, food = food, personWait = personWait, provinceWait = provinceWait,
        wanted = M.isWanted(f, c and c.id), inBattle = battle ~= nil }
end

--- 校验→独立小结算→一次性落账；返回ok表示确实发动，不代表获胜。
---@param gs table
---@param c table|nil
---@param targetPid number|nil
---@return boolean ok
---@return string msg
---@return table|nil report
function M.raid(gs, c, targetPid)
    local view = M.preview(gs, c, targetPid)
    if not view.canRaid or not c then return false, view.reason end
    local p = gs.provinces[view.provinceId]
    local f = gs.factions[view.factionId]
    local personal = c.personal
    local result = M.resolve(view.men, view.garrison, view.attackPower, view.defensePower, M.roll(), M.roll())
    local day = M.nowDay()
    local goldLost = result.won and 0 or math.max(0, finite(personal.gold)) * M.GOLD_LOSS_RATIO
    local gold = result.won and view.gold or 0
    -- 抢粮容量按战损后残兵计算；已有超载货物不静默删除，也不能继续加货。
    local room = math.max(0, 20 + math.floor(result.attRemaining / 10) - Trade.loadOf(c))
    local food = result.won and math.min(view.food, room) or 0
    local report = { day = day, provinceId = p.id, factionId = f.id,
        won = result.won, chance = result.chance, attBefore = view.men, defBefore = view.garrison,
        attLoss = result.attLoss, defLoss = result.defLoss,
        gold = gold, food = food, goldLost = goldLost }

    -- 私人战损和国家战损是两个账户；只扣当地守军，不让其他军令替它受损。
    Host.applyLoss(c, result.attLoss)
    p.garrison = result.defRemaining
    require("systems.MilitaryLedger").reconcile(gs, f)
    personal.hostMorale = math.max(0, finite(personal.hostMorale, 80) - (result.won and 10 or 25))
    personal.gold = math.max(0, finite(personal.gold)) - goldLost + gold
    f.wantedWanderers = f.wantedWanderers or {}
    f.wantedWanderers[c.id] = true
    personal.raidLastDay = day
    personal.raidLastReport = report
    if result.won then
        f.gold = math.max(0, finite(f.gold)) - gold
        f.food = math.max(0, finite(f.food)) - food
        Trade.addLoot(c, "food", food, p.id)
        p.raidLastDay = day
        local Order = require("systems.ProvinceOrderSystem")
        Order.adjust(gs, p.id, "order", -20)
        Order.adjust(gs, p.id, "mood", -15)
        require("systems.WandererService").addPrestige(c, M.PRESTIGE_GAIN)
    end
    local msg = result.won
        and string.format("劫掠得手：%.1f金、%d粮；部曲损失%d人，守军损失%d人。已遭%s通缉。",
            gold, food, result.attLoss, result.defLoss, tostring(f.name))
        or string.format("劫掠败退：部曲损失%d人、盘缠损失%.1f金；守军损失%d人。已遭%s通缉。",
            result.attLoss, goldLost, result.defLoss, tostring(f.name))
    print(string.format("[Raid] char=%s pid=%s A=%.2f D=%.2f chance=%.4f won=%s loss=%d/%d loot=%.1f/%d",
        tostring(c.id), tostring(p.id), view.attackPower, view.defensePower, result.chance,
        tostring(result.won), result.attLoss, result.defLoss, gold, food))
    if gs.addMessage then gs.addMessage(tostring(c.name) .. "：" .. msg, "war", true) end
    return true, msg, report
end

-- ============================================================================
-- 模组开关（2026-11-15）：侠客劫掠归属「人物与官制」（模组 100007）
--
--   没有人物就没有侠客，也就没有侠客劫掠。关掉后模块整体返回空代理：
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
    proxy.nowDay = function() return 0 end
    proxy.remainingDays = function() return 0 end
    proxy.isWanted = function() return false end
    proxy.powerOf = function() return 0 end
    proxy.winChance = function() return 0 end
    proxy.roll = function() return 0 end
    proxy.garrisonOf = function() return 0 end
    proxy.resolve = function()
        return { won = false, chance = 0, attLoss = 0, defLoss = 0,
            attRemaining = 0, defRemaining = 0 }
    end
    proxy.preview = function(gs, c, targetPid)
        return { canRaid = false, reason = "人物模块未启用（侠客劫掠已关闭）",
            provinceId = targetPid or (c and c.personal and c.personal.provinceId),
            factionId = nil, factionName = "无主", men = 0, garrison = 0,
            attackPower = 0, defensePower = 0, chance = 0, gold = 0, food = 0,
            personWait = 0, provinceWait = 0, wanted = false, inBattle = false }
    end
    -- 动作：明确失败
    proxy.raid = function() return false, "人物模块未启用（侠客劫掠已关闭）" end

    return proxy
end

if not M.isEnabled() then
    print("[WandererRaid] 人物模组未启用 → 空代理模式（无侠客劫掠）")
    return makeDisabled()
end

return M
