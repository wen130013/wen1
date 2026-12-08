-- ============================================================================
-- WandererTravel.lua — 侠客游历（2026-10-24，侠客批 2 · 功能 A）
--
-- 用户要求（2026-10-24）：侠客要能在各国之间走动。
--
-- 设计口径（照项目既有规则，不另造一套）：
--   · **逐省移动，不瞬移** —— 与军队行军同一条纪律（M07 定过：安全返回也要逐省走）
--   · 只走**相邻省**（用省份数据的 neighbors 表）
--   · 每跳消耗天数 = 基础 + 地形修正；沙漠/山地慢，平原快
--   · 途中每天掉一点盘缠（吃住），没钱走不动
--   · 无国籍也能走 —— 不查国境，这正是"游历"
--
-- 与 PlayerContext.relocate 的分工：
--   relocate = 瞬间搬家（任命赴任那种"结果性"移动）
--   本模块  = 有耗时的"过程性"移动，途中可被打断
--
-- ⚠️ 不进入 gs.armies —— 侠客不是军队，不能接战、不能占省。
-- ============================================================================

local M = {}

--- 每跳基础天数（地形修正在此之上乘系数）
M.BASE_DAYS = 3

--- 地形系数（越大越慢）
M.TERRAIN_FACTOR = {
    ["平原"] = 1.0, ["农田"] = 1.0, ["草原"] = 1.1,
    ["丘陵"] = 1.3, ["森林"] = 1.4, ["针叶林"] = 1.4,
    ["沙漠"] = 1.8, ["山地"] = 1.8, ["沼泽"] = 1.9,
    ["荒漠"] = 2.0, ["冻土"] = 2.0, ["丛林"] = 2.0,
}

--- 每跳盘缠（吃住）
M.COST_PER_HOP = 1

--- 当前时间（天序），用于计算到达时刻
---   ⚠️ 本游戏是公元前开局（-770 年），**天序是负数**。
---   所以所有时间比较都必须是"相对量"（到起点之后多少天），
---   绝不能用绝对日序做 `<` 判断 —— 负年份下方向会反过来。
---@return number
local function nowDay()
    local ok, TimeSystem = pcall(require, "core.TimeSystem")
    if ok and TimeSystem and TimeSystem.getState then
        local st = TimeSystem.getState()
        if st then
            -- 简化：年 360 天，月 30 天
            return math.floor((st.year or 0) * 360 + ((st.month or 1) - 1) * 30 + (st.day or 1))
        end
    end
    return 0
end

--- 距出发已经过了多少天（永远 >= 0）
---@param t table 行程
---@return number
local function elapsedDays(t)
    return nowDay() - (t.startedDay or 0)
end

--- 取省份静态数据（地形）
---@param gs table
---@param pid number
---@return string terrain
local function terrainOf(gs, pid)
    local p = gs.provinces and gs.provinces[pid]
    local t = p and p.terrain
    if not t then
        local Provinces = require("data.Provinces")
        local stat = Provinces and Provinces.byId and Provinces.byId[pid]
        t = stat and stat.terrain
    end
    return t or "平原"
end

--- 取省份邻接表
---@param gs table
---@param pid number
---@return number[]
local function neighborsOf(gs, pid)
    local p = gs.provinces and gs.provinces[pid]
    if p and p.neighbors and #p.neighbors > 0 then return p.neighbors end
    local Provinces = require("data.Provinces")
    local stat = Provinces and Provinces.byId and Provinces.byId[pid]
    return (stat and stat.neighbors) or {}
end

--- 两个相邻省之间走一趟需要几天
---@param gs table
---@param toPid number
---@return number days
function M.daysForHop(gs, toPid)
    local t = terrainOf(gs, toPid)
    local f = M.TERRAIN_FACTOR[t] or 1.2
    return math.max(1, math.floor(M.BASE_DAYS * f + 0.5))
end

--- 生成一条逐省路线（BFS 最短路）
---   返回**不含起点**的省份序列；不可达返回 nil。
---@param gs table
---@param fromPid number
---@param toPid number
---@param maxHops? number
---@return number[]|nil route
function M.findRoute(gs, fromPid, toPid, maxHops)
    maxHops = maxHops or 40
    if not fromPid or not toPid then return nil end
    if fromPid == toPid then return {} end
    if not (gs.provinces and gs.provinces[toPid]) then return nil end

    -- prev[省] = 前驱省 id；起点记为 0（与 nil="未访问"区分）
    ---@type table<number, number>
    local prev = { [fromPid] = 0 }
    local queue = { fromPid }
    local head = 1
    local hops = { [fromPid] = 0 }

    while head <= #queue do
        local cur = queue[head]; head = head + 1
        if cur == toPid then break end
        if (hops[cur] or 0) < maxHops then
            for _, nb in ipairs(neighborsOf(gs, cur)) do
                if prev[nb] == nil then
                    local np = gs.provinces[nb]
                    -- 海洋不能走（陆地/荒地可以，荒地只是没开发）
                    if np and not np.isOcean then
                        prev[nb] = cur
                        hops[nb] = (hops[cur] or 0) + 1
                        queue[#queue + 1] = nb
                    end
                end
            end
        end
    end

    if prev[toPid] == nil then return nil end
    -- 回溯（prev 起点为 0，到 0 停）
    local rev = {}
    local node = toPid
    while node and node ~= 0 and node ~= fromPid do
        rev[#rev + 1] = node
        node = prev[node]
    end
    -- 翻转
    local route = {}
    for i = #rev, 1, -1 do route[#route + 1] = rev[i] end
    return route
end

--- 开始游历（就地写 c.personal.travel）
---@param gs table
---@param c table 侠客
---@param toPid number 目标省
---@return boolean ok
---@return string msg
function M.startTravel(gs, c, toPid)
    if not c then return false, "人物不存在" end
    local Context = require("core.PlayerContext")
    Context.ensurePerson(gs, c)

    if c.personal.travel then return false, "正在旅途中" end

    local fromPid = c.personal.provinceId
    if not fromPid then return false, "不知道你现在在哪" end
    if fromPid == toPid then return false, "你已经在这里了" end

    local target = gs.provinces and gs.provinces[toPid]
    if not target or target.isOcean then return false, "目标不是可到达的陆地" end

    local route = M.findRoute(gs, fromPid, toPid)
    if not route or #route == 0 then return false, "走不到那里（隔着海，或路径太长）" end

    -- 盘缠检查：至少够走完
    local totalCost = M.COST_PER_HOP * #route
    local gold = c.personal.gold or 0
    if gold < totalCost then
        return false, string.format("盘缠不足（需 %d，现有 %d）", totalCost, math.floor(gold))
    end

    -- 逐跳累计天数（**相对天数**，从出发算起）
    local legs = {}
    local daysPassed = 0
    local cur = fromPid
    for i, pid in ipairs(route) do
        local d = M.daysForHop(gs, pid)
        daysPassed = daysPassed + d
        legs[#legs + 1] = {
            from = cur, to = pid, days = d,
            dayAfter = daysPassed,   -- 出发后第几天到这一跳
        }
        cur = pid
    end

    local startDay = nowDay()
    c.personal.travel = {
        from = fromPid,
        to = toPid,
        route = route,
        legs = legs,
        startedDay = startDay,
        arriveAfter = daysPassed,     -- 出发后第几天到终点
        nextIdx = 1,
        costPaid = 0,
        totalDays = daysPassed,
    }

    print(string.format("[Travel] %s 启程：%s → %s（%d 跳，约 %d 天）",
        tostring(c.name), tostring(Context.locationNameOf(gs, c)),
        tostring(target.name or toPid), #route, daysPassed))
    return true, string.format("启程前往 %s（%d 跳，约 %d 天）",
        tostring(target.name or toPid), #route, daysPassed)
end

--- 每日推进（由 OnNewDay 调）
---   逐跳推进：到达一跳就把所在地改成那一省、扣一跳跃盘缠。
---@param gs table
---@param c table
---@return boolean moved 本日是否有进展
function M.tick(gs, c)
    if not c or not c.personal or not c.personal.travel then return false end
    local t = c.personal.travel
    -- ⚠️ 用**相对天数**（出发后过了几天）比较，不用绝对日序 —— 见 nowDay 的注释
    local elapsed = elapsedDays(t)
    local moved = false

    while t.nextIdx <= #t.legs do
        local leg = t.legs[t.nextIdx]
        if elapsed < leg.dayAfter then break end

        -- 到达这一跳
        local cost = M.COST_PER_HOP
        local gold = c.personal.gold or 0
        if gold < cost then
            -- 钱花光了 → 困在半路，停下
            c.personal.travel = nil
            if gs.addMessage then
                gs.addMessage(string.format("%s 盘缠用尽，困在半路。", tostring(c.name)), "warning", true)
            end
            print(string.format("[Travel] %s 盘缠用尽，中断于 %s",
                tostring(c.name), tostring(leg.to)))
            return true
        end
        c.personal.gold = gold - cost
        t.costPaid = (t.costPaid or 0) + cost
        c.personal.provinceId = leg.to
            t.nextIdx = t.nextIdx + 1
        moved = true
    end

    -- 全部走完
    if t.nextIdx > #t.legs then
        local Context = require("core.PlayerContext")
        local where = Context.locationNameOf(gs, c)
        c.personal.travel = nil
        if gs.addMessage then
            gs.addMessage(string.format("%s 抵达 %s。", tostring(c.name), tostring(where)),
                "system", true)
        end
        print(string.format("[Travel] %s 抵达 %s", tostring(c.name), tostring(where)))
    end
    return moved
end

--- 取消当前行程（就地停下，保留已走过的位置）
---@param gs table
---@param c table
---@return boolean ok
function M.cancel(gs, c)
    if not c or not c.personal or not c.personal.travel then return false end
    c.personal.travel = nil
    if gs.addMessage then
        gs.addMessage(string.format("%s 中止了行程。", tostring(c.name)), "system", true)
    end
    return true
end

--- 行程摘要（给 UI 用）
---@param c table
---@return string|nil
function M.progressText(c)
    local t = c and c.personal and c.personal.travel
    if not t then return nil end
    local done = (t.nextIdx or 1) - 1
    local total = #(t.legs or {})
    return string.format("%d/%d 跳 · 约 %d 天", done, total, t.totalDays or 0)
end

-- ============================================================================
-- 模组开关（2026-11-15）：侠客游历归属「人物与官制」（模组 100007）
--
--   没有人物就没有侠客，也就没有侠客游历。关掉后模块整体返回空代理：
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
    proxy.daysForHop = function() return 1 end
    proxy.findRoute = function() return nil end
    proxy.progressText = function() return nil end
    -- 动作：明确失败
    proxy.startTravel = function() return false, "人物模块未启用（侠客游历已关闭）" end
    proxy.tick = function() return false end
    proxy.cancel = function() return false end

    return proxy
end

if not M.isEnabled() then
    print("[WandererTravel] 人物模组未启用 → 空代理模式（无侠客游历）")
    return makeDisabled()
end

return M
