-- ============================================================================
-- AssessmentSystem.lua — 地方官考课（2026-10-19，考课制 · 批 3）
--
-- 两年一考全国县令：清「四格」评分 + 劣迹（贪/酷）一票处分 + 年老/有疾致仕。
--
-- 用户拍板（交接文档 2.0）：
--   #1  周期：两年一考
--   #5  标准：清「四格」守/政/才/年，**过 3 项 = 合格**
--   #6  劣迹：贪、酷 → 犯一条**直接处分**（不看四格分数）
--   #7  致仕：年老(≥60)/有疾 → 退休（不是惩罚）
--   #15 暴露判定：**考课时统一掷**（不是每笔掷）
--   #16 审查：**只要谋略一项**（照 CharacterSystem.schemeChance）
--
-- ⚠️ 触发时机（关键，踩过坑）：
--   `Hooks.fire("year")` 有**三处**触发点（TimeSystem 自然跨年 / GameBootstrap 建局 /
--   GameLoader 读档）——建局和读档时**绝不能**考课。
--   故本系统用 **month 钩子 + 自身计数**：month 只在自然跨月触发，且能从
--   `p.time.year` 判出"真的跨年"（读档重放时年月不变）。
--
-- ⚠️ 性格**不进任何评分项**（用户反复强调）：性格只驱动行为（私吞）与风险（暴露）。
-- ============================================================================

local M = {}
-- 考课是年度任务，一次要过全部县令+郡守+朝官（手机端实测 7.1 秒）。
--   原来一个 checkpoint 都没有，整段被算作一个不可切分单元。
local MonthWork = require("core.MonthWork")

---@type table<string, any>
local deps = {}

local function cfg()
    return (require("config.GameConfig").Assessment) or {}
end

local function num(v, d)
    if type(v) ~= "number" or v ~= v then return d end
    if v == math.huge or v == -math.huge then return d end
    return v
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function monthIndex(t)
    t = t or (require("core.TimeSystem").getState and require("core.TimeSystem").getState())
    if not t then return 0 end
    return math.floor(num(t.year, 0) * 12 + num(t.month, 0))
end

--- 考课状态（存在 gs.assessmentState）
---@param gs table
---@return table
function M.ensure(gs)
    if type(gs.assessmentState) ~= "table" then gs.assessmentState = { version = 1 } end
    local s = gs.assessmentState
    s.version = 1
    s.records = s.records or {}      -- provinceId → 最近一次考课结果
    s.lastYear = s.lastYear           -- 上次考课所在的**年**（nil = 还没考过）
    return s
end

--- 「才」：管理属性
---@param c table
---@return boolean
local function gridTalent(c)
    return num(c.management, 0) >= (cfg().MGT_MIN or 3)
end

--- 「年」：任职月数
---@param gs table
---@param ap table
---@param now number
---@return boolean
local function gridTenure(gs, ap, now)
    local started = num(ap.startedMonth, now)
    return (now - started) >= (cfg().TENURE_MIN or 24)
end

--- 「守」：任内**被查出的**贪腐 = 0
---   本批：以"累计私吞额是否被查出"为准；未查出则守清白。
---@param gs table
---@param pid number
---@return boolean
local function gridIntegrity(gs, pid)
    local p = gs.provinces and gs.provinces[pid]
    if not p then return true end
    return not (p.corruptionExposed == true)
end

--- 「政」：完成上缴定额
---   本批：以"该省是否有未完成的定额欠账"为准；无定额记录视为完成（宽容）。
---@param gs table
---@param pid number
---@return boolean
local function gridMerit(gs, pid)
    local p = gs.provinces and gs.provinces[pid]
    if not p then return true end
    return not (p.quotaShort == true)
end

--- 四格评分 → 过几项
---@param gs table
---@param pid number
---@param gov table
---@param ap table
---@param now number
---@return table { integrity, merit, talent, tenure, passed }
function M.score(gs, pid, gov, ap, now)
    local r = {
        integrity = gridIntegrity(gs, pid),
        merit     = gridMerit(gs, pid),
        talent    = gridTalent(gov),
        tenure    = gridTenure(gs, ap, now),
    }
    r.passed = (r.integrity and 1 or 0) + (r.merit and 1 or 0)
             + (r.talent and 1 or 0) + (r.tenure and 1 or 0)
    return r
end

--- 该省皇帝（国政代理）的定额系数（贪君抬定额）
---@param gs table
---@param factionId number
---@return number
function M.quotaRatio(gs, factionId)
    local c = cfg()
    local Context = require("core.PlayerContext")
    local ruler = Context.actualGovernor(gs, factionId)
    if not ruler then return c.QUOTA_RATIO or 1.0 end
    local Corruption = require("data.Corruption")
    -- 皇帝「贪婪」→ 定额抬高（性格只调**高低**，不锁死）
    local greed = Corruption.modsOf(ruler).siphon
    local ratio = (c.QUOTA_RATIO or 1.0) * (1 + (greed - 1) * (c.QUOTA_EMPEROR_GREED or 0.3) * 3)
    return clamp(ratio, 0.5, c.QUOTA_EMPEROR_MAX or 1.6)
end

--- 暴露率（考课时统一掷；照 schemeChance 形状，用户 #16：只要谋略一项）
---@param gs table
---@param pid number
---@param gov table
---@param ctxCache table|nil 按国缓存（御史/科技）——性能：避免每省重扫全国人物
---@return number 0~1
function M.exposeChance(gs, pid, gov, ctxCache)
    local c = cfg()
    local p = gs.provinces[pid]
    local Corruption = require("data.Corruption")
    local mods = Corruption.modsOf(gov)

    local chance = c.EXPOSE_BASE or 0.5
    -- 御史谋略 − 县令谋略（核心对抗）
    --   ⚠️ 性能（2026-10-20）：CS.getHolder 遍历全国人物，逐省调用太慢 → 按国缓存
    local CS = require("systems.CharacterSystem")
    local fid = gov.factionId
    local cached = ctxCache and ctxCache[fid]
    if not cached then
        cached = {
            censor = CS.getHolder(gs, fid, "censor"),
            hasTech = (function()
                -- 科技模块关闭时，不认"考课"科技；考课规则退回没有加成的形态。
                local okF, Features = pcall(require, "core.Features")
                if okF and type(Features) == "table" and type(Features.on) == "function"
                    and not Features.on("tech") then
                    return false
                end
                local f = gs.factions and gs.factions[fid]
                return f and require("systems.TechSystem").isDone(f, "censors") or false
            end)(),
        }
        if ctxCache then ctxCache[fid] = cached end
    end
    local censor = cached.censor
    if censor then
        chance = chance + (num(censor.intrigue, 3) - num(gov.intrigue, 3)) * (c.EXPOSE_PER_INTRIGUE or 0.08)
        chance = chance + (c.EXPOSE_CENSOR_POST or 0.20)
    else
        -- 没有御史大夫 → 没人查，只有县令自己的谋略影响（越高越难查）
        chance = chance - num(gov.intrigue, 3) * (c.EXPOSE_PER_INTRIGUE or 0.08)
    end
    -- 性格修正（狡诈 −，公正 +）
    chance = chance + mods.expose
    -- 监察科技
    if cached.hasTech then
        chance = chance + (c.EXPOSE_TECH or 0.15)
    end
    -- 巡查
    if p and p.inspected then chance = chance + (c.EXPOSE_INSPECT or 0.40) end
    -- 刺史监察（2026-10-20 补）：刺史"掌奉诏条察州"（监察官）→ 提高该州县令的暴露率。
    chance = chance + require("systems.CommanderySystem").cishiInspectBonus(gs, pid)
    -- 考课政策（2026-10-19 批 5）：严 → +25%，宽 → −25%
    do
        local Policy = require("systems.PolicySystem")
        local opt = Policy.getAxisOption(f, "assessment")
        local oid = opt and opt.id
        if oid == "严" then chance = chance + (c.EXPOSE_POLICY_STRICT or 0.25)
        elseif oid == "宽" then chance = chance + (c.EXPOSE_POLICY_LOOSE or -0.25) end
    end
    -- 贪得越多越易露
    local total = num(p and p.taxSiphonTotal, 0)
    chance = chance + math.min(c.EXPOSE_AMOUNT_MAX or 0.20, total * (c.EXPOSE_AMOUNT_PER_GOLD or 0.0004))

    return clamp(chance, c.EXPOSE_MIN or 0.05, c.EXPOSE_MAX or 0.90)
end

--- 对单个县令做一次考课（**不改全局状态**，只算结果；执行处分在 evaluate 里）
---@param gs table
---@param pid number
---@param ap table
---@param now number
---@return table|nil result
function M.assessOne(gs, pid, ap, now, ctxCache)
    local Context = require("core.PlayerContext")
    local gov = Context.find(gs, ap.actorId)
    if not gov or gov.alive == false then return nil end
    local c = cfg()
    local p = gs.provinces[pid]

    local result = {
        provinceId = pid, actorId = gov.id, name = gov.name,
        year = now,
    }

    -- ① 致仕（不是惩罚）
    local hasIllness = false
    for _, tid in ipairs(gov.traits or {}) do
        if tid == "病弱" or tid == "久病" or tid == "重伤" or tid == "残废" then hasIllness = true break end
    end
    if num(gov.age, 0) >= (c.RETIRE_AGE or 60) or hasIllness then
        result.verdict, result.reason = "retire", hasIllness and "身患重疾，准其致仕" or "年迈致仕"
        return result
    end

    -- ② 劣迹：贪（考课时统一掷暴露）
    local siphonTotal = num(p and p.taxSiphonTotal, 0)
    if siphonTotal > 0 then
        local chance = M.exposeChance(gs, pid, gov, ctxCache)
        result.exposeChance = chance
        result.siphonTotal = siphonTotal
        if math.random() < chance then
            result.verdict, result.reason = "greed", string.format("贪墨 %.1f 金，证据确凿", siphonTotal)
            return result
        end
        result.exposed = false   -- 贪了但没查出 → 继续走四格（守仍清白）
    end

    -- ③ 劣迹：酷（辖区民心跌破阈值）
    local mood = require("systems.ProvinceOrderSystem").getMood(gs, pid)
    result.mood = mood
    if mood < (c.MISCONDUCT_MOOD or 30) then
        result.verdict, result.reason = "cruel", string.format("辖区民心仅 %.0f，民不聊生", mood)
        return result
    end

    -- ④ 四格评分
    result.grid = M.score(gs, pid, gov, ap, now)
    if result.grid.passed >= (c.PASS_COUNT or 3) then
        result.verdict, result.reason = "promote", string.format("四格过 %d 项，考绩优等", result.grid.passed)
    else
        result.verdict, result.reason = "demote", string.format("四格仅过 %d 项，考绩劣等", result.grid.passed)
    end
    return result
end

--- 朝官考课（2026-10-20 补）：朝官无辖区 → 「政」格用**部门指标**。
---   四格同地方官（守/政/才/年），但「政」的判据不同：
---     有指标的关键职（户部/兵部/御史/吏部）→ 指标 ≥ 基准即过
---     其余职位 → 「政」默认过（无指标可量）
---   致仕规则与地方官相同。
---@param gs table
---@param factionId number
---@param post table
---@param holder table
---@param cache table|nil 按国缓存（性能）
---@return table|nil result
function M.assessCourtier(gs, factionId, post, holder, cache)
    local c = cfg()
    local CS = require("systems.CharacterSystem")
    local r = { court = true, postId = post.id, postName = post.name,
        actorId = holder.id, name = holder.name }

    -- 致仕
    local hasIllness = false
    for _, tid in ipairs(holder.traits or {}) do
        if tid == "病弱" or tid == "久病" or tid == "重伤" or tid == "残废" then hasIllness = true break end
    end
    if num(holder.age, 0) >= (c.RETIRE_AGE or 60) or hasIllness then
        r.verdict, r.reason = "retire", hasIllness and "身患重疾，准其致仕" or "年迈致仕"
        return r
    end

    -- 四格
    local duty = CS.POST_DUTY[post.id]
    local meritOK = true
    if duty then
        local base = (c.COURT_DUTY_BASE or {})[duty] or 0
        local val = CS.dutyValue(gs, factionId, duty, cache)
        r.duty, r.dutyValue, r.dutyBase = duty, val, base
        meritOK = val >= base
    end
    local passed = 0
    if not (holder.corruptionExposed == true) then passed = passed + 1 end   -- 守（朝官一般无贪墨记录）
    if meritOK then passed = passed + 1 end                                  -- 政（部门指标）
    if num(holder[post.attr], 0) >= (c.MGT_MIN or 3) then passed = passed + 1 end  -- 才（本职属性）
    -- 年：朝官无任期记录 → 默认过（无任内计时）
    passed = passed + 1
    r.grid = { passed = passed }

    if passed >= (c.PASS_COUNT or 3) then
        r.verdict, r.reason = "promote", string.format("四格过 %d 项，京察优等", passed)
    else
        r.verdict, r.reason = "demote", string.format("四格仅过 %d 项，京察劣等", passed)
    end
    return r
end

--- 执行朝官考课结果
---@param gs table
---@param factionId number
---@param post table
---@param holder table
---@param r table
function M.applyCourt(gs, factionId, post, holder, r)
    local c = cfg()
    local CS = require("systems.CharacterSystem")
    if r.verdict == "retire" then
        CS.dismiss(gs, factionId, post.id)
        M.notify(gs, r, "致仕")
    elseif r.verdict == "promote" then
        holder.loyalty = math.min(100, num(holder.loyalty, 50) + (c.REWARD_LOYALTY or 10))
        -- 朝官升迁链（按 tier/order 逐级迁转）
        local ok, newPost, why = require("systems.CommanderySystem").promoteToCourt(gs, factionId, holder.id)
        if ok then
            r.promotedTo = newPost
            M.notify(gs, r, "京察优等，迁" .. tostring(newPost or "官"))
        else
            M.notify(gs, r, "京察优等")
        end
    elseif r.verdict == "demote" then
        local fine = num(holder.personal and holder.personal.gold, 0) * (c.FINE_RATIO or 0.5)
        if holder.personal then holder.personal.gold = num(holder.personal.gold, 0) - fine end
        holder.loyalty = math.max(0, num(holder.loyalty, 50) - (c.PENALTY_LOYALTY or 10))
        M.notify(gs, r, "京察劣等，罚俸")
    end
end

--- 郡守/刺史考课（2026-10-20 补，中层官员）
---   照汉制：
---     郡守「上计」（户口/垦田/钱谷/盗贼 → 落到游戏=**辖区定额完成度**）
---     刺史「六条问事」（监察郡守 → 落到游戏=**查出贪官数**）
---   四格同其他官：守/政/才/年；「年」默认过（中层官无任期记录）。
---@param gs table
---@param factionId number
---@param rankId string "junshou" | "cishi"
---@param groupIdx number
---@param holder table
---@return table|nil result
function M.assessMiddle(gs, factionId, rankId, groupIdx, holder)
    local c = cfg()
    local Cmd = require("systems.CommanderySystem")
    local r = { middle = true, rankId = rankId, groupIdx = groupIdx,
        actorId = holder.id, name = holder.name,
        postName = rankId == "junshou" and "郡守" or "刺史" }

    -- 致仕
    local hasIllness = false
    for _, tid in ipairs(holder.traits or {}) do
        if tid == "病弱" or tid == "久病" or tid == "重伤" or tid == "残废" then hasIllness = true break end
    end
    if num(holder.age, 0) >= (c.RETIRE_AGE or 60) or hasIllness then
        r.verdict, r.reason = "retire", hasIllness and "身患重疾，准其致仕" or "年迈致仕"
        return r
    end

    -- 取该郡/州的省集合
    local g = Cmd.grouping(gs, factionId)
    local pids = rankId == "junshou" and g.commanderies[groupIdx] or g.prefectures[groupIdx]
    if not pids or #pids == 0 then return nil end

    -- 「政」判据
    local meritOK, detail
    if rankId == "junshou" then
        -- 郡守：该郡**不欠缴**的省占比 ≥ 阈值（照汉「上计」的钱谷入出）
        local ok, total = 0, 0
        for _, pid in ipairs(pids) do
            local p = gs.provinces[pid]
            if p and not p.isOcean and not p.isWasteland then
                total = total + 1
                if not p.quotaShort then ok = ok + 1 end
            end
        end
        meritOK = total > 0 and (ok / total) >= (c.JUNSHOU_QUOTA_OK or 0.6)
        detail = string.format("辖区%d/%d省完成定额", ok, total)
    else
        -- 刺史：该州**查出贪官数**（照汉「六条问事」监察郡守）
        local n = 0
        local s = M.ensure(gs)
        for _, pid in ipairs(pids) do
            ---@type table|nil
            local rec = s.records[pid]
            if rec and rec.verdict == "greed" then n = n + 1 end
        end
        meritOK = n >= (c.CISHI_CATCH_MIN or 1)
        detail = string.format("查出贪官 %d 名", n)
    end
    r.meritDetail = detail

    -- 「守」：辖区内无贪腐曝光
    local integrity = true
    for _, pid in ipairs(pids) do
        local p = gs.provinces[pid]
        if p and p.corruptionExposed == true then integrity = false break end
    end

    -- 「才」：本职属性（郡守=管理，刺史=谋略）
    local attr = rankId == "junshou" and "management" or "intrigue"
    local talent = num(holder[attr], 0) >= (c.MGT_MIN or 3)

    -- ⚠️ 2026-10-20 修：中层官的「政」（辖区治理）是**核心指标** ——
    --   若按"四格过3项"，守+才+年 就有 3 项，「政」完全不起作用（反向验证时发现）。
    --   故改为：**「政」不过 → 直接劣等**（辖区没管好，别的再好也不算称职）。
    local passed = (integrity and 1 or 0) + (meritOK and 1 or 0) + (talent and 1 or 0) + 1  -- 年默认过
    r.grid = { passed = passed }
    if not meritOK then
        r.verdict, r.reason = "demote", string.format("辖区治理不称职（%s），考绩劣等", detail)
    elseif passed >= (c.PASS_COUNT or 3) then
        r.verdict, r.reason = "promote", string.format("四格过 %d 项（%s），考绩优等", passed, detail)
    else
        r.verdict, r.reason = "demote", string.format("四格仅过 %d 项（%s），考绩劣等", passed, detail)
    end
    return r
end

--- 执行中层官考课结果
---@param gs table
---@param factionId number
---@param rankId string
---@param groupIdx number
---@param holder table
---@param r table
function M.applyMiddle(gs, factionId, rankId, groupIdx, holder, r)
    local c = cfg()
    local Cmd = require("systems.CommanderySystem")
    if r.verdict == "retire" then
        Cmd.clearHolder(gs, factionId, rankId, groupIdx)
        M.notify(gs, r, "致仕")
    elseif r.verdict == "promote" then
        holder.loyalty = math.min(100, num(holder.loyalty, 50) + (c.REWARD_LOYALTY or 10))
        -- 升迁：郡守→刺史；刺史→入朝（走 CommanderySystem.promote 的链路）
        local ok, newRank, why = require("systems.CommanderySystem").promote(gs, factionId, holder.id)
        if ok then
            r.promotedTo = newRank
            M.notify(gs, r, "考绩优等，" .. tostring(why or "升迁"))
        else
            M.notify(gs, r, "考绩优等")
        end
    elseif r.verdict == "demote" then
        local fine = num(holder.personal and holder.personal.gold, 0) * (c.FINE_RATIO or 0.5)
        if holder.personal then holder.personal.gold = num(holder.personal.gold, 0) - fine end
        holder.loyalty = math.max(0, num(holder.loyalty, 50) - (c.PENALTY_LOYALTY or 10))
        M.notify(gs, r, "考绩劣等，罚俸")
    end
end

--- 执行一次考课（全国县令）→ 返回结果列表
---@param gs table
---@param t table|nil
---@return table[] results
function M.run(gs, t)
    local s = M.ensure(gs)
    local now = monthIndex(t)
    local Finance = require("systems.LocalFinance")
    local Context = require("core.PlayerContext")
    local results = {}

    -- 定额结算（2026-10-20 补）：先按本期实缴算出各省级 `p.quotaShort`，
    --   供下面「政」格判定；结算后 QuotaSystem 会清零本期计数，进入下一期。
    --   ⚠️ 这一步**不受 RATING_ENABLED 影响**：加征（TaxDisposal）与玩家上缴
    --      都依赖 quotaPaid 的周期性清零，停掉会让定额永久卡死。
    require("systems.QuotaSystem").settle(gs)
    s.lastYear = num(t and t.year, s.lastYear)

    if cfg().RATING_ENABLED == false then
        -- 2026-11-07 用户："把考课系统本身停用"。
        --   只保留上面的定额周期结算，跳过考核评分/升迁处分/致仕/朝官升迁。
        return results
    end

    -- 全国考课上下文缓存（2026-10-20 性能）：按国缓存御史/科技，避免逐省重扫全国人物
    local ctxCache = {}

    -- ⚠️ 批量模式（2026-10-20 性能）：考课时会逐人 promote/dismiss，
    --   而每次都会触发 Finance.reconcile（全表扫描 ~1.4 ms）→ 上百次 = 上百 ms。
    --   开批量模式跳过，考课结束后统一 reconcile 一次。
    --   2026-10-21：改走 beginBatch（**计数式，支持嵌套**）——考课本身可能被
    --   月结调用（月结也开了批量），布尔式会被这里提前清掉。
    Finance.beginBatch(gs)

    for _, ap in pairs(gs.localFinanceState and gs.localFinanceState.appointments or {}) do
        if ap.active ~= false then
            local r = M.assessOne(gs, ap.provinceId, ap, now, ctxCache)
            if r then
                M.apply(gs, ap, r)
                results[#results + 1] = r
                s.records[ap.provinceId] = r
            end
        end
        MonthWork.checkpoint("assessment.county")
    end

    -- 郡守/刺史考课（2026-10-20 补，中层官员）：辖区=若干省，照汉「上计」/「六条问事」。
    do
        local Cmd = require("systems.CommanderySystem")
        for _, f in pairs(gs.factions or {}) do
            if f.alive ~= false then
                -- ⚠️ 郡守/刺史任命存在 `commanderyState.appointments`（由 Cmd.ensure 建），
                --   不在 assessmentState（2026-10-20 修：原先误读 s2.appointments → nil 崩溃）
                local cmdState = Cmd.ensure(gs)
                local byFaction = cmdState.appointments[f.id] or {}
                for _, rankId in ipairs({ "junshou", "cishi" }) do
                    local byGroup = byFaction[rankId] or {}
                    for gi, actorId in pairs(byGroup) do
                        local holder = Context.find(gs, actorId)
                        if holder and holder.alive ~= false then
                            local r = M.assessMiddle(gs, f.id, rankId, gi, holder)
                            if r then
                                M.applyMiddle(gs, f.id, rankId, gi, holder, r)
                                results[#results + 1] = r
                                s.records["mid:" .. rankId .. ":" .. tostring(gi)] = r
                            end
                        end
                        MonthWork.checkpoint("assessment.middle")
                    end
                end
            end
        end
    end

    -- 朝官考课（2026-10-20 补）：朝官**无辖区**，用「部门指标」当「政」格。
    --   只给 4 个关键职配指标（户部→税收、兵部→兵力、御史→抓贪、吏部→任免）；
    --   其余朝官「政」格默认过（只看守/才/年）。
    --   考绩优等 → 走朝官升迁链（promoteToCourt，按 tier/order 逐级迁转）。
    do
        local CS = require("systems.CharacterSystem")
        local dutyCache = {}   -- 按国缓存部门指标（性能：避免每国重复全图扫描）
        for _, f in pairs(gs.factions or {}) do
            if f.alive ~= false then
                for _, post in ipairs(CS.POSTS) do
                    local holder = CS.getHolder(gs, f.id, post.id)
                    if holder and holder.alive ~= false then
                        local r = M.assessCourtier(gs, f.id, post, holder, dutyCache)
                        if r then
                            M.applyCourt(gs, f.id, post, holder, r)
                            results[#results + 1] = r
                            s.records["court:" .. tostring(post.id)] = r
                        end
                    end
                    MonthWork.checkpoint("assessment.court")
                end
            end
        end
    end

    -- 考课后清零累计私吞（新任期重新计数）
    for _, p in pairs(gs.provinces or {}) do
        p.taxSiphonTotal = 0
        p.corruptionExposed = nil
        p.inspected = nil
        MonthWork.checkpoint("assessment.reset")
    end

    -- 退出批量模式，统一 reconcile 一次（2026-10-20 性能）
    --   计数式：只有减到 0 才真正 reconcile（若本层是月结内层，就交给月结做）。
    if Finance.endBatch(gs) then
        local okR, errR = pcall(function() Finance.reconcile(gs) end)
        if not okR then print("[Assessment] ⚠️ 批量 reconcile 失败：" .. tostring(errR)) end
    end

    if #results > 0 then
        print(string.format("[Assessment] 考课完成：%d 名县令，升%d 降%d 黜%d 致仕%d",
            #results,
            M.count(results, "promote"), M.count(results, "demote"),
            M.count(results, "greed") + M.count(results, "cruel"), M.count(results, "retire")))
    end
    return results
end

--- 统计某结论的条数（报告用）
---@param results table[]
---@param verdict string
---@return number
function M.count(results, verdict)
    local n = 0
    for _, r in ipairs(results) do if r.verdict == verdict then n = n + 1 end end
    return n
end

--- 执行处分（就地改状态）
---@param gs table
---@param ap table
---@param r table
function M.apply(gs, ap, r)
    local Context = require("core.PlayerContext")
    local gov = Context.find(gs, ap.actorId)
    if not gov then return end
    local c = cfg()
    local Finance = require("systems.LocalFinance")

    if r.verdict == "greed" or r.verdict == "cruel" then
        -- 革职：需要国君代理授权
        local f = gs.factions[ap.factionId]
        local ruler = f and Context.actualGovernor(gs, f.id)
        if ruler then Finance.dismiss(gs, ruler.id, ap.provinceId) end
        gov.loyalty = math.max(0, num(gov.loyalty, 50) - (c.PENALTY_LOYALTY or 10))
        M.notify(gs, r, "革职")
    elseif r.verdict == "retire" then
        local f = gs.factions[ap.factionId]
        local ruler = f and Context.actualGovernor(gs, f.id)
        if ruler then Finance.dismiss(gs, ruler.id, ap.provinceId) end
        M.notify(gs, r, "致仕")
    elseif r.verdict == "promote" then
        gov.loyalty = math.min(100, num(gov.loyalty, 50) + (c.REWARD_LOYALTY or 10))
        -- 官阶（2026-10-19 批 4）：考课优等 → 尝试升迁（县令→郡守→刺史→入朝）
        local ok, newRank, why = require("systems.CommanderySystem").promote(gs, ap.factionId, gov.id)
        if ok then
            r.promotedTo = newRank
            r.promoteReason = why
            M.notify(gs, r, "考绩优等，" .. tostring(why or "升迁"))
        else
            M.notify(gs, r, "考绩优等")
        end
    elseif r.verdict == "demote" then
        -- 罚俸：扣私库
        local fine = num(gov.personal and gov.personal.gold, 0) * (c.FINE_RATIO or 0.5)
        if gov.personal then gov.personal.gold = num(gov.personal.gold, 0) - fine end
        gov.loyalty = math.max(0, num(gov.loyalty, 50) - (c.PENALTY_LOYALTY or 10))
        M.notify(gs, r, "考绩劣等，罚俸")
    end
end

--- 给玩家发一条消息（只有本国才提示）
---   朝官结果（无 provinceId）按「该官在本国」判断。
---@param gs table
---@param r table
---@param action string
function M.notify(gs, r, action)
    if not gs.addMessage then return end
    local pf = gs.playerFactionId and gs.factions and gs.factions[gs.playerFactionId]
    if not pf then return end
    if r.court then
        -- 朝官：只要该官属于玩家势力就提示
        local holder = require("core.PlayerContext").find(gs, r.actorId)
        if holder and holder.factionId == gs.playerFactionId then
            gs.addMessage(string.format("京察：%s（%s）——%s",
                tostring(r.name), tostring(r.postName), tostring(action)), "system")
        end
        return
    end
    if pf.provinces then
        for _, pid in ipairs(pf.provinces) do
            if pid == r.provinceId then
                gs.addMessage(string.format("考课：%s（%s）——%s", tostring(r.name), tostring(action), tostring(r.reason)), "system")
                return
            end
        end
    end
end

--- 月度钩子：只在**真的跨年**时判断是否到了考课周期
---   用 `p.time.year` 判跨年（读档重放时年月不变，不会误触发）。
---@param gs table
---@param t table
function M.onMonth(gs, t)
    if not gs or not t or type(t.year) ~= "number" then return end
    local s = M.ensure(gs)
    if s.lastYear == nil then
        s.lastYear = t.year      -- 第一次：记录基准，不在当年考
        return
    end
    if t.year == s.lastYear then return end   -- 没跨年（同一年内）
    local periodYears = math.max(1, math.floor((cfg().PERIOD_MONTHS or 24) / 12))
    if (t.year - s.lastYear) >= periodYears then
        M.run(gs, t)
    end
end

--- 注入依赖
---@param t table
function M.setDeps(t)
    for k, v in pairs(t or {}) do deps[k] = v end
end

--- 安装：挂 month 钩子（只挂一次）
function M.install()
    local Hooks = require("systems.Hooks")
    if M._installed then return end
    M._installed = true
    Hooks.on("month", function(p)
        M.onMonth(p.gameState, p.time)
    end)
end

M.deps = deps

-- =========================================================================
-- 模组开关（2026-11-15）：考课**归属「人物与官制」**（模组 100007），不单独设 id
--
--   用户定（2026-11-15）："考课和郡县应该算作人物里的" —— 它们运算的对象
--   全是官员（县令/郡守的政绩与贪腐），没有人物就没有任何输入。
--   所以这里跟的是 Features.on("people")，与 CharacterSystem 同一开关。
--
--   关掉后：不考核、不暴露贪腐、不算配额；已有评定记录保留在存档里。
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

    -- 月结：不考核（这是唯一一个真正会被调到的写入口）
    proxy.run = function() end
    proxy.onMonth = function() end

    -- 数值查询：给中性值（调用方直接参与运算，不能给 nil）
    proxy.quotaRatio = function() return 0 end       -- 配额比例，0 = 没有额外配额
    proxy.exposeChance = function() return 0 end     -- 贪腐暴露率，0 = 不会被考课抓到
    proxy.count = function() return 0 end
    proxy.score = function() return 0 end

    -- 结构查询：给"空但形状正确"的结果
    proxy.assessOne = function() return nil end
    proxy.assessCourtier = function() return nil end
    proxy.assessMiddle = function() return nil end
    proxy.applyCourt = function() end
    proxy.applyMiddle = function() end
    proxy.apply = function() end
    proxy.notify = function() end
    proxy.ensure = function() end

    proxy.install = function() end

    return proxy
end

if not M.isEnabled() then
    print("[AssessmentSystem] 人物模组未启用 → 空代理模式（不考核、不暴露贪腐）")
    return makeDisabled()
end

return M
