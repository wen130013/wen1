-- ============================================================================
-- 春秋霸业 - AI 决策管理器
-- ai/AIManager.lua
--
-- 负责：AI 势力每月决策（宣战/求和/外交/征兵/调军）
-- 从 DiplomacySystem 中提取，保持职责单一
-- 依赖：config.GameConfig, data.Factions, data.Provinces, systems.DiplomacySystem
-- ============================================================================

local GameConfig      = require("config.GameConfig")
local Factions        = require("data.Factions")
local Provinces       = require("data.Provinces")
local DiplomacySystem = require("systems.DiplomacySystem")
local MilitarySystem  = require("systems.MilitarySystem")

local AIManager = {}
local MonthWork = require("core.MonthWork")

-- 临时诊断开关（2026-11-11）：appoint-local 子项耗时分解。排查完置 false。
AIManager.DEBUG_SPLIT = true

-- 模块级惰性解析：月结热路径（每国、每邻国）不再重复 pcall(require)。
-- 解析失败时保持 nil 并下次重试，与原来“每次调用都 pcall”的兜底语义等价。
local modCache_ = {}
local function lazyModule(name)
    local m = modCache_[name]
    if m then return m end
    local ok, mod = pcall(require, name)
    if ok then modCache_[name] = mod; return mod end
    return nil
end

-- =========================================================================
-- 常量快捷引用
-- =========================================================================
local DIP = GameConfig.Diplomacy
local AI  = GameConfig.AI

-- =========================================================================
-- AI 人格阈值配置
-- =========================================================================
-- 攻击实力比阈值：超过此比率时AI才考虑宣战
-- 攻击概率：满足实力比后每月宣战的概率
-- 人格参数（2026-09-17 调整：宣战概率整体 ÷6 —— 用户："他怎么经常在打仗"）
--   原来是"每月 35% 概率宣战" → 平均 3 个月就打一仗；现在霸者也只有 6%，
--   加上停战期 5 年（EU4 的 truce）与"关系≥0 不打"的门槛，战争变成稀罕事。
--
-- 2026-10-17：加 warMultiplier（性格好战系数，照 EU4 easy_war_chance_multiplier）。
--   原门槛是"关系必须<0"且关系永远回 0 → AI 从不宣战。修门槛为 <-30 后，
--   由 warMultiplier 拉开性格差异：掠夺最凶，求存最怂（欺软怕硬之外的"性格"维度）。
local AI_PERSONALITY = {
    ["霸者"] = {
        boldness      = 65,    -- 胆量 0~100（2026-10-25，CK3 思路）
        attackRatio   = 1.5,   -- 实力比 > 1.5 就考虑进攻
        attackChance  = 0.06,  -- 满足条件时 6% 概率宣战（原 35%）
        warMultiplier = 1.2,   -- 好战系数：霸者略高于基准
        peaceRatio    = 0.5,   -- 实力比 < 0.5 才考虑求和
        peaceChance   = 0.3,   -- 求和概率较低（不轻易认输）
        improveChance = 0.05,  -- 很少主动改善关系
    },
    ["守成"] = {
        boldness      = 30,    -- 胆量：守好自己
        attackRatio   = 2.0,   -- 只攻击非常弱的邻国
        attackChance  = 0.03,  -- 概率较低（原 20%）
        warMultiplier = 1.0,   -- 基准
        peaceRatio    = 0.7,   -- 较早考虑求和
        peaceChance   = 0.6,   -- 比较愿意求和
        improveChance = 0.2,   -- 偶尔改善关系
    },
    ["求存"] = {
        boldness      = 20,    -- 胆量：最怂
        attackRatio   = 2.5,   -- 只在绝对优势时进攻（几乎不会）
        attackChance  = 0.02,  -- 极低概率（原 10%）
        warMultiplier = 0.6,   -- 最怂：低于基准
        peaceRatio    = 0.8,   -- 稍有劣势就求和
        peaceChance   = 0.8,   -- 非常愿意求和
        improveChance = 0.4,   -- 经常改善关系（结交强者）
    },
    ["商贾"] = {
        boldness      = 25,    -- 胆量：偏保守
        attackRatio   = 2.0,   -- 不主动进攻，除非对方极弱
        attackChance  = 0.02,  -- 很低概率（原 10%）
        warMultiplier = 0.7,   -- 偏保守
        peaceRatio    = 0.7,   -- 较早求和
        peaceChance   = 0.7,   -- 愿意求和
        improveChance = 0.35,  -- 经常改善关系
    },
    ["掠夺"] = {
        boldness      = 85,    -- 胆量：见谁打谁
        attackRatio   = 1.2,   -- 稍有优势就进攻（蛮族好战）
        attackChance  = 0.08,  -- 最高的一档也只有 8%（原 45%）
        warMultiplier = 1.5,   -- 最凶：高于基准
        peaceRatio    = 0.4,   -- 只有大幅劣势时才求和
        peaceChance   = 0.2,   -- 很少求和
        improveChance = 0.02,  -- 几乎不改善关系
    },
}

local DEFAULT_PERSONALITY = AI_PERSONALITY["守成"]

-- =========================================================================
-- 内部工具函数
-- =========================================================================

--- 获取势力名称（容错）
---@param factionId number
---@return string
local function factionName(factionId)
    local f = Factions.getById(factionId)
    return f and f.fullName or ("势力#" .. tostring(factionId))
end

--- 判断势力是否存活
---@param gameState table
---@param factionId number
---@return boolean
local function isFactionAlive(gameState, factionId)
    local f = gameState.factions[factionId]
    if not f then return false end
    if f.alive == false then return false end

    -- Use reverse index when available
    if gameState.factionProvinces and gameState.factionProvinces[factionId] then
        return #gameState.factionProvinces[factionId] > 0
    end
    return f.provinces and #f.provinces > 0
end

--- 计算势力的综合军事实力
---@param gameState table
---@param factionId number
---@return number strength
local function calcStrength(gameState, factionId)
    local f = gameState.factions[factionId]
    if not f then return 0 end

    local armySize = f.armySize or 0
    local population = 0
    local provinceCount = 0

    -- Use reverse index when available, fallback to f.provinces
    local provList = f.provinces
    if gameState.factionProvinces and gameState.factionProvinces[factionId] then
        provList = gameState.factionProvinces[factionId]
    end

    for _, pid in ipairs(provList) do
        local prov = Provinces.byId[pid]
        if prov then
            population = population + (prov.population or 0)
        end
        provinceCount = provinceCount + 1
        MonthWork.checkpoint("faction.strength")
    end

    -- ⚠️ 与 DiplomacySystem.calcStrength 同一个公式，改一处必须改另一处
    --   （2026-09-17 重新配平：兵力 ÷5 后，原来的 `省数×1000`/`人口/10` 会盖过军队本身）
    return armySize + population / 100 + provinceCount * 100
end

--- 获取势力的所有邻国ID列表
---@param gameState table
---@param factionId number
---@return table neighborFactionIds
local function getNeighborFactions(gameState, factionId)
    local f = gameState.factions[factionId]
    if not f then return {} end

    local provList = f.provinces
    if gameState.factionProvinces and gameState.factionProvinces[factionId] then
        provList = gameState.factionProvinces[factionId]
    end
    local seen = {}
    local result = {}
    for _, pid in ipairs(provList) do
        local prov = Provinces.byId[pid]
        if prov and prov.neighbors then
            for _, nid in ipairs(prov.neighbors) do
                local ownerFid
                if gameState.provinces and gameState.provinces[nid] then
                    ownerFid = gameState.provinces[nid].ownerId
                else
                    ownerFid = Factions.getFactionByProvince(nid)
                end
                if ownerFid and ownerFid ~= factionId and not seen[ownerFid] then
                    seen[ownerFid] = true
                    result[#result + 1] = ownerFid
                end
            end
        end
        MonthWork.checkpoint("faction.neighbors")
    end
    return result
end

--- 获取AI人格配置
---@param gameState table
---@param factionId number
---@return table personality
local function getPersonality(gameState, factionId)
    local f = gameState.factions[factionId]
    if not f then return DEFAULT_PERSONALITY end
    return AI_PERSONALITY[f.aiPersonality] or DEFAULT_PERSONALITY
end

--- 向游戏日志追加一条消息
---@param gameState table
---@param msg string
local function addLog(gameState, msg)
    if gameState.addMessage then
        gameState.addMessage(msg, "ai")
    end
end

-- =========================================================================
-- AI 决策子模块
-- =========================================================================

--- AI 处理当前正在进行的战争（考虑求和）
---@param gameState table
---@param factionId number
---@param personality table
local function aiHandleWars(gameState, factionId, personality)
    local myStr = calcStrength(gameState, factionId)
    local WarSystem = lazyModule("systems.WarSystem")
    local TimeSystem = lazyModule("core.TimeSystem")
    local c = AI or {}
    local loseScore   = c.PEACE_LOSE_SCORE or -30     -- 分数低于此 = 我在输 → 求和
    local staggerChance = c.PEACE_STAGGER_CHANCE or 0.03  -- 僵持期每月白和概率
    local fatigueMonths = c.PEACE_FATIGUE_MONTHS or 36    -- 拖这么久后白和概率翻倍

    -- 🔴 2026-11-18：直接遍历**本国的战争**，不再遍历全部势力去问 isAtWar。
    --   原来 24 国 × 每月 = 24 次 isAtWar + 每次都要 getRelation；
    --   战争月实测这条通道 32ms（4 次执行）。getWarsFor 一次就能拿到全部对手。
    --   WarSystem 不可用时退回旧的全势力扫描，保持原有兜底语义。
    local enemies = nil
    if WarSystem and WarSystem.getWarsFor then
        enemies = {}
        for _, w in ipairs(WarSystem.getWarsFor(gameState, factionId)) do
            enemies[#enemies + 1] = w.enemyId
        end
    end
    local fidList
    if enemies then
        fidList = enemies
    else
        fidList = {}
        for fid in pairs(gameState.factions) do
            if fid ~= factionId and isFactionAlive(gameState, fid)
                and DiplomacySystem.isAtWar(gameState, factionId, fid) then
                fidList[#fidList + 1] = fid
            end
        end
    end

    for _, fid in ipairs(fidList) do
        local f = gameState.factions[fid]
        if f and isFactionAlive(gameState, fid) then
            local wantPeace = false
            local reason = ""

            if WarSystem and WarSystem.getScore then
                -- 2026-10-26（用户："我记得我们有战争分数"）：
                --   原来只看兵力比（ratio < peaceRatio）→ 势均力敌时谁也不求和，
                --   战争可以无限拖（实测 60/60 个月都有战争）。
                --   改成**看战争分数**：
                --     分数 < -30（在输）→ 按性格概率求和
                --     分数在 ±30 之间（僵持）→ 每月小概率白和，拖久了翻倍
                --     分数 > +30（在赢）→ 不主动求和，继续打
                local war = WarSystem.findWar(gameState, factionId, fid)
                local myScore = war and WarSystem.getScore(gameState, war, factionId) or 0

                if myScore <= loseScore then
                    -- 在输：按性格的求和意愿
                    if math.random() < personality.peaceChance then
                        wantPeace, reason = true, string.format("战况不利（%d 分）", math.floor(myScore))
                    end
                elseif myScore > -loseScore then
                    -- 在赢：不求和（想拿更多）
                else
                    -- 僵持：小概率白和；拖久了概率加倍
                    --   用 war.startedAt（year*12+month，startWar 时写入）算持续月数，
                    --   不新增字段。
                    --   ⚠️ 2026-10-26：白和必须等仗打起来（MIN_MONTHS），
                    --      否则刚宣战就白和 → 军队还没到仗就结束了（诊断实测）。
                    local ch = staggerChance
                    local months = 0
                    if war and war.startedAt then
                        if TimeSystem and TimeSystem.getTime then
                            local y, m = TimeSystem.getTime()
                            if type(y) == "number" then
                                months = math.max(0, (y * 12 + (tonumber(m) or 1)) - war.startedAt)
                            end
                        end
                    end
                    if months >= fatigueMonths then ch = ch * 2 end
                    -- 未满最短作战期 → 不提白和（给军队时间到达并开打）
                    if months < (c.PEACE_MIN_MONTHS or 6) then ch = 0 end
                    if ch > 0 and math.random() < ch then
                        wantPeace, reason = true, string.format("久战不下（%d 分，%d 月）",
                            math.floor(myScore), months)
                    end
                end
            else
                -- 兜底：WarSystem 不可用时退回旧的兵力比判定
                local enemyStr = calcStrength(gameState, fid)
                local ratio = enemyStr > 0 and (myStr / enemyStr) or 1
                if ratio < personality.peaceRatio then
                    if math.random() < personality.peaceChance then
                        wantPeace, reason = true, "兵力劣势"
                    end
                end
            end

            if wantPeace then
                local ok, res = DiplomacySystem.proposePeace(gameState, factionId, fid)
                if ok and res then
                    print(string.format("[AI] %s 与 %s 议和（%s）",
                        tostring(gameState.factions[factionId] and gameState.factions[factionId].name),
                        tostring(f.name), reason))
                end
            end
        end
        MonthWork.checkpoint("faction.peace")
    end
end

--- AI 评估是否对邻国宣战
---@param gameState table
---@param factionId number
---@param personality table
local function aiEvaluateWar(gameState, factionId, personality, t)
    local tHead = MonthWork.clock()
    -- 每次评估重新取情报上下文，不跨评估/跨月复用（世界可能已变）。
    local BIPRE = lazyModule("systems.BorderIntel")
    if BIPRE then BIPRE._evalCtx = nil end
    local myStr = calcStrength(gameState, factionId)
    local neighbors = getNeighborFactions(gameState, factionId)
    AIManager.profile = AIManager.profile or {}
    AIManager.profile["strategy.head"] = (AIManager.profile["strategy.head"] or 0)
        + (MonthWork.clock() - tHead) * 1000
    AIManager.profile["strategy.calls"] = (AIManager.profile["strategy.calls"] or 0) + 1
    AIManager.profile["strategy.neighbors"] = (AIManager.profile["strategy.neighbors"] or 0) + #neighbors

    -- 2026-10-25 接入宣战理由（CK3 思路，用户："按 CK3 思路改，宣战理由+性格胆量"）
    --   旧逻辑：关系 < -30 才打。但关系只会向 0 回归、没有强力负向来源
    --     → 46 对邻国 0 对满足 → AI 60 个月不开一枪，性格配置形同虚设。
    --   新逻辑：
    --     能否打 = 有宣战理由（CB 分 ≥ MIN_SCORE）+ 实力够（ratio > attackRatio）
    --     多想打 = CB 分 × 性格胆量 × 玩家侵略度，**上限 WAR_CHANCE_CAP**
    --   ⚠️ 关系不再是硬门槛，而是 CB 评分里的一项（宿敌 +0.35）。
    local CBcfg = GameConfig.CasusBelli or {}
    local CB = lazyModule("systems.CasusBelli")
    local boldness = personality.boldness or 30
    local minScore = CBcfg.MIN_SCORE or 0.25
    local cap = CBcfg.WAR_CHANCE_CAP or 0.50

    for _, nid in ipairs(neighbors) do
        if isFactionAlive(gameState, nid) then
            local canWar = DiplomacySystem.canDeclareWar(gameState, factionId, nid)
            if canWar then
                -- 2026-10-27（用户第 1 步）：实力对比改成**边境可见兵力**。
                --   原来 calcStrength 是全国总兵力 + 人口 + 省数 —— 跟"兵摆在哪"无关，
                --   玩家把兵调离边境，AI 的判断毫无变化（用户："这样是不是太远了"）。
                --   现在：
                --     分子 = 自己边境可动员兵力（首都 + 接壤省驻军 + 在途一半）
                --     分母 = 该对手在**自己视野内**能看见的兵力
                --   看不见对手（fog 下且不接壤）→ ratio = nil，按"不确定"处理，
                --   绝不把"看不见"当成"很弱"（否则藏兵反而必被打）。
                local BI = BIPRE
                local ratio, myBorder, theirSeen = nil, 0, 0
                local tRatio = MonthWork.clock()
                if BI then
                    -- 同一国家评估多个邻国时，“本方边境兵力 + 各国可见兵力”只需算一次。
                    BI._evalCtx = BI._evalCtx or {}
                    local ctx = BI._evalCtx[factionId]
                    if not ctx or ctx.gs ~= gameState then
                        -- 传 month：无迷雾时复用共享聚合（同 aiAdvanceWarPrep 的理由）
                        local _mt = t and t.year and t.month and (t.year * 12 + t.month) or nil
                        ctx = BI.prepare(gameState, factionId, _mt)
                        BI._evalCtx[factionId] = ctx
                        ctx.gs = gameState
                    end
                    ratio, myBorder, theirSeen = BI.ratioFrom(ctx, gameState, factionId, nid)
                end
                AIManager.profile = AIManager.profile or {}
                AIManager.profile["strategy.ratio"] = (AIManager.profile["strategy.ratio"] or 0)
                    + (MonthWork.clock() - tRatio) * 1000
                if ratio == nil then
                    -- BorderIntel 不可用时的兜底：退回旧口径，不让 AI 完全停摆
                    local neighborStr = calcStrength(gameState, nid)
                    ratio = neighborStr > 0 and (myStr / neighborStr) or 0
                    myBorder, theirSeen = myStr, neighborStr
                end

                -- ① 实力门槛（保留）：不打没把握的仗
                if ratio > personality.attackRatio then
                    -- ② 宣战理由（新）：没有理由就不打
                    local cbScore = 0.0
                    local tCB = MonthWork.clock()
                    if CB and CB.evaluate then
                        cbScore = CB.evaluate(gameState, factionId, nid) or 0.0
                    else
                        -- 兜底：CB 模块不可用时退回旧的关系门槛（不让 AI 完全停摆）
                        local relValue = DiplomacySystem.getRelationValue(gameState, factionId, nid)
                        cbScore = (relValue < (AI.DECLARE_WAR_MAX_RELATION or -30)) and 0.5 or 0.0
                    end
                    AIManager.profile = AIManager.profile or {}
                    AIManager.profile["strategy.cb"] = (AIManager.profile["strategy.cb"] or 0)
                        + (MonthWork.clock() - tCB) * 1000

                    if cbScore >= minScore then
                        -- ③ 多想打 = 理由充分度 × 胆量 × 玩家侵略度
                        local chance = cbScore * (boldness / 100)
                        chance = chance * (AIManager.aggressionMultiplier(gameState) or 1.0)
                        if chance > cap then chance = cap end
                        if chance < 0 then chance = 0 end

                        if math.random() < chance then
                            -- 2026-10-27（用户第 2 步）：**不立刻宣战**，先进备战期。
                            --   理由：玩家要能"看到预警 → 赶紧召兵 → 对方放弃"。
                            --   若这里直接 declareWar，玩家永远来不及反应。
                            --   备战逻辑见 systems/WarWarning.lua。
                            local WW = lazyModule("systems.WarWarning")
                            local prepMonths = AI.WAR_PREP_MONTHS or 4
                            if WW and prepMonths > 0 then
                                gameState.warPrep = gameState.warPrep or {}
                                local key = tostring(factionId) .. ">" .. tostring(nid)
                                if not gameState.warPrep[key] then
                                    local entry = {
                                        attackerId = factionId,
                                        targetId = nid,
                                        monthsLeft = prepMonths,
                                        ratioAtStart = ratio,
                                        startedAt = gameState.currentMonth or 0,
                                    }
                                    gameState.warPrep[key] = entry
                                    print(string.format("[AI] %s 开始备战，目标 %s（预计 %d 个月，理由 %.2f，兵力比 %.2f）",
                                        tostring(gameState.factions[factionId] and gameState.factions[factionId].name),
                                        tostring(gameState.factions[nid] and gameState.factions[nid].name),
                                        prepMonths, cbScore, ratio))
                                    -- 目标是玩家 → 立刻推预警（CK3 式"有人正在密谋对你不利"）
                                    if WW.notifyStart then WW.notifyStart(gameState, entry) end
                                end
                                return  -- 每回合最多备战一次
                            end
                            print(string.format("[AI] %s 宣战 %s（理由 %.2f，胆量 %d，概率 %.0f%%）",
                                tostring(gameState.factions[factionId] and gameState.factions[factionId].name),
                                tostring(gameState.factions[nid] and gameState.factions[nid].name),
                                cbScore, boldness, chance * 100))
                            DiplomacySystem.declareWar(gameState, factionId, nid)
                            return  -- 每回合最多宣一次战
                        end
                    end
                end
            end
        end
        MonthWork.checkpoint("faction.war-target")
    end
end

--- AI 推进自己发起的备战（2026-10-27 用户第 2 步）
---   每月做三件事：
---     ① 重新评估兵力比 —— 对手堆到 1.5 倍以上（用户增兵成功）→ 放弃
---     ② 倒计时递减
---     ③ 归零且仍占优 → 正式宣战
---   为什么是 1.5 倍：EU4/CK3 的 AI 都有"安全边际"，一点点增兵就退缩会让
---   AI 过于胆怯、战争频率崩掉；1.5 倍意味着玩家必须真的堆出压倒性兵力。
---@param gameState table
---@param factionId number
local function aiAdvanceWarPrep(gameState, factionId, t)
    local prep = gameState.warPrep
    -- ⚠️ 大多数月份没有任何备战：此时连索引/require/时间查询都不该做。
    --   原实现在空表上仍每国跑一遍 pairs + 两次 pcall(require)，这才是 233ms 的来源。
    if not prep or next(prep) == nil then return end
    local BI = lazyModule("systems.BorderIntel")
    local WW = lazyModule("systems.WarWarning")

    -- 只处理本国发起的备战：按月建一次“攻方 → 条目”索引，避免每国扫整表。
    -- ⚠️ 索引挂在模块级缓存上，不写进 gameState / warPrep（否则会被存档序列化，
    --    也会被 pairs(prep) 当成备战条目）。按月失效，战后自然重建。
    -- ⚠️ 必须用真实历法月份做索引键：gameState.currentMonth 多数时候为 nil，
    --    那样索引只建一次、永不失效，新加的备战条目会被漏掉（实测改变整局走向）。
    -- 月份由调用方传入（月结的 t），所有国家共用同一个值：
    -- 既不重复查时间，也保证索引会按月失效（不能缓存到模块级，那会永不更新）。
    local month = (t and t.year and t.month) and (t.year * 12 + t.month) or 0
    if not AIManager._prepIndex or AIManager._prepIndexMonth ~= month
        or AIManager._prepIndexState ~= gameState then
        local index = {}
        for key, e in pairs(prep) do
            if type(e) == "table" and e.attackerId then
                local bucket = index[e.attackerId]
                if not bucket then bucket = {}; index[e.attackerId] = bucket end
                bucket[#bucket + 1] = { key = key, entry = e }
            end
        end
        AIManager._prepIndex, AIManager._prepIndexMonth = index, month
        AIManager._prepIndexState = gameState
    end
    local mine = AIManager._prepIndex[factionId]
    if not mine then return end
    -- 同月同国的多条备战共用一次 prepare（本方边境兵力 + 各国可见兵力只需算一次）。
    -- 原实现每条备战都调 BI.ratio → 每次都全图重扫一遍（1 条备战即 2 次扫描）。
    local prepCtx = nil
    if BI and #mine > 0 and BI.prepare then
        AIManager._prepCtx = AIManager._prepCtx or {}
        if AIManager._prepCtxMonth ~= month or AIManager._prepCtxState ~= gameState then
            AIManager._prepCtx, AIManager._prepCtxMonth = {}, month
            AIManager._prepCtxState = gameState
        end
        prepCtx = AIManager._prepCtx[factionId]
        if not prepCtx then
            -- 传 month：无迷雾时 BorderIntel 用共享聚合，避免每国各扫一遍全图
            --   （实测 9 个备战国 = 9 次全扫 = war-preparation 60ms）。
            local _pT = MonthWork.clock()
            prepCtx = BI.prepare(gameState, factionId, month)
            AIManager.profile = AIManager.profile or {}
            AIManager.profile["prep.biMs"] = (AIManager.profile["prep.biMs"] or 0) + (MonthWork.clock() - _pT) * 1000
            AIManager.profile["prep.biCalls"] = (AIManager.profile["prep.biCalls"] or 0) + 1
            AIManager._prepCtx[factionId] = prepCtx
        end
    end
    for _, item in ipairs(mine) do
        local key, e = item.key, item.entry
        if prep[key] == e then
            local target = gameState.factions[e.targetId]
            -- 目标没了 / 已经打起来了 / 结盟了 → 清掉
            if not target or target.alive == false
                or DiplomacySystem.isAtWar(gameState, factionId, e.targetId)
                or DiplomacySystem.isAlly(gameState, factionId, e.targetId) then
                prep[key] = nil
            else
                -- ① 重新评估
                --   ratio = 我方边境可动员 / 对方可见兵力。
                --   ⚠️ 方向：**对方堆兵 → 分母变大 → ratio 下降** → 我方优势缩水。
                --   阈值：ratio 掉到"当初的 1/cancelRatio"以下（默认 1.5 → 约 67%）→ 放弃。
                --   （第一版把方向写反了，BorderIntelProbe 抓到 1 FAIL 后修正。）
                local giveUp = false
                if BI then
                    -- 注意：ratioFrom 返回 nil 表示“情报不足”，不能用 and/or 回退，
                    -- 否则 nil 会触发又一次全图扫描。
                    local nowRatio
                    if prepCtx then
                        nowRatio = BI.ratioFrom(prepCtx, gameState, factionId, e.targetId)
                    else
                        nowRatio = BI.ratio(gameState, factionId, e.targetId)
                    end
                    if nowRatio == nil then
                        -- 看不见对手了（对方把兵撤进迷雾）→ 不确定，继续等
                    elseif WW and WW.shouldGiveUp then
                        giveUp = WW.shouldGiveUp(e, nowRatio)
                    end
                end
                if giveUp then
                    prep[key] = nil
                    print(string.format("[AI] %s 放弃对 %s 的开战计划（对方增兵，已无胜算）",
                        tostring(gameState.factions[factionId] and gameState.factions[factionId].name),
                        tostring(target.name)))
                    -- 目标是玩家 → 告诉他"你把他吓退了"
                    if WW and WW.notifyGiveUp then WW.notifyGiveUp(gameState, e) end
                else
                    -- ② 倒计时
                    e.monthsLeft = (e.monthsLeft or 0) - 1
                    -- 进度提醒（每 N 个月一条，避免刷屏）
                    if WW and WW.notifyProgress then WW.notifyProgress(gameState, e) end
                    -- ③ 到期 → 宣战
                    if e.monthsLeft <= 0 then
                        prep[key] = nil
                        if DiplomacySystem.canDeclareWar(gameState, factionId, e.targetId) then
                            print(string.format("[AI] %s 备战期满，正式宣战 %s",
                                tostring(gameState.factions[factionId] and gameState.factions[factionId].name),
                                tostring(target.name)))
                            local _dT = MonthWork.clock()
                            DiplomacySystem.declareWar(gameState, factionId, e.targetId)
                            AIManager.profile = AIManager.profile or {}
                            AIManager.profile["prep.declareMs"] = (AIManager.profile["prep.declareMs"] or 0)
                                + (MonthWork.clock() - _dT) * 1000
                            AIManager.profile["prep.declareN"] = (AIManager.profile["prep.declareN"] or 0) + 1
                        end
                    end
                end
            end
        end
        MonthWork.checkpoint("faction.war-preparation")
    end
end

--- AI 考虑改善关系
---@param gameState table
---@param factionId number
---@param personality table
local function aiImproveRelations(gameState, factionId, personality)
    if math.random() > personality.improveChance then
        return
    end

    local neighbors = getNeighborFactions(gameState, factionId)
    if #neighbors == 0 then return end

    local bestTarget = nil
    local bestStr = 0
    for _, nid in ipairs(neighbors) do
        if not DiplomacySystem.isAtWar(gameState, factionId, nid) then
            local relValue = DiplomacySystem.getRelationValue(gameState, factionId, nid)
            if relValue < DIP.MAX_RELATION then
                local str = calcStrength(gameState, nid)
                if str > bestStr then
                    bestStr = str
                    bestTarget = nid
                end
            end
        end
        MonthWork.checkpoint("faction.relation-target")
    end

    if bestTarget then
        DiplomacySystem.improveRelation(gameState, factionId, bestTarget)
    end
end

--- AI 征兵决策（2026-08-31 修复：征到的兵落入首都/首省驻军，
--- 否则兵力永远停留在国家池，AI 无兵可调）
---@param gameState table
---@param factionId number
local function aiRecruit(gameState, factionId)
    local f = gameState.factions[factionId]
    if not f then return end

    -- 节制 A：冷却（2026-09-17 用户："招出军队速度也太频繁了"）
    --   原来每月都可能征 → 兵力无限滚雪球；现在两次征兵至少隔 RECRUIT_COOLDOWN 个月
    if (f.recruitCooldown or 0) > 0 then
        f.recruitCooldown = f.recruitCooldown - 1
        return
    end

    -- 节制 B：兵力上限（EU4 force limit）—— 国家能养的兵 = 领土名额 + 人口加成
    --   2026-10-26：改用 MilitarySystem.forceLimit，与玩家、补员共用同一条线。
    local armyCap = MilitarySystem.forceLimit(gameState, f)
    if armyCap <= 0 then return end

    -- 目标兵力（2026-10-18 照 EU4）：**主动按国力养兵**，不再"比邻居弱才征兵"。
    --   旧逻辑 `RECRUIT_THRESHOLD`（实力不到邻居一半才征）会让实力接近的国家永不扩军，
    --   兵力停在初始值 → 实力比永远够不到宣战门槛 → AI 永不扩张（新世界 82 国实测 20 年只灭 2 国）。
    --   EU4：和平期养到 force limit 的约 50–70%，一开战就扩到满额甚至超限。
    --     （来源：eu4.paradoxwikis.com/Force_limit、/Defines；社区实测和平期 50–70%）
    local atWar = false
    for fid in pairs(gameState.factions) do
        if fid ~= factionId and isFactionAlive(gameState, fid)
            and DiplomacySystem.isAtWar(gameState, factionId, fid) then
            atWar = true
            break
        end
    end
    local target = atWar and armyCap
        or math.floor(armyCap * (AI.PEACE_ARMY_RATIO or 0.6))
    if (f.armySize or 0) >= target then return end

    -- 玩家、AI、自动补员共用兵源与费用规则；只从脱战且仍受控制的本国省征召。
    local provList = f.provinces or {}
    local wanted = math.min(GameConfig.Military.RECRUIT_BATCH,
        MilitarySystem.recruitRoom(gameState, f))
    if wanted <= 0 then return end
    local candidates = {}
    if f.capitalId then candidates[#candidates + 1] = f.capitalId end
    for _, pid in ipairs(provList) do
        if pid ~= f.capitalId then candidates[#candidates + 1] = pid end
    end
    for _, pid in ipairs(candidates) do
        if MilitarySystem.canRecruitIn(gameState, factionId, pid) then
            local ok, count = MilitarySystem.recruit(gameState, factionId, pid, wanted)
            if ok then
                f.recruitCooldown = AI.RECRUIT_COOLDOWN or 6
                addLog(gameState, factionName(factionId) .. "征兵" .. count .. "人")
                return
            end
        end
    end
end

--- AI 人物任免（2026-10-18 新增；A05"能任命合适人员"）。
---   对每个**空缺**职位，从该国可用人物里挑**该职位属性最高**的人任命。
---   照 EU4/CK3 的"按岗位需求选人"：丞相看管理、大将军看军事、御史看阴谋…
---@param gameState table
---@param factionId number
local function aiAppoint(gameState, factionId)
    local f = gameState.factions[factionId]
    if not f or not f.alive then return end
    local CS = require("systems.CharacterSystem")

    -- 可用人物：本国、活着、男性（后宫不任官职）、且**目前没有职位**
    local pool = CS.candidatesFor(gameState, factionId)
    if #pool == 0 then return end

    -- 先查出所有空缺职位。没有空缺就直接返回，省掉整轮扫描。
    local vacant = {}
    for _, post in ipairs(CS.POSTS) do
        if not CS.getHolder(gameState, factionId, post.id) then vacant[#vacant + 1] = post end
        MonthWork.checkpoint("faction.appoint-post")
    end
    if #vacant == 0 then return end

    -- 一次扫描解决（2026-11-11 优化）：
    --   原实现对每个空缺职位都把整个池扫一遍（10 岗位 × N 人 × 24 国 ≈ 数千次/月），
    --   而每个人只要和**当前每个空缺岗位的最佳值**比一次就够。
    --   结果与旧实现完全等价：同一属性下仍取最高分，并列仍取年轻者。
    ---@type table<any, {c: table, v: number}>
    local bestBy = {}
    for _, c in ipairs(pool) do
        for _, post in ipairs(vacant) do
            local v = c[post.attr] or 3
            local cur = bestBy[post.id]
            if not cur or v > cur.v or (v == cur.v and cur.c and c.age < cur.c.age) then
                bestBy[post.id] = { c = c, v = v }
            end
        end
        MonthWork.checkpoint("faction.appoint-candidate")
    end

    local available = {}
    for _, c in ipairs(pool) do available[c.id] = true end

    for _, post in ipairs(vacant) do
        local pick = bestBy[post.id]
        if not pick or not available[pick.c.id] then goto continuePost end
        local ok = CS.appoint(gameState, factionId, post.id, pick.c.id)
        if ok then
            print(string.format("[AIAppoint] %s 任命 %s 为 %s（%s=%d）",
                tostring(f.name), tostring(pick.c.name), post.name, post.attr, pick.v))
            -- 与旧实现一致：已任命的人从池里移除，后面的岗位不再考虑他。
            available[pick.c.id] = nil
        end
        ::continuePost::
    end
end

--- AI 地方官任命（2026-10-20 考课制批 5）。
---   ① 空缺县令的省 → 挑管理最高的可用人任命（复用 Finance.appoint，需国君授权）
---   ② 空缺郡守/刺史 → 挑管理/谋略最高的人（走 CommanderySystem.setHolder）
---   照 EU4/CK3"按岗位需求选人"；只在有空缺时动，不频繁换人。
---@param gameState table
---@param factionId number
local function aiAppointLocal(gameState, factionId)
    local tEntry = MonthWork.clock()
    local f = gameState.factions[factionId]
    if not f or not f.alive then return end
    local Context = require("core.PlayerContext")
    local ruler = Context.actualGovernor(gameState, factionId)
    if not ruler then return end          -- 幼主无摄政 → 无人事权
    local CS = require("systems.CharacterSystem")
    local Finance = require("systems.LocalFinance")
    local Cmd = require("systems.CommanderySystem")

    -- 先判“到底有没有空缺”：没有空缺就不必建 serving/池子（原实现每月每国全量扫）。
    -- grouping 已有缓存（非空即复用），所以 stats 不重跑 BFS。
    local tA = MonthWork.clock()
    local hasVacancy = false
    for _, pid in ipairs(f.provinces or {}) do
        local p = gameState.provinces[pid]
        if p and not p.isOcean and not p.isWasteland and p.ownerId == factionId
            and not (p.occupiedBy and p.occupiedBy ~= factionId)
            and not Finance.appointment(gameState, pid) then hasVacancy = true; break end
        MonthWork.checkpoint("faction.local-vacancy")
    end
    local CmdStats = Cmd.stats(gameState, factionId)
    if not hasVacancy
        and CmdStats.junshouFilled >= CmdStats.commanderies
        and CmdStats.cishiFilled >= CmdStats.prefectures then
        return
    end
    AIManager.profile = AIManager.profile or {}
    AIManager.profile["appoint.vacancy"] = (AIManager.profile["appoint.vacancy"] or 0)
        + (MonthWork.clock() - tA) * 1000

    local tServing = MonthWork.clock()
    -- 已任县令的人（避免重复占用）
    local serving = {}
    for _, ap in pairs(gameState.localFinanceState and gameState.localFinanceState.appointments or {}) do
        if ap.active ~= false then serving[ap.actorId] = true end
        MonthWork.checkpoint("faction.local-serving")
    end
    AIManager.profile["appoint.serving"] = (AIManager.profile["appoint.serving"] or 0)
        + (MonthWork.clock() - tServing) * 1000

    local tPool = MonthWork.clock()
    -- 可用池：本国、活着、成年男性。
    --   ⚠️ **不排除已有中央官职的人** —— E1 明确"一人可多职"（`c.posts` 是表）。
    --   小国人手少，若排除中央官则县令无人可任（实测 4 省小国可用池 = 0）。
    local pool = {}
    for _, c in ipairs(CS.listOf(gameState, factionId)) do
        if c.alive ~= false and c.gender == "男" and (c.age or 0) >= 18
            and not serving[c.id] then
            pool[#pool + 1] = c
        end
        MonthWork.checkpoint("faction.local-pool")
    end
    AIManager.profile["appoint.pool"] = (AIManager.profile["appoint.pool"] or 0)
        + (MonthWork.clock() - tPool) * 1000
    if #pool == 0 then return end

    -- ① 县令：本国有省但无县令 → 任命
    -- 一次排序后按序取人，避免每填一省就重扫整个可用池（原实现 O(省×池)）。
    -- ⚠️ 并列时必须保留池中原始先后：原 pickBest 只在 v > bv 时替换，
    --    即“同级取最先遇到的那个”。改成按 id 并列会换人，进而改变整局走向。
    local poolOrder = {}
    for i, c in ipairs(pool) do poolOrder[c] = i end
    table.sort(pool, function(a, b)
        local av, bv = a.management or 3, b.management or 3
        if av ~= bv then return av > bv end
        return poolOrder[a] < poolOrder[b]
    end)
    -- 🔴 2026-11-17 性能（用户："查 AI 决策 67ms"）：
    --   原来 nextBest() **每填一个县令就把整个 pool 从头扫一遍**找最大值，
    --   而 pool 上面已经按 management 降序排好了 —— 这是纯重复计算 O(省×人)。
    --   实测开局月「填充」一项 15.1ms，占 AI 决策的 23%。
    --   改成游标推进：pool 已有序，只需跳过已 serving 的人，O(省+人)。
    --   ⚠️ 语义完全等价：原实现取"值最大、并列取池中靠前"，排序已保证这个顺序；
    --      `serving` 只增不减，跳过后不必回头。
    local poolIdx = 1
    local function nextBest()
        while poolIdx <= #pool do
            local c = pool[poolIdx]
            if not serving[c.id] then return c end
            poolIdx = poolIdx + 1
        end
        return nil
    end
    local tFill = MonthWork.clock()
    for _, pid in ipairs(f.provinces or {}) do
        local p = gameState.provinces[pid]
        if p and not p.isOcean and not p.isWasteland and p.ownerId == factionId
            and not (p.occupiedBy and p.occupiedBy ~= factionId)
            and not Finance.appointment(gameState, pid) then
            local best = nextBest()
            if not best then return end
            if Finance.appoint(gameState, ruler.id, best.id, pid) then
                -- 🔴 2026-11-17：不再 take(best) 从 pool 里删元素。
                --   游标推进的 nextBest 依赖 pool 下标稳定；删元素会让 poolIdx 错位，
                --   可能跳过一个人。改为只记 serving —— 那本来就是"是否已任"的唯一判据。
                serving[best.id] = true
            end
        end
        MonthWork.checkpoint("faction.local-province")
    end

    AIManager.profile["appoint.fill"] = (AIManager.profile["appoint.fill"] or 0)
        + (MonthWork.clock() - tFill) * 1000

    -- ② 郡守 / 刺史：有空缺才补。
    --   ⚠️ 人手少的小国（4 省 → 2 郡 → 4 个县令名额）常已把人都用完，
    --   故郡守/刺史**允许兼任**（E1 一人可多职）——从**全体成年男性**里挑，不看是否已任地方官。
    local st = CmdStats
    -- 郡守/刺史：保持每次都重新取清单（listOf 直接返回 f.characters 本体，
    -- 但任命会改动该表，复用旧引用不等于复用旧内容，语义必须与原实现一致）。
    local function bestOf(attr)
        local best, bv = nil, -1
        for _, c in ipairs(CS.listOf(gameState, factionId)) do
            if c.alive ~= false and c.gender == "男" and (c.age or 0) >= 18 then
                local v = c[attr] or 3
                if v > bv then best, bv = c, v end
            end
        end
        return best
    end
    if st.junshouFilled < st.commanderies then
        local best = bestOf("management")
        if best then
            for gi = 1, st.commanderies do
                if not Cmd.holderOf(gameState, factionId, "junshou", gi) then
                    Cmd.setHolder(gameState, factionId, "junshou", gi, best.id)
                    MonthWork.checkpoint("faction.local-commandery")
                    break
                end
                MonthWork.checkpoint("faction.local-commandery")
            end
        end
    end
    if st.cishiFilled < st.prefectures then
        local best = bestOf("intrigue")
        if best then
            for pi = 1, st.prefectures do
                if not Cmd.holderOf(gameState, factionId, "cishi", pi) then
                    Cmd.setHolder(gameState, factionId, "cishi", pi, best.id)
                    MonthWork.checkpoint("faction.local-prefecture")
                    break
                end
                MonthWork.checkpoint("faction.local-prefecture")
            end
        end
    end

    -- 临时诊断（2026-11-11）：appoint-local 子项分解。
    -- 🔴 2026-11-17：原来只在"单国 ≥20ms"时才打印，但实测每国都很小、
    --   累积到 32ms —— 于是永远不打印，等于没有诊断。
    --   现在改成**累加到全局**，由 MonthlyTick 在月结结束时汇总打印一行。
    if AIManager.DEBUG_SPLIT then
        local pf = AIManager.profile
        local total = (MonthWork.clock() - tEntry) * 1000
        pf.split_ = pf.split_ or { vacancy = 0, serving = 0, pool = 0, fill = 0, cmd = 0, total = 0 }
        local sp = pf.split_
        sp.vacancy = sp.vacancy + (pf["appoint.vacancy"] or 0)
        sp.serving = sp.serving + (pf["appoint.serving"] or 0)
        sp.pool = sp.pool + (pf["appoint.pool"] or 0)
        sp.fill = sp.fill + (pf["appoint.fill"] or 0)
        sp.total = sp.total + total
        sp.cmd = sp.cmd + (total - ((pf["appoint.vacancy"] or 0) + (pf["appoint.serving"] or 0)
            + (pf["appoint.pool"] or 0) + (pf["appoint.fill"] or 0)))
        pf["appoint.vacancy"], pf["appoint.serving"], pf["appoint.pool"], pf["appoint.fill"] = 0, 0, 0, 0
    end
end

--- AI 政策决策（2026-10-18 新增；照科技/建筑的"按需求打分"思路）。
---   给每条政策轴的每个档位打分，选最高分档；只在**分数明显更高**时才改（避免每月乱跳）。
---   政策是"点即生效"（无实施时间），所以每月评估一次即可。
---@param gameState table
---@param factionId number
local function aiPolicy(gameState, factionId)
    -- 2026-11-14：政策模组（100008）关闭时整段跳过 ——
    --   PolicySystem 虽然会返回空代理（AXES 为空表），但这里先判一次能省掉
    --   每国每月的"战争状态扫描 + 打分"开销。有人物/无人物两种模式都走这条早退。
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function"
            and not Features.on("policy") then
            return
        end
    end
    local f = gameState.factions[factionId]
    if not f or not f.alive then return end
    local Policy = require("systems.PolicySystem")
    local Policies = require("data.Policies")

    -- 当前需求权重（与科技/建筑同源）
    local atWar = false
    for fid in pairs(gameState.factions or {}) do
        if fid ~= factionId and isFactionAlive(gameState, fid)
            and DiplomacySystem.isAtWar(gameState, factionId, fid) then
            atWar = true; break
        end
        MonthWork.checkpoint("faction.war-state")
    end
    local needGold = (f.gold or 0) < 300
    local needFood = (f.food or 0) < 300
    local lowStab = (f.stability or 50) < 40

    -- 效果键 → 权重（政策用的是短名：gold/food/military/defense/popGrowth/stability/recruit）
    local function weight(key)
        if key == "gold" then return needGold and 2.0 or 0.8 end
        if key == "food" then return needFood and 2.0 or 0.8 end
        if key == "military" then return atWar and 2.5 or 1.0 end
        if key == "defense" then return atWar and 2.5 or 0.8 end
        if key == "recruit" then return atWar and 2.0 or 0.8 end
        if key == "stability" then return lowStab and 2.5 or 1.0 end
        if key == "popGrowth" then return 1.0 end
        return 1.0
    end

    for _, axis in ipairs(Policies.AXES) do
        local curIdx = Policy.getAxisIndex(f, axis.id)
        local curScore, bestIdx, bestScore = nil, curIdx, nil
        for i, opt in ipairs(axis.options) do
            local score = 0
            for key, v in pairs(opt.effects or {}) do
                score = score + v * 100 * weight(key)
            end
            if i == curIdx then curScore = score end
            if bestScore == nil or score > bestScore then bestIdx, bestScore = i, score end
            MonthWork.checkpoint("faction.policy-option")
        end
        -- 只在明显更优时改（差 20 分以上），避免每月来回跳
        if bestIdx ~= curIdx and (curScore == nil or bestScore > curScore + 20) then
            local opt = axis.options[bestIdx]
            local ok = Policy.setAxis(gameState, factionId, axis.id, opt.id)
            if ok then
                print(string.format("[AIPolicy] %s 政策「%s」改为「%s」",
                    tostring(f.name), axis.name, opt.id))
            end
        end
        MonthWork.checkpoint("faction.policy-axis")
    end
end

--- AI 建筑决策（2026-10-18 新增；照科技 AI 的"按需求打分"思路）。
---   以**国君身份**动用国库（Finance.available 里 isGovernor 才能管国库）；
---   每次最多建一座（单次预算上限，避免一口气花光）。
---   选什么：按国家当前需求给 6 种建筑打分——缺钱→集市/工坊，缺粮→水利/仓廪，
---   在打仗→城垣，其余→学舍。
---@param gameState table
---@param factionId number
local function aiBuild(gameState, factionId)
    -- 2026-11-14：建筑模组（100009）关闭时整段跳过 ——
    --   省掉每国每月"扫省名单 + 给所有建筑打分"的开销。
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function"
            and not Features.on("buildings") then
            return
        end
    end
    local f = gameState.factions[factionId]
    if not f or not f.alive then return end
    local Buildings = require("systems.BuildingSystem")
    local Catalog = require("data.Buildings")
    local Finance = require("systems.LocalFinance")

    -- 必须能管国库：国君身份（AI 国家用 leaderId）
    local rulerId = f.leaderId
    if not rulerId then return end
    local payer = Finance.current(gameState, rulerId)
    if not payer or payer.kind ~= "national" then return end

    -- 预算：国库留 100 储备，单次最多花 200（照 batchBuild 的"留储备"思路）
    local budget = math.min(200, math.max(0, (payer.gold or 0) - (Catalog.reserve or 100)))
    if budget <= 0 then return end

    -- 需求权重（与科技 AI 同源：缺什么补什么）
    local tBuild = MonthWork.clock()
    -- 开战判定只看 wars 列表，不再对每个国家调一次 isAtWar（原实现 O(N²)）。
    local atWar = false
    for _, war in pairs(gameState.wars or {}) do
        if war.aId == factionId or war.dId == factionId then atWar = true; break end
    end
    MonthWork.checkpoint("faction.war-state")
    local W = {
        gold   = (f.gold or 0) < 300 and 2.0 or 1.0,
        food   = (f.food or 0) < 300 and 2.0 or 1.0,
        defense = atWar and 2.5 or 0.8,
        research = atWar and 0.6 or 1.5,
    }
    -- 2026-10-26：新增建筑的其它效果通道也要参与打分，否则 AI 永远不建它们。
    --   换算口径：让每类效果的"典型值"落在和 gold(3~7) 同一量级。
    --   orderBonus 通常 0.2~0.5 → ×12 ≈ 2.4~6；popCap 0.05~0.15 → ×30 ≈ 1.5~4.5；
    --   recruit 0.1~0.25 → ×20 ≈ 2~5；morale 0.1~0.15 → ×20 ≈ 2~3；
    --   moodFlat 0.2~0.6 → ×10 ≈ 2~6（民心直接关系民变，权重给足）。
    --   民心差的省，治安/民心类建筑权重大幅提高（AI 会先救火）。
    local needOrder = false
    local Order = require("systems.ProvinceOrderSystem")
    for _, pid in ipairs(f.provinces or {}) do
        if (Order.getMood(gameState, pid) or 60) < 40 then needOrder = true; break end
        MonthWork.checkpoint("faction.build-order")
    end
    local W_order = needOrder and 2.5 or 1.0
    AIManager.profile = AIManager.profile or {}
    AIManager.profile["build.prepare"] = (AIManager.profile["build.prepare"] or 0)
        + (MonthWork.clock() - tBuild) * 1000

    -- 给每种建筑打分
    local best, bestScore = nil, 0
    for _, def in ipairs(Catalog.list) do
        if def.cost <= budget then
            local score = (def.gold or 0) * W.gold
                + (def.food or 0) * W.food
                + (def.defense or 0) * 100 * W.defense
                + (def.research or 0) * 100 * W.research
                -- 新增通道（2026-10-26）
                + (def.orderBonus or 0) * 12 * W_order
                + (def.popCap or 0) * 30 * W.food
                + (def.recruit or 0) * 20 * W.defense
                + (def.morale or 0) * 20 * W.defense
                + (def.moodFlat or 0) * 10 * W_order
            score = score * (0.9 + math.random() * 0.2)   -- 轻微随机，避免各国完全一样
            if score > bestScore then best, bestScore = def, score end
        end
        MonthWork.checkpoint("faction.build-option")
    end
    AIManager.profile = AIManager.profile or {}
    AIManager.profile["build.score"] = (AIManager.profile["build.score"] or 0)
        + (MonthWork.clock() - tBuild) * 1000
    if not best then return end

    -- 找一个"没建过该建筑、能管、不在交战"的省
    local tList = MonthWork.clock()
    local target = nil
    local provList = Buildings.listProvinces(gameState, factionId)
    AIManager.profile["build.list"] = (AIManager.profile["build.list"] or 0)
        + (MonthWork.clock() - tList) * 1000
    for _, p in ipairs(provList) do
        if not (gameState.battles and gameState.battles[p.id]) then
            local st = Buildings.get(gameState, p.id)
            if st and not st.buildings[best.id] and not st.queue then
                target = p.id; break
            end
        end
        MonthWork.checkpoint("faction.build-province")
    end
    if not target then return end

    local ok, reason = Buildings.build(gameState, rulerId, target, best.id)
    if ok then
        print(string.format("[AIBuild] %s 在省%d 建%s（花%d金）",
            tostring(f.name), target, best.name, best.cost))
    end
end

--- AI 战争执行（2026-08-31 新增：AI 真正调军打仗）
---
--- 修复前：aiMoveArmies 只把"前线省列表"写进 armyDeployment，无人读取，
--- 导致 AI 宣战后从不交火（战争只有宣战没有战斗）。
---
--- 现在每月执行：
---   A. 前线进攻：每个与敌省相邻的己方省，驻军≥ATTACK_MIN_GARRISON 时
---      抽调 ATTACK_MOVE_RATIO 比例进攻驻军最薄弱的相邻敌省
---   B. 后方补给：驻军>SUPPLY_THRESHOLD 的己方后方省，用 BFS 在己方省图
---      上找最近前线，把 SUPPLY_MOVE 兵力向该方向移动一步（逐月前推）
---
---@param gameState table
---@param factionId number
local function aiConductWar(gameState, factionId, index)
    local f = gameState.factions[factionId]
    if not f then return end
    local Prof = require("systems.ProfessionSystem")

    local provList = MilitarySystem.controlledProvinces(gameState, factionId, index)
    if #provList == 0 then return end

    -- 正在交战的敌国集合
    local enemySet = {}
    local hasWar = false
    for fid, _ in pairs(gameState.factions) do
        if fid ~= factionId and DiplomacySystem.isAtWar(gameState, factionId, fid) then
            enemySet[fid] = true
            hasWar = true
        end
        MonthWork.checkpoint("faction.war-enemies")
    end
    -- ⚠️ 这里原来写的是 `if not hasWar then return end` —— 和平期直接整个函数返回，
    --   于是 AI **永远不会去占无主白地**（2026-09-26 用户："这些白色可占领区域我们不去占领
    --   然后这些AI也不去"）。现在改成：没仗打也要继续往下走，去抢白地（见下面的白地阶段）。

    -- 输方停手（2026-09-18 用户："±100 不强制结算：输方停手"）
    --   战争分已被打到 −100（= 对方 +100）的敌人 → 这场仗**不再进攻**：
    --   不自动议和、不退出战争，就地停手等对方来结算（玩家随时可点右下角战旗进和谈）
    local WarSystem = require("systems.WarSystem")
    local exhausted = {}      -- enemyId -> true（我在这场的分数已垫底 → 对该敌停手）
    for fid in pairs(enemySet) do
        local war = WarSystem.findWar(gameState, factionId, fid)
        if war and WarSystem.getScore(gameState, war, factionId) <= -99.999 then
            exhausted[fid] = true
        end
        MonthWork.checkpoint("faction.war-exhausted")
    end

    -- 己方省集合 + 前线识别（邻省含敌方省份）
    local ownSet = {}
    for _, pid in ipairs(provList) do
        ownSet[pid] = true
        MonthWork.checkpoint("faction.war-owned")
    end

    local frontline = {}      -- pid -> true（己方前线省）
    local enemyTargets = {}   -- pid -> {敌省pid, ...}
    local claimTargets = {}   -- pid -> {无主白地pid, ...}（2026-09-26 新增）
    for _, pid in ipairs(provList) do
        local prov = gameState.provinces[pid]
        if prov and prov.neighbors and not (gameState.battles and gameState.battles[pid]) then
            for _, nid in ipairs(prov.neighbors) do
                local target = gameState.provinces[nid]
                local owner = MilitarySystem.controller(target)
                if target and not target.isWasteland and not target.isOcean then
                    if owner and owner ~= factionId then
                        -- 敌省（开战才打）
                        if enemySet[owner] and not exhausted[owner] then
                            frontline[pid] = true
                            enemyTargets[pid] = enemyTargets[pid] or {}
                            enemyTargets[pid][#enemyTargets[pid] + 1] = nid
                        end
                    elseif not owner then
                        -- 无主白地（2026-09-26）：谁都能占，不要求开战
                        claimTargets[pid] = claimTargets[pid] or {}
                        claimTargets[pid][#claimTargets[pid] + 1] = nid
                    end
                end
            end
        end
        MonthWork.checkpoint("faction.war-frontline")
    end

    -- 阶段 0：抢占无主白地（2026-09-26 用户："这些白色可占领区域…AI也不去"）
    --   白地不设防（garrison = 0），派兵过去直接 occupy —— 和玩家的规则完全一致。
    --   留守要求比打仗低（只需留一点守家），避免 AI 把老本全押出去。
    local CLAIM_KEEP = AI.CLAIM_KEEP_GARRISON or 200
    for _, pid in ipairs(provList) do
        local targets = claimTargets[pid]
        if targets and #targets > 0 and not Prof.isReservedProvince(gameState, factionId, pid) then
            local prov = gameState.provinces[pid]
            local g = prov and prov.garrison or 0
            local send = math.floor(g - CLAIM_KEEP)
            if send >= (AI.CLAIM_MIN_TROOPS or 100) then
                -- 白地无人防守，派多少都能占；按比例派但不掏空老本
                local nid = targets[1]
                MilitarySystem.moveArmy(gameState, factionId, pid, nid, send)
            end
        end
        MonthWork.checkpoint("faction.war-claim")
    end

    -- 阶段 A：前线进攻（每个前线省每月最多发起一次）
    for _, pid in ipairs(provList) do
        local targets = enemyTargets[pid]
        if targets and #targets > 0 and not Prof.isReservedProvince(gameState, factionId, pid) then
            local prov = gameState.provinces[pid]
            local g = prov and prov.garrison or 0
            if g >= AI.ATTACK_MIN_GARRISON then
                -- 挑驻军最薄弱的敌省作为目标
                local target = targets[1]
                local weakest = 1e18
                for _, tid in ipairs(targets) do
                    local tp = gameState.provinces[tid]
                    local tg = tp and tp.garrison or 0
                    if tg < weakest then
                        weakest = tg
                        target = tid
                    end
                    MonthWork.checkpoint("faction.war-attack-target")
                end
                local moveSize = math.floor(g * AI.ATTACK_MOVE_RATIO)
                MilitarySystem.moveArmy(gameState, factionId, pid, target, moveSize)
            end
        end
        MonthWork.checkpoint("faction.war-attack")
    end

    -- 没有前线时，所有后方BFS都只能遍历己方连通图后返回nil。
    -- 仍走原预约查询顺序（路径查询可能惰性补外交关系），只跳过必败的BFS。
    local hasFrontline = next(frontline) ~= nil

    -- 阶段 B：后方补给（驻军富余的后方省向前线方向移动）
    local needSupply = false
    for _, pid in ipairs(provList) do
        if not frontline[pid] then
            local prov = gameState.provinces[pid]
            local g = prov and prov.garrison or 0
            if g > AI.SUPPLY_THRESHOLD then
                needSupply = true
                break
            end
        end
        MonthWork.checkpoint("faction.war-supply-need")
    end
    if needSupply then
        -- BFS：在己方省图中找某省到最近前线省的路径，返回"第一步"
        ---@param startPid number
        ---@return number|nil nextPid
        local function bfsNextHop(startPid)
            local parent = { [startPid] = false }
            local queue = { startPid }
            local head = 1
            local found = nil
            while head <= #queue and not found do
                local cur = queue[head]
                head = head + 1
                local prov = gameState.provinces[cur]
                if prov and prov.neighbors then
                    for _, nid in ipairs(prov.neighbors) do
                        if parent[nid] == nil and ownSet[nid] then
                            parent[nid] = cur
                            if frontline[nid] then
                                found = nid
                                break
                            end
                            queue[#queue + 1] = nid
                        end
                    end
                end
                MonthWork.checkpoint("faction.war-bfs-expand")
            end
            if not found then return nil end
            -- 从找到的前线省回溯到起点：返回起点的下一跳
            local node = found
            while parent[node] and parent[node] ~= startPid do
                node = parent[node]
                MonthWork.checkpoint("faction.war-bfs-backtrack")
            end
            if parent[node] == startPid then
                return node
            end
            return nil
        end

        for _, pid in ipairs(provList) do
            if not frontline[pid] and not Prof.isReservedProvince(gameState, factionId, pid) then
                local prov = gameState.provinces[pid]
                local g = prov and prov.garrison or 0
                if g > AI.SUPPLY_THRESHOLD and hasFrontline then
                    local next = bfsNextHop(pid)
                    if next then
                        MilitarySystem.moveArmy(gameState, factionId, pid, next, AI.SUPPLY_MOVE)
                    end
                end
            end
            MonthWork.checkpoint("faction.war-supply")
        end
    end
end

-- =========================================================================
-- 公共 API
-- =========================================================================

--- AI 综合决策入口（每月调用一次，由 main.lua 调度）
---@param gameState table
---@param factionId number
---@param index MilitaryLedgerIndex|nil 本次月结共用索引（可选；不传时各查询即时扫描）
---@param lod? SimulationLOD nil时保留原逐月行为。
---@param t? table
---@return table|nil
function AIManager.processAI(gameState, factionId, index, lod, t, staggered)
    if not isFactionAlive(gameState, factionId) then return end

    local personality = getPersonality(gameState, factionId)
    local stats = { executed = 0, skipped = 0, emergency = 0, channels = {}, necessary = {} }
    local necessaryStarted = MonthWork.clock()
    local function necessary(name)
        local now = MonthWork.clock()
        local ms = (now - necessaryStarted) * 1000
        stats.necessary[name] = ms
        -- 只读累计：调用方开启后按国家汇总，用于定位真正的大头。
        AIManager.profile = AIManager.profile or {}
        AIManager.profile[name] = (AIManager.profile[name] or 0) + ms
        AIManager.profile.calls = (AIManager.profile.calls or 0) + 1
        necessaryStarted = now
    end
    --- 只重置计时起点，不记账。
    --- ⚠️ 必需项改走 optional 后必须调它：否则 optional 内部的时间（它自己有
    ---    detail.cpuMs 精确计时）会被算进**下一个** necessary，制造假的大头
    ---   （实测 peace 走 optional 后 war-preparation 凭空变成 42~67ms）。
    local function restartNecessaryClock()
        necessaryStarted = MonthWork.clock()
    end
    t = t or require("core.TimeSystem").getState()
    local function optional(channel, fn, urgent)
        local detail = { executed = 0, skipped = 0, emergency = 0, cpuMs = 0 }
        stats.channels[channel] = detail
        local due = not staggered and (not lod or lod:shouldRun("faction", factionId, channel))
        -- 错峰模式此处只处置必要危机；日桶不重复标记该次危机为常规机会。
        local emergency = not due and urgent and urgent()
        if due or emergency then
            local started = MonthWork.clock()
            fn()
            detail.cpuMs = (MonthWork.clock() - started) * 1000
            AIManager.profile = AIManager.profile or {}
            AIManager.profile[channel] = (AIManager.profile[channel] or 0) + detail.cpuMs
            detail.executed = 1
            if lod and due then lod:markRun("faction", factionId, channel) end
            stats.executed = stats.executed + 1
            if emergency then
                stats.emergency = stats.emergency + 1
                detail.emergency = 1
                if staggered then staggered.noteEmergency(gameState, "faction", factionId, channel, t) end
            end
        else
            stats.skipped = stats.skipped + 1
            detail.skipped = 1
        end
        MonthWork.checkpoint(channel)
    end
    local function needsAttention()
        local f = gameState.factions[factionId]
        -- 🔴 2026-11-18 修（用户："检查9/应急9 —— 全都走应急了"）：
        --   原来是**绝对阈值**（金 < 300 或 粮 < 300）。但开局资源是按省数算的：
        --   大国 150/省、蛮族 80/省、小国 60/省 —— 一个 1 省小国开局只有 60 金，
        --   永远低于 300 → **每国每月都判"需要关注"** → 降频完全失效。
        --
        --   改成按**月支出**算：能不能撑过 3 个月。这样：
        --     · 小国 60 金但月支出 10 → 能撑 6 个月，不算危机（正常降频）
        --     · 大国 1500 金但月支出 800 → 撑 2 个月，真危机（破例执行）
        --   ⚠️ 算不出来时（没有支出数据）退回旧绝对阈值，不会更糟。
        local gold = f.gold or 0
        local food = f.food or 0
        local goldBurn = 0
        local foodBurn = 0
        local anyLand = false
        local crisisHere = false          --  famine / 民心崩（本省级）
        for _, pid in ipairs((gameState.factionProvinces or {})[factionId] or f.provinces or {}) do
            local p = gameState.provinces[pid]
            if p and p.ownerId == factionId then
                anyLand = true
                -- 军费：每千兵每月 5 金 / 8 粟（GameConfig.Economy）
                if p.garrison and p.garrison > 0 then
                    goldBurn = goldBurn + p.garrison / 1000 * 5
                    foodBurn = foodBurn + p.garrison / 1000 * 8
                end
                if (p.famineMonth or 0) > 0 or (p.mood or 100) < 40 then crisisHere = true end
                MonthWork.checkpoint("faction.attention")
            end
        end
        if not anyLand then return false end   -- 无地国家不救火
        if crisisHere then return true end
        -- 撑不过 3 个月的余粮/余钱 = 真危机
        if goldBurn > 0 and gold / goldBurn < 3 then return true end
        if foodBurn > 0 and food / foodBurn < 3 then return true end
        -- 势力级治安崩了也算危机
        if (f.stability or 50) < 40 then return true end
        return false
    end
    --- 正在跟某个存活势力交战 → 求和/推兵都不该等轮次。
    --- ⚠️ 每个国家每月只算一次（两个通道共用）：这个循环是 O(势力数)，
    ---    在 peace / conduct-war 里各扫一遍会把降频省下的时间又吃回去。
    local atWar = false
    if lod then lod:refreshActivity(t) end
    necessary("prepare")
    -- ⚠️ 放在 necessary("prepare") 之后：扫描归属"降频判定"，不该算进 prepare。
    for fid in pairs(gameState.factions) do
        if fid ~= factionId and isFactionAlive(gameState, fid)
            and DiplomacySystem.isAtWar(gameState, factionId, fid) then
            atWar = true
            break
        end
    end
    local warUrgent = function() return atWar end
    restartNecessaryClock()

    -- 阶段 1：处理现有战争（是否求和）
    -- 🔴 2026-11-18：求和判断走 LOD 降频（实测 9ms）。
    --   emergency 用 warUrgent：正在跟人打仗的国家立刻破例执行，
    --   不会因为"还没轮到你"而拖着不求和。
    optional("faction.peace", function() aiHandleWars(gameState, factionId, personality) end,
        lod and warUrgent)
    restartNecessaryClock()
    MonthWork.checkpoint("faction.handle-wars")

    -- 阶段 1.5：推进自己发起的备战（2026-10-27 用户第 2 步）
    --   备战期每月重新评估：对手堆兵了 / 已结盟 / 已开战 → 放弃；
    --   倒计时归零且仍占优 → 正式宣战。
    aiAdvanceWarPrep(gameState, factionId, t)
    if lod then lod:refreshActivity(t) end
    necessary("war-preparation")
    MonthWork.checkpoint("faction.advance-preparation")

    -- 阶段 2：只降频新战略目标搜索，不动上面的备战倒计时。
    optional("faction.strategy", function() aiEvaluateWar(gameState, factionId, personality, t) end)
    if lod then lod:refreshActivity(t) end

    -- 阶段 3：外交新目标搜索；既有外交月维护仍在MonthlyTick中执行。
    optional("faction.diplomacy", function() aiImproveRelations(gameState, factionId, personality) end)

    -- 阶段 4：征兵
    --   2026-10-18 纯 CK3 模式：**去掉 AI 主动征兵**。兵力改由"领地自动产兵"提供
    --   （MilitarySystem.autoReplenish → garrisonCapacity，按人口算容量，无需统帅）。
    --   理由：AI 主动征兵依赖"该不该征"的判断，实测新世界 82 国实力接近时永不扩军。
    --   保留 aiRecruit 函数本身，供将来切回 EU4 模式（当前不调用）。
    -- aiRecruit(gameState, factionId)

    -- 阶段 4.5：建筑（2026-10-18 新增；按需求打分，以国君身份动国库）
    optional("faction.build", function() aiBuild(gameState, factionId) end, lod and needsAttention)

    -- 阶段 4.6：政策（2026-10-18 新增；按需求打分选档位，只在明显更优时改）
    -- 建设/外交会花钱，必须此刻重新读取危机条件，不复用前一步余额。
    optional("faction.policy", function() aiPolicy(gameState, factionId) end, lod and needsAttention)

    -- 阶段 4.7：人物任免（2026-10-18 新增；给空缺职位挑属性最高的人）
    -- 🔴 2026-11-18：改为走 LOD 降频通道（实测 appoint 6ms / appoint-local 33ms）。
    --
    --   为什么可以降频：补一个空缺官职晚几个月完全没有玩法影响
    --   （空缺期只是没有加成，不会出错）。原来它们被列为"必要事务"每月全量，
    --   是月结峰值的最大来源。
    --
    --   ⚠️ emergency 用 needsAttention：国家缺钱/缺粮/民变时会立刻破例执行，
    --      避免"该救火的时候还在等下个月"。
    --   ⚠️ 玩家自己 + 交战国在 core 层（每月），手感不变。
    optional("faction.appoint", function() aiAppoint(gameState, factionId) end, lod and needsAttention)
    -- ⚠️ 这里不再调 necessary()：optional() 内部已经用 detail.cpuMs 记了真实耗时，
    --   外面再 necessary() 会把"判定+跳过"的时间也算进去，口径不一致且重复计数。
    --   想看各通道耗时看 [FactionLOD] 那几行。
    MonthWork.checkpoint("faction.appoint")

    -- 阶段 4.8：地方官任命（2026-10-20 考课制批 5；空缺县令/郡守/刺史）
    optional("faction.appoint-local", function() aiAppointLocal(gameState, factionId) end, lod and needsAttention)
    MonthWork.checkpoint("faction.appoint-local")

    -- 阶段 5：战争执行（前线进攻 + 后方补给）
    -- 🔴 2026-11-18：走 LOD 降频（实测 6.7ms）。
    --   ⚠️ 这项降频只影响**推兵节奏**（占地/进攻/补给），不影响开战与战争分数；
    --      真正在打仗的国家由 warUrgent 破例，仍是每月执行。
    optional("faction.conduct-war", function() aiConductWar(gameState, factionId, index) end,
        lod and warUrgent)
    MonthWork.checkpoint("faction.conduct-war")
    return stats
end

--- 单个可选国家通道；必要和平/备战/任命/军事不从这里调用。
--- 不保存月军账索引或旧personality，执行时重取当前国家/人格/公开事务回调。
function AIManager.processStaggered(gameState, factionId, channel, t)
    if factionId == gameState.playerFactionId or not isFactionAlive(gameState, factionId) then return false end
    local f = gameState.factions[factionId]
    local personality = getPersonality(gameState, factionId)
    if channel == "faction.strategy" then aiEvaluateWar(gameState, factionId, personality, t)
    elseif channel == "faction.diplomacy" then aiImproveRelations(gameState, factionId, personality)
    elseif channel == "faction.build" then aiBuild(gameState, factionId)
    elseif channel == "faction.policy" then aiPolicy(gameState, factionId)
    -- 🔴 2026-11-18：补官进日桶。晚几天补县令没有任何玩法影响
    --   （空缺期只是少加成），比每月全量扫 33ms 划算得多。
    elseif channel == "faction.appoint" then aiAppoint(gameState, factionId)
    elseif channel == "faction.appoint-local" then aiAppointLocal(gameState, factionId)
    -- 🔴 2026-11-18：求和 + 战争推进进日桶（必须与 SimulationLOD.CHANNELS 同步）。
    --   ⚠️ aiConductWar 的第三参 index 是月结共用的军账索引；日桶阶段没有它，
    --      传 nil 会退回各查询即时扫描（功能正确，只是略贵）。这是刻意取舍：
    --      推到日桶就是为了把这些工作从月结峰值里挪走。
    elseif channel == "faction.peace" then aiHandleWars(gameState, factionId, personality)
    elseif channel == "faction.conduct-war" then aiConductWar(gameState, factionId, nil)
    else error("不支持的错峰国家通道 " .. tostring(channel)) end
    assert(gameState.factions[factionId] == f, "公开回调替换了错峰国家，停止后续模拟")
    return true
end

--- 获取某势力的AI人格名称
---@param gameState table
---@param factionId number
---@return string personalityName
function AIManager.getPersonalityName(gameState, factionId)
    local f = gameState.factions[factionId]
    return f and f.aiPersonality or "守成"
end

--- 获取AI人格配置表（供调试/UI显示）
---@param personalityName string
---@return table|nil config
function AIManager.getPersonalityConfig(personalityName)
    return AI_PERSONALITY[personalityName]
end

--- AI 侵略度倍率（2026-10-24，照 AoH3：0%~400% 的宣战概率倍率）
---   选国页设置 1低 2普通 3高 4疯狂；老存档没有该字段时按普通。
---   只乘宣战概率，不改战斗结算、不改求和倾向。
---@param gameState table|nil
---@return number multiplier
function AIManager.aggressionMultiplier(gameState)
    local level = (gameState and gameState.aggression) or 2
    if level == 1 then return 0.5 end
    if level == 3 then return 1.8 end
    if level == 4 then return 3.0 end
    return 1.0
end

-- =========================================================================
-- AI 避损耗（2026-09-19 照 CK3）
--
-- CK3 的 AI "极度厌恶损耗"：军队呆在养不起的地方会**主动调走 / 拆兵**。
-- 我们的对应物 = 驻军超过该省补给容量时，把**超出的部分**就近搬到
-- 相邻的、容量还有富余的**自家**省份。
--
-- 简化点（有意为之）：
--   * 瞬间转移（当成"就近调防"，每月只做一次、量不大，不做行军过程）
--   * 只在**明显超编**时才动（超过容量 120%），避免把部队拆得满地图都是
--   * 只对 AI 生效；玩家的兵玩家自己管（CK3 里玩家也是手动拆兵）
-- =========================================================================

---@param gameState table
---@param faction table|nil
---@param controlledIds number[]|nil 本次月结共用的实控省索引
---@return number moved 调走的兵力总数
function AIManager.avoidSupplyAttrition(gameState, faction, controlledIds)
    if not gameState or not faction or faction.alive == false then return 0 end
    local list = controlledIds or MilitarySystem.controlledProvinces(gameState, faction.id)
    if #list == 0 then return 0 end

    local moved = 0
    -- 先收集超编的省（边遍历边改 garrison 会让判断错位）
    local overflows = {}
    -- 容量结果按省缓存：下一步"找邻省富余"会再查一次同一批省，
    --   而 supplyCapacity 只读地形/人口（本循环内不修改这两项）。
    local capOf = {}
    for i = 1, #list do
        local prov = gameState.provinces[list[i]]
        if prov and not (gameState.battles and gameState.battles[prov.id]) then
            local g = prov.garrison or 0
            if g > 0 then
                -- 原来无条件算容量；garrison 为 0 时 g > cap*1.2 必为假（cap ≥ 0）。
                --   跳掉那些没有驻军的省 —— 大多数省都空着，这部分白算。
                local cap = MilitarySystem.supplyCapacity(prov, prov.ownerId == faction.id)
                capOf[prov.id] = cap
                -- 超过 120% 才动手（轻微的兵不吃亏，别天天搬来搬去）
                if g > cap * 1.2 then
                    overflows[#overflows + 1] = { pid = list[i], over = g - cap, prov = prov }
                end
            end
        end
        MonthWork.checkpoint("经济:超编收集")
    end
    if #overflows == 0 then return 0 end

    for _, item in ipairs(overflows) do
        local prov = item.prov
        -- 找"容量最富余"的相邻自家省
        local bestPid, bestRoom = nil, 0
        for _, npid in ipairs(prov.neighbors or {}) do
            local np = gameState.provinces[npid]
            if np and MilitarySystem.controller(np) == faction.id
                and not (gameState.battles and gameState.battles[npid]) then
                local cap = capOf[npid]
                if not cap then
                    cap = MilitarySystem.supplyCapacity(np, np.ownerId == faction.id)
                    capOf[npid] = cap
                end
                local room = cap - (np.garrison or 0)
                if room > bestRoom then
                    bestRoom, bestPid = room, npid
                end
            end
        end
        if bestPid then
            local amount = math.min(item.over, math.floor(bestRoom))
            if amount >= 1 then
                prov.garrison = (prov.garrison or 0) - amount
                local np = gameState.provinces[bestPid]
                MilitarySystem.mergeTroops(np, "garrison", {
                    size = amount, morale = prov.morale,
                    unitMix = lazyModule("data.Units").mixOf(prov, faction),
                }, faction)
                moved = moved + amount
            end
        end
        MonthWork.checkpoint("经济:避损耗调防")
    end
    return moved
end

return AIManager
