-- ============================================================================
-- WandererWork.lua — 侠客接活（2026-10-24，侠客批 3 · 功能 B）
--
-- 用户要求：侠客要能靠接任务赚钱。
--
-- 为什么不直接复用 FamilyActions：
--   那套的"劳务"必须**有雇主**（同省有已授权雇佣预算，工资从雇主托管里扣）。
--   侠客没有雇主、没有国家 —— 他的活是"江湖营生"，钱从本地经济里出，
--   不占任何国家的公库。
--
-- 三种活（照古代游侠的实际营生）：
--   护送   —— 短期高报酬，看军事属性。3 个月，约 6 金
--   授业   —— 靠学识吃饭，稳定。3 个月，看学识
--   巡查   —— 帮地方维持治安，看谋略；做完给本地治安 +（对社会有正作用）
--
-- 与 FamilyActions 的关系：**平行系统**，互不干扰。
--   侠客的活存 c.personal.wanderJob，走本模块自己的月结。
-- ============================================================================

local M = {}

---@class WanderJob
---@field kind string "escort" | "teach" | "patrol"
---@field months number 总月数
---@field progress number 已完成月数
---@field wage number 每月报酬
---@field provinceId number 在哪干的

--- 活计定义
---   attr：决定报酬的属性；base：基础月薪；months：工期；prestige：完工加多少名声
M.JOBS = {
    escort = { name = "护送", attr = "military",  base = 2.0, months = 3, prestige = 4,
               desc = "替商队押镖，看军事" },
    teach  = { name = "授业", attr = "learning",  base = 1.8, months = 3, prestige = 3,
               desc = "给乡里子弟开蒙，看学识" },
    patrol = { name = "巡查", attr = "intrigue",  base = 1.6, months = 3, prestige = 5,
               desc = "替地方缉盗安民，看谋略；完成后当地治安上升" },
}

--- 属性基准（3 = 普通，每高 1 点 +25%）
M.ATTR_BASE = 3
M.ATTR_PER_POINT = 0.25

--- 计算某活计的月薪
---@param c table 侠客
---@param kind string
---@return number wage
function M.wageOf(c, kind)
    local def = M.JOBS[kind]
    if not def then return 0 end
    local v = (c and c[def.attr]) or M.ATTR_BASE
    local mult = 1 + (v - M.ATTR_BASE) * M.ATTR_PER_POINT
    if mult < 0.4 then mult = 0.4 end
    return math.max(0.5, def.base * mult)
end

--- 当前所在地是否允许接活
---   要求：在有主的陆地省（荒郊野岭没人雇你）
---@param gs table
---@param c table
---@return boolean ok
---@return string msg
---@return number|nil ownerFid
function M.canWorkHere(gs, c)
    local pid = c and c.personal and c.personal.provinceId
    if not pid then return false, "不知道你在哪" end
    local p = gs.provinces and gs.provinces[pid]
    if not p then return false, "所在地无效" end
    if p.isOcean then return false, "海上没有活计" end
    local owner = p.occupiedBy or p.ownerId
    if not owner then return false, "这里是无人管辖的荒野，没有活计可接" end
    if c.personal.wanderJob then return false, "你手头还有活没干完" end
    if c.personal.travel then return false, "旅途中不能接活" end
    return true, nil, owner
end

--- 接活
---@param gs table
---@param c table
---@param kind string
---@return boolean ok
---@return string msg
function M.startJob(gs, c, kind)
    local def = M.JOBS[kind]
    if not def then return false, "没有这种活" end
    local ok, reason = M.canWorkHere(gs, c)
    if not ok then return false, reason end

    local wage = M.wageOf(c, kind)
    ---@type WanderJob
    c.personal.wanderJob = {
        kind = kind,
        months = def.months,
        progress = 0,
        wage = wage,
        provinceId = c.personal.provinceId,
        ownerFid = (gs.provinces[c.personal.provinceId].occupiedBy
                    or gs.provinces[c.personal.provinceId].ownerId),
    }
    if gs.addMessage then
        gs.addMessage(string.format("%s 接了「%s」，每月 %.1f 金，工期 %d 月。",
            tostring(c.name), def.name, wage, def.months), "system", true)
    end
    print(string.format("[WanderWork] %s 接活：%s（月薪 %.1f，%d 月）",
        tostring(c.name), def.name, wage, def.months))
    return true, string.format("接下「%s」：每月 %.1f 金，共 %d 月",
        def.name, wage, def.months)
end

--- 月度结算（挂 MonthlyTick）
---   每完成一个月发一次钱；干完清 job。
---   地点变了 / 在旅途中 → 活计中断（照 FamilyActions 的口径）。
---@param gs table
---@return table stats { paid = number, finished = number, cancelled = number }
function M.processMonth(gs)
    local stats = { paid = 0, finished = 0, cancelled = 0 }
    if not gs then return stats end

    local function settle(c)
        local job = c and c.personal and c.personal.wanderJob
        if not job then return end

        -- 中断条件：地点变了 / 在旅途中
        local moved = c.personal.provinceId ~= job.provinceId
        if moved or c.personal.travel then
            local def = M.JOBS[job.kind]
            c.personal.wanderJob = nil
            stats.cancelled = stats.cancelled + 1
            if gs.addMessage then
                gs.addMessage(string.format("%s 的「%s」因离开本地而中止。",
                    tostring(c.name), def and def.name or "活计"), "warning", true)
            end
            return
        end

        -- 发一个月工钱
        c.personal.gold = (c.personal.gold or 0) + job.wage
        stats.paid = stats.paid + job.wage
        job.progress = job.progress + 1

        if job.progress >= job.months then
            local def = M.JOBS[job.kind]
            c.personal.wanderJob = nil
            stats.finished = stats.finished + 1

            -- 完工加名声（侠客唯一的"名望"来源，投靠当官要用）
            local Service = require("systems.WandererService")
            local gained = (def and def.prestige) or 0
            if gained > 0 then Service.addPrestige(c, gained) end

            -- 巡查做完：当地治安 +3（侠客对地方有正作用）
            if job.kind == "patrol" then
                local okO, Order = pcall(require, "systems.ProvinceOrderSystem")
                if okO and Order then Order.adjust(gs, job.provinceId, "order", 3) end
            end

            if gs.addMessage then
                gs.addMessage(string.format("%s 的「%s」完工，最后一笔 %.1f 金入袋%s。",
                    tostring(c.name), def and def.name or "活计", job.wage,
                    gained > 0 and string.format("，名声 +%d", gained) or ""),
                    "system", true)
            end
            print(string.format("[WanderWork] %s 完工：%s，共 %d 月，名声 +%d",
                tostring(c.name), def and def.name or job.kind, job.months, gained))
        end
    end

    -- 玩家扮演的侠客
    local Context = require("core.PlayerContext")
    local me = Context.getPerson(gs)
    if me and me.isWanderer then settle(me) end
    -- 其他侠客
    for _, c in ipairs(gs.wanderers or {}) do
        if not me or c.id ~= me.id then
            Context.ensurePerson(gs, c)
            settle(c)
        end
    end

    return stats
end

--- 取消当前活计（不结算剩余）
---@param gs table
---@param c table
---@return boolean ok
function M.cancelJob(gs, c)
    if not c or not c.personal or not c.personal.wanderJob then return false end
    c.personal.wanderJob = nil
    if gs.addMessage then
        gs.addMessage(string.format("%s 撂下了手头的活。", tostring(c.name)), "system", true)
    end
    return true
end

--- 进度文案
---@param c table
---@return string|nil
function M.progressText(c)
    local job = c and c.personal and c.personal.wanderJob
    if not job then return nil end
    local def = M.JOBS[job.kind]
    return string.format("%s %d/%d 月 · 月薪 %.1f",
        def and def.name or job.kind, job.progress, job.months, job.wage)
end

-- =========================================================================
-- 模组开关（2026-11-15）：侠客接活**归属「人物与官制」**（模组 100007）
--   关掉后：不能接活/离职，月结不推进任何侠客工作。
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
    -- 查询
    proxy.canWorkHere = function() return false end
    proxy.wageOf = function() return 0 end
    proxy.progressText = function() return nil end
    -- 动作：明确失败
    local function refuse() return false, "人物模块未启用" end
    proxy.startJob = refuse
    proxy.cancelJob = refuse
    -- 月结：不推进
    proxy.processMonth = function() end

    return proxy
end

if not M.isEnabled() then
    print("[WandererWork] 人物模组未启用 → 空代理模式（侠客不能接活）")
    return makeDisabled()
end

return M
