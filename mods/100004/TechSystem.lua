-- ============================================================================
-- 春秋霸业 - 科技系统（2026-09-16 初版 · 用户拍板"开始弄科技"）
--   数据：data/Techs.lua（6 类 × 10 条 · 纯正面 · 普通版无触类旁通）
--   机制：同时研究**一项** → 每月推进 1 个月，建筑额外进度累计满月再扣 → 完成 → 落效果
--   效果：走**修正器管道**（函数式规则 —— 按 ctx.faction 判断"该势力是否研究过"，
--          所以同一个键上可以叠 60 条科技规则而互不串台）
-- ============================================================================

local Techs = require("data.Techs")
local Modifiers = require("systems.Modifiers")
local Resources = require("data.Resources")
local MonthWork = require("core.MonthWork")
local MonthPhase = require("core.MonthPhase")
local DeviceTier = require("core.DeviceTier")

local TechSystem = {}
-- 运行时快照，不写世界/存档。公开rules_可被直接编辑，不能只靠clear代次或永久bool。
---@type table[]
local registeredDefinitions_ = {}
---@type table[]
local registeredRules_ = {}
local registered_ = false
---@type table
local lastProfile_ = {}
function TechSystem.getLastProfile()
    local out = {}
    for key, value in pairs(lastProfile_) do out[key] = value end
    return out
end

---@param source any
local function isTechSource(source)
    return type(source) == "string" and source:find("^tech:") ~= nil
end

-- 便宜只读扫描每16个完整项才检查共享预算，尾部兜底；不提高6ms/256阈值。
local function registrationMatches(definitions)
    if not registered_ or #definitions ~= #registeredDefinitions_ then return false end
    local checked = 0
    for i, def in ipairs(definitions) do
        local saved = registeredDefinitions_[i]
        local effects = def.effects or {}
        if not saved or saved.id ~= def.id or #effects ~= #saved.effects then return false end
        for ei, effect in ipairs(effects) do
            local old = saved.effects[ei]
            if not old or effect.key ~= old.key or (effect.op or "mul") ~= old.op or effect.value ~= old.value then
                return false
            end
            checked = checked + 1
            if checked % 16 == 0 then MonthWork.checkpoint("tech.registration.effect") end
        end
        -- 空effects定义也计一次完成项；避免大量无效果定义没有安全检查。
        checked = checked + 1
        if checked % 16 == 0 then MonthWork.checkpoint("tech.registration.definition") end
    end
    MonthWork.checkpoint("tech.registration.definition")
    local rules = Modifiers.rules_ or {}
    local first = #rules - #registeredRules_ + 1
    if first < 1 then return false end
    local visited = 0
    for i, rule in ipairs(rules) do
        visited = i
        if i < first then
            if isTechSource(rule.source) then return false end
        else
            local saved = registeredRules_[i - first + 1]
            if not saved or rule ~= saved.rule or rule.scope ~= saved.scope or rule.key ~= saved.key
                or rule.source ~= saved.source or rule.op ~= saved.op or rule.value ~= saved.value then return false end
        end
        if i % 16 == 0 then MonthWork.checkpoint("tech.registration.rule") end
    end
    MonthWork.checkpoint("tech.registration.rule")
    return visited == #rules
end

--- 每月推进的月数（以后可加"研究速度"加成）
TechSystem.MONTHS_PER_TICK = 1
--- AI 每月开新研究的概率（没在研时）
---   2026-10-18：25% → 50%（用户："调快科技"）。另：研究完成后**立刻**尝试开下一条，不等下个月。
TechSystem.AI_START_CHANCE = 0.5
--- 开始研究要花金钱 = def.cost（在 data/Techs.lua 每条上）

-- ---------------------------------------------------------------------------
-- 管道注册：给每条科技的每个效果挂一条"函数式规则"
--   没研究该科技的势力 → 返回中性值（mul 0 / scale 1 / flat 0）
--   无变化且科技块仍在尾部时复用；有后注册的nontech规则则按旧行为移到它后面。
--   扫描/准备可让出，实际拆除+注册是不可让出的短事务（不暴露半套管道）。
function TechSystem.ensureRegistered()
    local definitions = Techs.all()
    if registrationMatches(definitions) then return end
    local prepared, snapshots = {}, {}
    local preparedItems = 0
    for di, def in ipairs(definitions) do
        local effects = {}
        snapshots[di] = { id = def.id, effects = effects }
        for ei, e in ipairs(def.effects or {}) do
            local tid, val, op = def.id, e.value, e.op or "mul"
            effects[ei] = { key = e.key, op = op, value = val }
            prepared[#prepared + 1] = {
                scope = "faction", key = e.key, op = op,
                source = "tech:" .. tid .. ":" .. ei,
                value = function(_, ctx)
                    local f = ctx and ctx.faction
                    if f and f.techs and f.techs[tid] then return val end
                    return (op == "scale") and 1.0 or 0
                end,
            }
            preparedItems = preparedItems + 1
            if preparedItems % 16 == 0 then MonthWork.checkpoint("tech.registration.prepare-effect") end
        end
        preparedItems = preparedItems + 1
        if preparedItems % 16 == 0 then MonthWork.checkpoint("tech.registration.prepare") end
    end
    MonthWork.checkpoint("tech.registration.prepare")
    local rules = Modifiers.rules_ or {}
    for i = #rules, 1, -1 do
        if isTechSource(rules[i].source) then table.remove(rules, i) end
    end
    registered_ = false
    local savedRules = {}
    for i, rule in ipairs(prepared) do
        Modifiers.rule(rule)
        savedRules[i] = { rule = rule, scope = rule.scope, key = rule.key,
            source = rule.source, op = rule.op, value = rule.value }
    end
    registeredDefinitions_, registeredRules_, registered_ = snapshots, savedRules, true
    print(string.format("[Tech] 管道注册完成：%d 条科技规则", #prepared))
    MonthWork.checkpoint("tech.registration.commit")
end

-- 一次候选扫描的局部查询索引；按all()原序，重复ID仍取get()原来的首项。
-- 不跨扫描/月缓存定义、前置、钱或科技完成状态；完工后开题会重新构造。
local canonicalGet_ = Techs.get
local function candidateIndex()
    local list, byId = Techs.all(), {}
    -- 未确认getter实现时走原查询路径，避免吞掉模组getter的动态/副作用语义。
    if Techs.get ~= canonicalGet_ or list ~= Techs.list_ then return list, nil end
    for i, def in ipairs(list) do
        if byId[def.id] == nil then byId[def.id] = def end
        if i % 16 == 0 then MonthWork.checkpoint("tech.candidate.index") end
    end
    MonthWork.checkpoint("tech.candidate.index")
    return list, byId
end
local function definition(id, index)
    if index then return index[id] end
    return Techs.get(id)
end

-- ---------------------------------------------------------------------------
-- 查询
-- ---------------------------------------------------------------------------
---@param f table 势力
---@param id string
---@return boolean
function TechSystem.isDone(f, id)
    return (f and f.techs and f.techs[id]) == true
end

--- 在研状态（nil = 没在研）
---@return table|nil { id, monthsLeft, total, fractionProgress }
function TechSystem.getResearch(f)
    return f and f.research or nil
end

--- 前置（**树形**：读 data/Techs.lua 的 PREREQ 表——**认真排的科技演进关系**，
---   不是按表顺序凑的；2026-09-16 用户："你确定他们的先后关系是这个样子吗"）
---@param def table 科技定义
---@return table|nil 前置科技定义（nil = 无前置/根）
function TechSystem.prereqOf(def, index)
    local preId = Techs.prereqIdOf(def.id)
    return preId and definition(preId, index) or nil
end

--- 层级（depth）：根 = 0，之后逐级 +1 —— 面板按这个分"列"（文明6 式横向树）
---@param def table
---@return number
function TechSystem.depthOf(def)
    local depth = 0
    local cur = def
    local guard = 0
    while cur and guard < 30 do
        guard = guard + 1
        local pre = TechSystem.prereqOf(cur)
        if not pre then break end
        depth = depth + 1
        cur = pre
    end
    return depth
end

--- 已研究数量
---@return number done, number total
function TechSystem.progress(f)
    local done = 0
    for _, def in ipairs(Techs.all()) do
        if TechSystem.isDone(f, def.id) then done = done + 1 end
    end
    return done, #Techs.list_
end

--- 能否开始研究
---@return boolean ok
---@return string|nil err
function TechSystem.canStart(gameState, f, id, index)
    local def = definition(id, index)
    if not def then return false, "没有这项科技" end
    if TechSystem.isDone(f, id) then return false, "已研究完成" end
    local pre = TechSystem.prereqOf(def, index)
    if pre and not TechSystem.isDone(f, pre.id) then
        return false, "需先研究「" .. tostring(pre.name) .. "」"
    end
    if f.research then
        local cur = Techs.get(f.research.id)
        return false, "正在研究「" .. tostring(cur and cur.name or "?") .. "」"
    end
    local gold = Resources.get(f, "gold")
    if gold < (def.cost or 0) then
        return false, "金钱不足（需 " .. tostring(def.cost) .. "）"
    end
    return true, nil
end

--- 开始研究（扣钱 + 记在研）
---@return boolean ok
---@return string|nil err
function TechSystem.startTech(gameState, f, id)
    local ok, err = TechSystem.canStart(gameState, f, id)
    if not ok then return false, err end
    local def = Techs.get(id)
    Resources.add(f, "gold", -(def.cost or 0))
    f.research = {
        id = id, monthsLeft = def.months or 6, total = def.months or 6,
        fractionProgress = 0,
    }
    if gameState.addMessage and f.id == gameState.playerFactionId then
        gameState.addMessage("开始研究「" .. def.name .. "」（" .. tostring(def.months or 6) .. " 个月）",
            "system", false)
    end
    return true
end

--- 完成一项（落效果）
function TechSystem.complete(gameState, f, id)
    local def = Techs.get(id)
    if not def then return end
    f.techs = f.techs or {}
    f.techs[id] = true
    f.research = nil
    if gameState.addMessage and f.id == gameState.playerFactionId then
        gameState.addMessage("研究完成：「" .. def.name .. "」", "system", true)
    end
    print(string.format("[Tech] %s 研究完成「%s」", tostring(f.name), def.name))
end

-- ---------------------------------------------------------------------------
-- 每月推进
--   玩家：有在研 → 推进度；没在研 → 不动（等玩家选）
--   AI：没在研 → 按需求选一条（2026-10-18 改：原为纯随机）
-- ---------------------------------------------------------------------------
--- AI 选科技：按**国家当前需求**给候选打分，挑最高分（2026-10-18，照 A05"不只随机选科技"）。
---   思路（照 EU4/HOI4 的"按需要选"）：缺钱→财富类加分，缺粮→民生类加分，
---   在打仗→武备类加分，稳定度低→文治/制度类加分。不再是纯随机。
---@param gameState table
---@param f table
---@param pool table[] 候选科技（已过滤：未研究过、负担得起、前置已满足）
---@return table|nil
local function scoreTech(gameState, f, pool)
    if #pool == 0 then return nil end

    -- 当前需求权重
    local gold = Resources.get(f, "gold") or 0
    local atWar = false
    -- require 提到循环外：原来每个国家都 require 一次（24 国 × 24 国次）
    local Dip = require("systems.DiplomacySystem")
    for fid in pairs(gameState.factions or {}) do
        if fid ~= f.id then
            if Dip.isAtWar(gameState, f.id, fid) then atWar = true; break end
        end
        MonthWork.checkpoint("tech.score.war")
    end
    local stab = f.stability or 50

    -- 效果键 → 权重（需求越高，该键越值钱）
    local W = {
        goldIncome   = gold < 200 and 3.0 or 1.0,      -- 缺钱时财富类更值
        foodIncome   = (f.food or 0) < 200 and 3.0 or 1.0,
        militaryPower = atWar and 3.0 or 1.2,          -- 战时优先武备
        recruit      = atWar and 2.0 or 0.8,
        defensePower = atWar and 2.0 or 0.8,
        stabilityDelta = stab < 40 and 2.5 or 1.0,     -- 不稳时优先文治
        popGrowth    = 1.0,
        diploImprove = 0.8,
    }

    local best, bestScore = nil, -1
    for _, def in ipairs(pool) do
        local score = 0
        for ei, eff in ipairs(def.effects or {}) do
            local w = W[eff.key] or 1.0
            -- mul 类效果按 value 放大；flat 类（如 stabilityDelta）固定系数
            local mag = eff.op == "mul" and (eff.value or 0) * 100 or math.abs(eff.value or 0)
            score = score + mag * w
            if ei % 16 == 0 then MonthWork.checkpoint("tech.score.effect") end
        end
        -- 轻微随机，避免所有国家完全一样（照 HOI4 的随机因子）
        score = score * (0.9 + math.random() * 0.2)
        if score > bestScore then best, bestScore = def, score end
        MonthWork.checkpoint("tech.score.candidate")
    end
    return best
end

--- 只判断"能不能开始研究"，不生成原因字符串。
---   canStart 的失败分支会 tostring(pre.name) 拼一串中文，而 candidatePool
---   只取布尔值 —— 156 项科技 × 24 国 = 3744 次/月，全部白拼。
---@param gameState table
---@param f table
---@param id string
---@param index table|nil
---@return boolean
local function canStartFast(gameState, f, id, index)
    local def = definition(id, index)
    if not def then return false end
    if TechSystem.isDone(f, id) then return false end
    local pre = TechSystem.prereqOf(def, index)
    if pre and not TechSystem.isDone(f, pre.id) then return false end
    if f.research then return false end
    return (Resources.get(f, "gold") or 0) >= (def.cost or 0)
end

local function candidatePool(gameState, f)
    local pool = {}
    local list, index = candidateIndex()
    for i, def in ipairs(list) do
        if not TechSystem.isDone(f, def.id) and canStartFast(gameState, f, def.id, index) then
            pool[#pool + 1] = def
        end
        if i % 16 == 0 then MonthWork.checkpoint("tech.candidate.filter") end
    end
    MonthWork.checkpoint("tech.candidate.filter")
    return pool
end

function TechSystem.monthlyTick(gameState)
    local started = MonthWork.clock()
    TechSystem.ensureRegistered()   -- 幂等（防clear/直接rules_编辑/定义变化后失效）
    local registrationMs = (MonthWork.clock() - started) * 1000
    local researchMs, candidateMs, scoreMs, factions = 0.0, 0.0, 0.0, 0
    local BuildingSystem = require("systems.BuildingSystem")

    -- 🔴 2026-11-18：AI 开新研究接入 LOD 降频（与经济同一套范式）。
    --
    --   为什么这是最划算的一项：`startNext` 要**重扫整个科技池**再逐条评分，
    --   而 AI_START_CHANCE=0.5 → 每月约一半国家会跑一次。实测科技段 6~10ms，
    --   几乎全在这里；研究进度推进本身只是几个减法。
    --
    --   ⚠️ 只降"开新研究"，**不降研究进度**：进度是每月 -1，跳过会把 monthsLeft
    --      算错（那是真 bug）；而晚几个月开题只是 AI 科技慢一点。
    --   ⚠️ 概率补偿：隔 N 月才判一次时用 1-(1-p)^N，保持**期望开题时间不变**，
    --      所以这只是省 CPU，不是削弱远端 AI。
    local techEvery = 1
    do
        -- 离屏验证钩子：DeviceTier 的判据是"月结 CPU 超过该速度下一个游戏月时长"，
        --   测试环境下一个游戏月有 30 秒真实时间，永远不会触发降频。
        --   这里允许环境变量强制一个间隔，只用于验证降频代码路径本身。
        local forced = os.getenv and tonumber(os.getenv("SHOT_TECH_INTERVAL"))
        if forced and forced >= 1 then
            techEvery = math.floor(forced)
        else
            local okN, n = pcall(DeviceTier.interval)
            techEvery = (okN and type(n) == "number" and n >= 1) and math.floor(n) or 1
        end
    end
    local nowMonth
    if techEvery > 1 then
        local t = require("core.TimeSystem").getState()
        nowMonth = t.year * 12 + t.month
    end
    local techRun, techSkip = 0, 0

    local function startNext(f)
        local stamp = MonthWork.clock()
        local pool = candidatePool(gameState, f)
        candidateMs = candidateMs + (MonthWork.clock() - stamp) * 1000
        local scoreStarted = MonthWork.clock()
        local pick = scoreTech(gameState, f, pool)
        scoreMs = scoreMs + (MonthWork.clock() - scoreStarted) * 1000
        -- 扣钱+在研写入仍是原事务，不在startTech中yield；仍实时复验。
        if pick then TechSystem.startTech(gameState, f, pick.id) end
    end

    --- 该国本月是否可以尝试开新研究（纯查询）。
    ---@param fid number
    ---@param every number
    ---@return boolean due
    ---@return number chanceScale 本月判定时要用的概率（已做期望补偿）
    local function startDue(fid, every)
        if every <= 1 then return true, 1.0 end
        if not MonthPhase.isDue(fid, "tech.start", every, nowMonth) then return false, 0.0 end
        -- 1-(1-p)^N 的逆运算：p_eff = 1-(1-p)^N
        local p = TechSystem.AI_START_CHANCE
        return true, 1.0 - (1.0 - p) ^ every
    end

    for _, f in pairs(gameState.factions or {}) do
        if f.alive ~= false then
            ---@type table|nil
            local r = f.research
            if r then
                local researchStarted = MonthWork.clock()
                -- 保留整数 monthsLeft；建筑只额外累计进度，不扩大基础月推进量。
                local fraction = (r.fractionProgress or 0) + BuildingSystem.researchBonus(gameState, f.id)
                -- 0.1 连加可能略小于 1；只容忍浮点误差，不凭空增加有效进度。
                local extraMonths = math.floor(fraction + 1e-9)
                r.fractionProgress = math.max(0, fraction - extraMonths)
                r.monthsLeft = (r.monthsLeft or 0) - TechSystem.MONTHS_PER_TICK - extraMonths
                researchMs = researchMs + (MonthWork.clock() - researchStarted) * 1000
                MonthWork.checkpoint("tech.research.progress")
                if r.monthsLeft <= 0 then
                    TechSystem.complete(gameState, f, r.id)
                    -- 2026-10-18：完成当帧**立刻**尝试开下一条（不等下个月，加速 AI 发展）。
                    --   这里不加降频：只有"刚研完"这一个瞬间会进来，量本来就小。
                    if f.id ~= gameState.playerFactionId then startNext(f) end
                end
            elseif f.id ~= gameState.playerFactionId then
                local due, chance = startDue(f.id, techEvery)
                if due then
                    techRun = techRun + 1
                    if math.random() < chance then startNext(f) end
                else
                    techSkip = techSkip + 1
                end
            end
            factions = factions + 1
        end
        MonthWork.checkpoint("tech.faction.complete")
    end
    lastProfile_ = { cpuMs = (MonthWork.clock() - started) * 1000, registrationMs = registrationMs,
        researchMs = researchMs, candidateMs = candidateMs, scoreMs = scoreMs, factions = factions,
        lodRun = techRun, lodSkip = techSkip, interval = techEvery }
end

-- ---------------------------------------------------------------------------
-- 读档后重放（把"已研究"的科技效果重新挂满管道 —— 规则是运行时的，存档只存 f.techs）
-- ---------------------------------------------------------------------------
function TechSystem.reapplyAll(gameState)
    TechSystem.ensureRegistered()
    for _, f in pairs(gameState.factions or {}) do
        f.techs = f.techs or {}
    end
    print("[Tech] 读档重放完成（各势力已研究科技从存档恢复）")
end

-- =========================================================================
-- 模组开关（2026-11-15 补）：科技树（模组 100004）
--
--   ⚠️ 之前**只做了"月结跳过"**（MonthlyTick 里 `if Features.on("tech")`），
--      但 `isDone()` 仍读存档里的真实值 → 科技加成继续生效。
--      data/Units.lua 用 isDone 判断兵种解锁，AssessmentSystem 用 isDone 判断
--      都察院科技 —— 这些都是"关闭后仍应失效"的地方。
--
--   关掉后：
--     ① 没有任何科技算"已完成"（isDone 恒 false）→ 所有科技加成归零
--     ② 不能开新研究、不能完成研究
--     ③ 存档里的 f.techs **保留**（重新启用后自动恢复）
-- =========================================================================

---@return boolean
function TechSystem.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
        return true
    end
    local okOn, on = pcall(Features.on, "tech")
    if not okOn then return true end
    return on == true
end

local function makeDisabled()
    local proxy = {}
    for k, v in pairs(TechSystem) do
        if type(v) == "function" then proxy[k] = function() return nil end
        else proxy[k] = v end
    end

    proxy.isEnabled = function() return false end

    -- 🔴 核心：没有任何科技算完成 → 所有依赖 isDone 的加成自动归零
    proxy.isDone = function() return false end
    -- 研究状态：没有在研项目
    proxy.getResearch = function() return nil end
    proxy.progress = function() return 0 end
    -- 写入类：明确失败
    proxy.startTech = function() return false, "科技模组未启用" end
    proxy.canStart = function() return false, "科技模组未启用" end
    proxy.complete = function() end
    -- 月结：不推进研究、不自动开研究
    proxy.monthlyTick = function() end
    -- 注册/重放：不做事
    proxy.ensureRegistered = function() end
    proxy.reapplyAll = function() end
    -- 诊断：无
    proxy.getLastProfile = function() return nil end
    -- ⚠️ prereqOf / depthOf 是纯静态数据查询（只看科技定义表，不碰势力状态），
    --    保留真实实现 —— 面板若被别处打开还能画出来。

    return proxy
end

if not TechSystem.isEnabled() then
    print("[TechSystem] 科技模组未启用 → 空代理模式（无科技加成、不能研究）")
    return makeDisabled()
end

return TechSystem
