-- ============================================================================
-- MonthlyTick.lua — 每月结算（2026-10-10 从 main.lua 拆出，105 行）
--
-- 拆分模式：setDeps 注入系统模块 + 回调，install 挂回全局 OnNewMonth。
--
-- 顺序（勿随意改动）：人物月度 → 建筑维护/施工 → 经济 → 注册资源月度 → 外交 → AI → 征召计数清零
--   → 变法 → 科技 → 战争推进 → 胜负判定 → 文化 → 核心 → 事件 → 脚本钩子。
-- ============================================================================

local M = {}

-- 注入依赖（main.lua 在 BuildGameOverlays 之前调 setDeps）
---@type table<string, any>
local deps = {}
local MonthWork = require("core.MonthWork")
local StaggeredAI = require("systems.StaggeredAI")
local Features = require("core.Features")

-- 月结和日错峰共享一个LOD，完成标记通过StaggeredAI持久化。
local function scheduler(gs)
    return StaggeredAI.getLOD(gs)
end

-- ============================================================================
-- 月结分段计时（2026-10-27，用户："一个月结尾会卡一下"）
--   原来月结**完全没有埋点** → 卡在哪一步只能猜。
--   这里用轻量的"段名 + os.clock"记录每一段，只在本月总耗时超阈值时打印，
--   避免每月刷屏。手机日志里看 [MonthPerf] 行即可定位。
-- ============================================================================
local MONTH_PERF_LOG_MS = 40    -- 本月总耗时超过这个值才打印分段

-- 详细分段日志总开关（2026-11-06）
--   手机实测：这些 print 的字符串拼接 + 引擎日志 IO 合计约 500ms/月，
--   而它们只是诊断输出，对玩法没有作用。
--   数据采集（segs_/lastProfile_/DeviceTier）照常进行，只跳过 print。
--   需要排查时把环境变量 MONTH_SEG_LOG=1 打开，或用 GameConfig 打开。
local VERBOSE_SEG_LOG = (os.getenv and os.getenv("MONTH_SEG_LOG") == "1")
    or (function()
        local ok, cfg = pcall(require, "config.GameConfig")
        if ok and type(cfg) == "table" and type(cfg.DebugLog) == "table" then
            return cfg.DebugLog.MONTH_SEG == true
        end
        return false
    end)()

---@type { name: string, ms: number }[]
local segs_ = {}
local segStart_ = 0
local segName_ = ""
---@type {year: number, month: number, cpuMs: number, segments: {name: string, ms: number}[], costs?: table}
local lastProfile_ = { year = 0, month = 0, cpuMs = 0, segments = {} }

-- 两个局部检测器只提供标量计数副本；不把运行时统计写入世界或存档。
local function costProfiles()
    local out = {}
    for _, item in ipairs({ { "border", "systems.BorderIntel" }, { "house", "systems.FamilySystem" },
                            { "person", "systems.PersonAI" } }) do
        local module = require(item[2])
        if module.getProfile then out[item[1]] = module.getProfile() end
    end
    return out
end

--- 最近一次完整月结的CPU计时副本；不写入GameState或存档。
function M.getLastProfile()
    local segments = {}
    for i, entry in ipairs(lastProfile_.segments) do
        segments[i] = { name = entry.name, ms = entry.ms }
    end
    local costs = {}
    for name, profile in pairs(lastProfile_.costs or {}) do
        costs[name] = {}
        for key, value in pairs(profile) do costs[name][key] = value end
    end
    return { year = lastProfile_.year, month = lastProfile_.month, cpuMs = lastProfile_.cpuMs,
        segments = segments, costs = costs }
end

--- 标记进入一个新阶段（同时结算上一段）
---@param name string
local function seg(name)
    -- 阶段边界也共用本帧预算，不为零/短阶段强制空等下一帧。
    MonthWork.checkpoint("月结:" .. segName_)
    local now = MonthWork.clock()
    if segName_ ~= "" then
        segs_[#segs_ + 1] = { name = segName_, ms = (now - segStart_) * 1000 }
    end
    segName_ = name
    segStart_ = now
end

function M.onNewMonth(t)
    local monthT0 = MonthWork.clock()
    segs_ = {}
    segName_ = ""
    -- 故障后保留采样供诊断；正常完整月结才关闭。此处不改变业务/随机顺序。
    seg("开始")
    for _, name in ipairs({ "systems.BorderIntel", "systems.FamilySystem", "systems.PersonAI" }) do
        local module = require(name)
        if module.beginProfile then module.beginProfile() end
    end
    -- 诊断：VERBOSE 时打开 LOD 剖析与出征分段统计。
    if VERBOSE_SEG_LOG then
        local LOD = require("systems.SimulationLOD")
        if LOD.setProfiling then LOD.setProfiling(true) end
        require("systems.MilitarySystem").offensiveProfile = {}
    end
    -- 🔴 2026-11-18：清掉上个月的敌情聚合缓存（BorderIntel 内部还会按月份校验，
    --   这里是双保险 —— 世界在月结中途会被宣战/占领改动）。
    do
        local BI = require("systems.BorderIntel")
        if BI.invalidateShared then BI.invalidateShared() end
    end
    -- 🔬 实验：月结开始前主动做一次全量回收，把上月遗留的垃圾提前清掉。
    --   若这样能消掉月结中的 60~90ms 尖峰，就证明尖峰确实来自"攒着的垃圾被集中回收"。
    -- 🔴 2026-11-19：把 GC 的 pause 从默认 200 调小到 110。
    --
    --   为什么：实测堆在 65→133MB 之间来回振荡 —— 默认 pause=200 表示
    --   "等堆涨到存活量的 2 倍才开始回收"，于是每次回收要一次扫掉 60+MB，
    --   在**任意**一个正在执行的切片里爆发，表现为位置随机的 60~90ms 卡顿
    --   （先后在 activity-snapshot / economy.ration / person.filter /
    --   faction.local-pool 都出现过 —— 换代码只是把尖峰挪了地方）。
    --
    --   pause=110 = 堆涨到存活量 1.1 倍就开始回收 → 每次扫得更少、更频繁。
    --   stepmul 同时调大（100 → 200）：每次回收多做一些、但配合更早的启动点，
    --   单次停顿反而更短。
    --
    --   24 月 × 多轮实测（同一份代码，只看"最长单元"）：
    --     默认 200/100 ：最大 87.1ms，>30ms 2 次
    --     pause=110    ：最大 23.4ms，>30ms 0 次
    --     110 / 200    ：最大 25.5ms，>20ms 2 次，>15ms 8 次  ← 采用
    --     110 / 50     ：最大 33.1ms，>20ms 2 次，>15ms 11 次
    --     110 / 400    ：最大 53.4ms，>20ms 3 次
    --
    --   ⚠️ 只改回收节奏，不改变任何业务逻辑、随机序或存档内容。
    collectgarbage("setpause", 110)
    collectgarbage("setstepmul", 200)
    -- ⚠️ 批量模式（2026-10-20 性能）：整月 tick 期间跳过 Finance.reconcile。
    --   为什么：reconcile 是**全表扫描**（所有账户/任命/建筑队列），单次 ~1.4 ms；
    --   月结里 PersonAI/经济/AI/考课会调上百次 Finance → 数百 ms。
    --   整月跑完统一 reconcile 一次即可（实测月 tick 633 → 263 ms）。
    --   ⚠️ 2026-10-21：改走 Finance.beginBatch（**计数式，支持嵌套**）——
    --     原来直接写布尔，内部考课结束时清 nil → 外层剩下的几百次 reconcile 全跑（833 次/457ms）。
    local Finance = require("systems.LocalFinance")
    Finance.beginBatch(deps.GameState)

    seg("人物接续")
    -- 模块可关闭（模组 100007）：关掉人物后，继承/摄政/历练/阴谋冷却 整段跳过。
    --   ⚠️ 2026-11-15 补：原来这几行**没有开关**，关掉人物后仍在跑真实代码。
    --   🔴 但 `PlayerContext.sync` **必须留在外面** ——
    --      无人物模式正是靠它把 playerFactionId 钉回"玩家=国家"（见 PlayerContext:233）。
    --      包进开关会让无人物模式失去角色上下文。
    if Features.on("people") then
        require("systems.CharacterSystem").processRegency(deps.GameState)
        require("systems.PersonSuccession").process(deps.GameState, t)
        -- 0. 人物月度推进（2026-09-28）：历练倒计时、阴谋冷却
        local CS = require("systems.CharacterSystem")
        CS.processMonthTraining(deps.GameState)
        CS.processMonthSchemes(deps.GameState)
    end
    require("core.PlayerContext").sync(deps.GameState)

    seg("建筑")
    -- 0.5 本月建筑维护/施工先结算，再由经济系统一次性汇总建筑省份增量。
    -- 不另注册时间监听器，也不在建筑月结里重复发放同份省收益。
    -- 模块可关闭（模组 100009）：关掉后整段跳过（BuildingSystem 也会返回空代理，双保险）
    if Features.on("buildings") then
        require("systems.BuildingSystem").processMonth(deps.GameState, t)
    end

    -- 本月共用军账索引：经济结算与 AI 决策复用同一份，避免每月每国重复全表扫描。
    -- 只在本月内使用，不缓存到 gameState、不跨月/读档；控制权在月内不变（moveArmy 只改驻军）。
    seg("军账索引")
    local monthIndex = require("systems.MilitaryLedger").buildIndex(deps.GameState)
    -- 🔴 2026-11-18：把本月索引挂到 gameState 上，供**无法传参**的路径复用。
    --   目前是 DiplomacySystem.declareWar → launchOffensive（宣战双方各扫一遍全图）。
    --   ⚠️ 只在月结期间有效（月末清除）；键名带下划线，不进存档。
    deps.GameState._militaryIndex = monthIndex
    deps.GameState._militaryIndexMonth = t.year * 12 + t.month

    seg("税处置")
    -- 0.9 税收处置（2026-10-19 考课制批 2）：县令按性格私吞本月税，写 p.taxSiphon。
    --   ⚠️ 必须在经济结算**之前**——结算与 getBreakdown 都要读这个本月预存值。
    require("systems.TaxDisposal").settle(deps.GameState)

    seg("上缴定额")
    -- 0.95 上缴定额（2026-10-20 补）：重算各省本期应缴额（随皇帝性格/领地变化）。
    --   🔴 2026-11-18：内部已按国家相位降频（quotaTarget 是纯派生量，跳过安全）。
    do
        local Quota = require("systems.QuotaSystem")
        Quota.refreshAll(deps.GameState)
        if VERBOSE_SEG_LOG and Quota._last then
            local q = Quota._last
            print(string.format("[QuotaLOD] 重算%d省/跳过%d省 间隔%d月", q.refreshed or 0, q.skipped or 0, q.interval or 1))
        end
    end

    seg("郡州分组")
    -- 0.97 郡/州分组（2026-10-20 补）：领土变化后重算，并清理越界的郡守/刺史任命。
    --   领土变化路径多（占领/割让/独立/灭亡），只挂 province_conquered 盖不全 → 月结一次最稳。
    --   归属「人物与官制」（模组 100007）：人物关掉时整段跳过（CommanderySystem 也是空代理）
    if Features.on("people") then
        require("systems.CommanderySystem").processMonth(deps.GameState)
    end

    seg("经济")
    -- 1. Economy tick
    --   SHOT_NOECON=1 → **跳过**经济结算（离屏验证：经济"关掉"之后，
    --     下面的"每月资源结算"还照样跑 —— 这就是洞 3 要证的事）
    if not (os.getenv and os.getenv("SHOT_NOECON")) then
        deps.EconomySystem.processMonth(deps.GameState, monthIndex)
    else
        print("[Main] SHOT_NOECON：已跳过经济结算（模拟「经济模组被关掉」）")
    end

    seg("资源结算")
    local ecoProfile = deps.EconomySystem.getLastProfile and deps.EconomySystem.getLastProfile()
    if ecoProfile and ecoProfile.cpuMs >= MONTH_PERF_LOG_MS then
        local slow = ecoProfile.segments
        table.sort(slow, function(a, b) return a.cpuMs > b.cpuMs end)
        local details = {}
        -- 全量输出（2026-11-07）：只打前 5 项会掩盖真正的次大头，
        -- 定位瓶颈要用完整排名。
        for i = 1, #slow do
            local entry = slow[i]
            if entry.cpuMs >= 0.1 then
                details[#details + 1] = string.format("%s=%.1f/%d",
                    entry.name, entry.cpuMs, entry.calls)
            end
        end
        print(string.format("[EconomyDetail] 总%.1fms ｜ %s", ecoProfile.cpuMs, table.concat(details, " ")))
    end
    -- 1.5 资源注册表：结算"每月 +N"的注册型资源（2026-09-14 从经济系统挪出来）
    --   为什么挪：**经济是模组（能关），资源结算属于插座（本体的一部分）**。
    --     留在经济里 → 经济一关，所有模组的"每月 +N"全停（"每天 +N"却没事）。
    --   顺序没变：仍在经济结算之后 → incomeMonth 的公式照样能读到本月结算完的金/粮/人口。
    --   （"每天 +N"的对应逻辑在 OnNewDay 里，一直是本体在管）
    local Resources = require("data.Resources")
    for _, faction in pairs(deps.GameState.factions) do
        if faction.alive then
            Resources.settleMonthly(deps.GameState, faction)
        end
    end

    seg("人物AI")
    -- 1.6 必要结算仍每月，调度器只传给内部非紧急新搜索。
    --   模块可关闭（模组 100007）：关掉人物后不跑任何人物决策。
    local personStats = { executed = 0, skipped = 0, emergency = 0 }
    local lod = scheduler(deps.GameState)
    if Features.on("people") then
        personStats = require("systems.PersonAI").processMonth(deps.GameState, t, lod, StaggeredAI)
    end

    seg("侠客")
    -- 1.65 侠客接活（2026-10-24 批 3）：护送/授业/巡查的月度结算。
    --   与 PersonAI 平行：侠客没有雇主，报酬不占任何国家公库。
    --   ⚠️ 2026-11-14：游侠依赖人物系统（投靠要复用 CharacterSystem.recruitGuest），
    --      所以并入 people 开关 —— 关掉人物时整段跳过。
    if Features.on("people") then
        require("systems.WandererWork").processMonth(deps.GameState)

        -- 1.66 侠客部曲月饷（2026-10-24）：发不出饷就逃兵
        require("systems.WandererHost").processMonth(deps.GameState)
    end

    seg("治安民心")
    -- 1.7 省级治安与民心（2026-10-19 考课制批 1）：维护费扣款、治安松弛、
    --   治安→民心、战乱双跌。放在经济结算之后（付款账户本月已结算）。
    --   模块可关闭（模组 100013）：关掉后治安/民心恒为中性，不再民变。
    if Features.on("order") then
        require("systems.ProvinceOrderSystem").processMonth(deps.GameState, t)

        -- 1.8 民心民变（2026-10-22）：民心低于阈值 → 按概率揭竿而起。
        --   ⚠️ 必须在 ProvinceOrderSystem 之后 —— 要先拿到本月结算完的民心值。
        --   走已有的 rebellion 钩子（CoreSystem 负责复国/自立），和文化叛乱同一套。
        --   ⚠️ 和上面同属「治安与民心」模组：关掉时一起跳过（没有民心就没有民变）。
        require("systems.MoodRevoltSystem").processMonth(deps.GameState)
    end

    seg("外交")
    -- 2. Diplomacy monthly update
    deps.DiplomacySystem.processMonthlyDiplomacy(deps.GameState)

    seg("分级关联")
    -- 外交、侠客、治安可能改变关系/任务；国家阶段使用此刻的关联。
    lod:beginMonth(t)
    local factionStats = { executed = 0, skipped = 0, emergency = 0 }
    local channels, necessary = {}, {}
    seg("AI决策")
    -- 必要战争/备战/任命/军事执行每月；只挡内部四类新搜索。
    for _, faction in pairs(deps.GameState.factions) do
        if faction.alive and faction.id ~= deps.GameState.playerFactionId then
            local result = deps.AIManager.processAI(deps.GameState, faction.id, monthIndex, lod, t, StaggeredAI)
            if result then
                factionStats.executed = factionStats.executed + result.executed
                factionStats.skipped = factionStats.skipped + result.skipped
                factionStats.emergency = factionStats.emergency + result.emergency
                for name, ms in pairs(result.necessary or {}) do
                    necessary[name] = (necessary[name] or 0) + ms
                end
                for name, detail in pairs(result.channels or {}) do
                    local sum = channels[name] or { executed = 0, skipped = 0, emergency = 0, cpuMs = 0 }
                    channels[name] = sum
                    for key, value in pairs(detail) do sum[key] = sum[key] + value end
                end
            end
        end
        MonthWork.checkpoint("faction.complete")
    end
    local necessaryParts = {}
    -- 只剩真正每月必做的项；peace/appoint/conduct-war 已改走 LOD，
    -- 它们的时间和执行次数看下面的 [FactionLOD] 行。
    for _, name in ipairs({ "prepare", "war-preparation" }) do
        necessaryParts[#necessaryParts + 1] = string.format("%s=%.2fms", name, necessary[name] or 0)
    end
    if VERBOSE_SEG_LOG then
        print("[FactionNecessary] " .. table.concat(necessaryParts, " "))
        do
            local MS = require("systems.MilitarySystem")
            local off = MS.offensiveProfile
            if off then
                print(string.format("[OffensiveSplit] 出征%d次 领地=%.1fms 前线=%.1fms 补给=%.1fms 早退%d",
                    off.calls or 0, off.controlled or 0, off.frontier or 0, off.supply or 0, off.early or 0))
                MS.offensiveProfile = {}
            end
        end
        do
            local AI = deps.AIManager
            local pr = AI and AI.profile
            if pr and pr["prep.biMs"] then
                print(string.format("[WarPrepBI] BorderIntel合计=%.1fms 调用%d次 宣战=%.1fms/%d次",
                    pr["prep.biMs"], pr["prep.biCalls"] or 0,
                    pr["prep.declareMs"] or 0, pr["prep.declareN"] or 0))
                pr["prep.biMs"], pr["prep.biCalls"] = nil, nil
                pr["prep.declareMs"], pr["prep.declareN"] = nil, nil
            end
        end
        -- 🔴 2026-11-18：补上 appoint / appoint-local（新纳入 LOD 的两项）。
        --   原来只打 4 个硬编码通道，新加的看不到执行/跳过次数，没法验证降频是否生效。
        for _, name in ipairs({ "strategy", "diplomacy", "build", "policy", "appoint", "appoint-local",
                                "peace", "conduct-war" }) do
            local detail = channels["faction." .. name]
            if detail then
                print(string.format("[FactionLOD] %s 检查%d/跳过%d/应急%d CPU=%.2fms",
                    name, detail.executed, detail.skipped, detail.emergency, detail.cpuMs))
            end
        end
        print(string.format("[SimulationLOD:v1] %s-%02d 人物计划检查%d/跳过%d/应急%d 社交检查%d/跳过%d；国家检查%d/跳过%d/应急%d；周期1/3/6月，必要事务每月",
            tostring(t.year), t.month, personStats.planChecks or 0, personStats.planSkipped or 0,
            personStats.emergencyChecks or 0, personStats.socialChecks or 0, personStats.socialSkipped or 0,
            factionStats.executed, factionStats.skipped, factionStats.emergency))
        -- 🔴 2026-11-17：appoint-local 的**月度汇总**（原来只在单国 ≥20ms 时打印，
        --   而实测每国都小、累积 33ms，于是从不输出 —— 诊断等于不存在）。
        do
            local AI = deps.AIManager
            local sp = AI and AI.profile and AI.profile.split_
            if sp and sp.total > 0 then
                print(string.format(
                    "[AppointLocalSplit] 全月合计 空缺=%.1f 已任=%.1f 建池=%.1f 填充=%.1f 郡县=%.1f 总计=%.1fms",
                    sp.vacancy, sp.serving, sp.pool, sp.fill, sp.cmd, sp.total))
                AI.profile.split_ = nil
            end
        end
    end

    seg("征兵计数")
    -- 4. Reset monthly recruitment counters
    if deps.GameState.recruitedThisMonth then
        for k in pairs(deps.GameState.recruitedThisMonth) do
            deps.GameState.recruitedThisMonth[k] = nil
        end
    end

    seg("变法")
    -- 5. 变法副作用（稳定惩罚倒计时）
    --   模块可关闭（模组 100008）：关掉后整段跳过（PolicySystem 也会返回空代理，双保险）
    if Features.on("policy") then
        deps.PolicySystem.processMonthly(deps.GameState)
    end

    seg("科技")
    -- 5.5 科技系统（2026-09-16）：推进研究进度 / AI 开新研究
    --   模块可关闭（模组 100004）：关掉后整段跳过，科技加成按"没有"处理。
    if Features.on("tech") then
        local Tech = require("systems.TechSystem")
        Tech.monthlyTick(deps.GameState)
        local techProfile = Tech.getLastProfile and Tech.getLastProfile()
        if techProfile and techProfile.cpuMs >= MONTH_PERF_LOG_MS then
            if VERBOSE_SEG_LOG then
                print(string.format("[TechDetail] 注册=%.1fms 研究=%.1fms 候选=%.1fms 评分=%.1fms 国家%d",
                    techProfile.registrationMs or 0, techProfile.researchMs or 0, techProfile.candidateMs or 0,
                    techProfile.scoreMs or 0, techProfile.factions or 0))
            end
        end
        -- 🔴 2026-11-18：科技降频统计。单独打，因为 tech 段通常 <40ms 进不了上面的分支。
        if VERBOSE_SEG_LOG and techProfile and techProfile.lodRun then
            print(string.format("[TechLOD] 开题判定%d/跳过%d 间隔%d月 CPU=%.2fms（候选=%.2f 评分=%.2f 研究=%.2f）",
                techProfile.lodRun or 0, techProfile.lodSkip or 0, techProfile.interval or 1,
                techProfile.cpuMs or 0, techProfile.candidateMs or 0, techProfile.scoreMs or 0,
                techProfile.researchMs or 0))
        end
    end

    seg("战争推进")
    -- 每月让交战各方继续向前线集结/推进（2026-09-17）：
    -- 宣战那一刻只走一步，内陆的兵要一个月一个月地往前挪，否则还是"只有边境在打"。
    do
        local WarSystem = require("systems.WarSystem")
        local MilitarySystem = require("systems.MilitarySystem")
        local seen = {}
        for _, w in ipairs(WarSystem.getWars(deps.GameState)) do
            -- 🗑 2026-10-27 删除 [WarDBG] 调试块（用户反馈"月末会卡一下"）：
            --   原代码每场战争都全图遍历 2457 个省数 occupiedBy，只为打一行调试日志。
            --   战争多时 = 上百次全图扫描/月。这是纯调试残留，不是玩法逻辑。
            for _, fid in ipairs({ w.aId, w.dId }) do
                if not seen[fid] then
                    seen[fid] = true
                    MilitarySystem.launchOffensive(deps.GameState, fid)
                end
            end
        end
    end

    seg("胜负判定")
    -- 6. Check victory/defeat conditions
    deps.checkGameOver()

    seg("核心")
    -- 6.6 核心系统（2026-09-16）：占有满 3 年得核心 / 失地满 100 年过期 / 每省最多 5 个
    require("systems.CoreSystem").processMonthly(deps.GameState)

    seg("事件")
    -- 7. 事件系统（2026-09-13）：抽事件 + 临时修正到期
    --    （抽到的事件只进队列，由界面弹窗；玩家选完才应用效果）
    --    模块可关闭（模组 100012）：关掉后整段跳过（EventSystem 也会返回空代理，双保险）
    if Features.on("events") then
        require("systems.EventSystem").processMonthly(deps.GameState)
    end

    seg("月钩子")
    -- 8. 脚本钩子（2026-09-13）：给"每月"开一个口子（资源/事件/将来的模组挂这里）
    require("systems.Hooks").fire("month", { gameState = deps.GameState, time = t })

    -- 9. 退出批量模式 + 统一 reconcile（2026-10-20 性能）
    --   计数式：只有减到 0（即本层是最外层）才真正 reconcile 一次。
    seg("批量结算")
    -- 月结结束前清掉共享索引（月外调用退回旧的即时扫描语义）。
    deps.GameState._militaryIndex, deps.GameState._militaryIndexMonth = nil, nil
    if Finance.endBatch(deps.GameState) then
        local okR, errR = pcall(function() Finance.reconcile(deps.GameState) end)
        if not okR then error("月结批量reconcile失败：" .. tostring(errR)) end
    end

    seg("日错峰排期")
    do
        local tStag = MonthWork.clock()
        StaggeredAI.prepareMonth(deps.GameState, t)
        if VERBOSE_SEG_LOG then
            local st = StaggeredAI.getStatus(deps.GameState)
            local ms = (MonthWork.clock() - tStag) * 1000
            print(string.format("[StaggeredCost] 本月排期=%.1fms 累计=%.1f 事务%d 最长=%.1fms[%s]",
                ms, st.cpuMs or 0, st.transactions or 0, st.maxTaskMs or 0, tostring(st.maxTaskLabel)))
        end
    end

    -- 月结分段计时输出（2026-10-27）：只有总耗时超阈值才打印，避免每月刷屏
    do
        local now = MonthWork.clock()
        if segName_ ~= "" then
            segs_[#segs_ + 1] = { name = segName_, ms = (now - segStart_) * 1000 }
            segName_ = ""
        end
        local totalMs = (now - monthT0) * 1000
        local costs = costProfiles()
        for _, name in ipairs({ "systems.BorderIntel", "systems.FamilySystem", "systems.PersonAI" }) do
            local module = require(name)
            if module.endProfile then module.endProfile() end
        end
        lastProfile_ = { year = t.year, month = t.month, cpuMs = totalMs, segments = segs_, costs = costs }
        -- 设备档位采样：记录本月真实月结 CPU，供下一次 LOD 构造选择可选通道周期。
        do
            local okDT, DT = pcall(require, "core.DeviceTier")
            if okDT and DT and DT.record then pcall(DT.record, totalMs) end
        end
        -- 分段全量汇总（按段名累加）：定位“哪一段值得改”用，不是手机验收数据。
        if VERBOSE_SEG_LOG then
            local acc, order = {}, {}
            for _, e in ipairs(segs_) do
                if not acc[e.name] then acc[e.name] = 0; order[#order + 1] = e.name end
                acc[e.name] = acc[e.name] + e.ms
            end
            local parts = {}
            for _, name in ipairs(order) do
                parts[#parts + 1] = string.format("%s=%.1f", name, acc[name])
            end
            print("[MonthSegTotal] " .. table.concat(parts, " "))
        end
        -- 每月各一行；耗时是嵌套查询CPU，不与月结阶段耗时相加；输出在MonthWork总CPU内。
        if VERBOSE_SEG_LOG then
            local LOD = require("systems.SimulationLOD")
            local lp = LOD.getProfile and LOD.getProfile() or {}
            local bc = 0
            for _, v in pairs(lp.beginByMonth or {}) do bc = bc + v end
            print(string.format("[LODCost] 本月重建%d次 重建耗时=%.1fms 关联=%.1fms 刷新调用%d 刷新耗时=%.1fms 快照=%.1fms/%d次 战争最多%d 备战最多%d",
                bc, lp.beginMs or 0, lp.assocMs or 0, lp.refreshCalls or 0, lp.refreshMs or 0,
                lp.snapshotMs or 0, lp.snapshotCalls or 0, lp.maxWars or 0, lp.maxPreps or 0))
            if LOD.setProfiling then LOD.setProfiling(true) end
        end
        if VERBOSE_SEG_LOG then
            local PA = require("systems.PersonAI")
            local mp = PA._monthProfile
            if mp then
                print(string.format("[PersonSplit] 快照=%.1f 结算=%.1f 刷新1=%.1f 答复=%.1f 刷新2=%.1f LOD建=%.1f 职责=%.1f 决策=%.1f(候选索引=%.1f 关怀=%.1f 职业=%.1f 行动=%.1f 理由=%.1f 取任=%.1f 取家=%.1f) LOD刷=%.1f 人数=%d",
                    mp.snapshot or 0, mp.settle or 0, mp.refresh1 or 0, mp.answer or 0, mp.refresh2 or 0,
                    mp.lodBegin or 0, mp.duty or 0, mp.decide or 0,
                    (PA.profile and PA.profile.monthIndexMs or 0), (PA.profile and PA.profile.careMs or 0),
                    (PA.profile and PA.profile.professionMs or 0), (PA.profile and PA.profile.monthActMs or 0),
                    (PA.profile and PA.profile.monthReasonMs or 0),
                    (PA.profile and PA.profile.monthTaskMs or 0), (PA.profile and PA.profile.monthHomeMs or 0),
                    mp.lodRefresh or 0, mp.activeCount or 0))
            end
        end
        for _, name in ipairs(VERBOSE_SEG_LOG and { "border", "house", "person" } or {}) do
            local profile = costs[name]
            if profile then
                local parts = {}
                for key, value in pairs(profile) do
                    if type(value) == "number" then
                        parts[#parts + 1] = key .. "=" .. string.format("%.3f", value)
                    end
                end
                table.sort(parts)
                print("[QueryCost:v1] " .. name .. " " .. table.concat(parts, " "))
            end
        end
        if VERBOSE_SEG_LOG and totalMs >= MONTH_PERF_LOG_MS then
            -- 排名用副本，保留profile的实际执行顺序，方便核对阶段边界。
            local ranked = {}
            for i, entry in ipairs(segs_) do ranked[i] = entry end
            table.sort(ranked, function(a, b) return a.ms > b.ms end)
            local parts = {}
            for i = 1, math.min(6, #ranked) do
                parts[#parts + 1] = string.format("%s=%.0fms", ranked[i].name, ranked[i].ms)
            end
            print(string.format("[MonthPerf] %s-%02d CPU总计 %.0fms ｜ 最慢：%s",
                tostring(t.year), t.month, totalMs, table.concat(parts, " ")))
        end
    end

    -- Debug log（无势力模式不显示势力资源）
    local pf = VERBOSE_SEG_LOG and deps.GameState.getPlayerFaction()
    if pf then
        print("[Month] " .. deps.TimeSystem.formatDate()
            .. " | 金:" .. math.floor(pf.gold)
            .. " 粟:" .. math.floor(pf.food)
            .. " 兵:" .. pf.armySize)
    end
end


--- 注入 main.lua 的模块级依赖
---@param t table { GameState, TimeSystem, EconomySystem, DiplomacySystem, AIManager, PolicySystem, checkGameOver }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

--- 挂回全局 OnNewMonth（main.lua 与 TimeSystem.on("month") 都直接调它）
function M.request(t)
    assert(not MonthWork.isPending(), "拒绝重入月结请求")
    local captured = { year = t.year, month = t.month, day = t.day, hour = t.hour }
    MonthWork.start(tostring(t.year) .. "-" .. tostring(t.month), function() M.onNewMonth(captured) end)
end

function M.install()
    _G.OnNewMonth = M.request
end

return M
