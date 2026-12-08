-- ============================================================================
-- GameLoader.lua — 读档恢复（2026-10-10 从 main.lua 拆出，173 行）
--
-- 把 SaveManager.load() 的数据灌回 GameState：势力/省份/外交/时间/军事/事件，
--   然后 BuildGameUI() 重建界面。**同一份存档 → 同一个世界**。
--
-- 拆分模式：导出 M.continueGame(savedData)；依赖通过 setDeps 注入。
--   currentPhase_ 是 main.lua 的 local → 用注入的 setPhase 写。
-- ============================================================================

local M = {}
local MonthWork = require("core.MonthWork")
local StartPreparation = require("core.StartPreparation")
local StaggeredAI = require("systems.StaggeredAI")
local ResourcesData = require("data.Resources")

---@type table<string, any>
local deps = {}

--- 分离调用方档案和运行态；恢复器会补字段，不能写坏供连续读档的同一份输入。
---@param value any
---@return any
local function copyData(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in pairs(value) do out[key] = copyData(item) end
    return out
end

--- 只恢复有效人物ID→true，JSON字符串键统一为运行态数字键。
---@param source any
---@return table<number, boolean>
local function wantedOf(source)
    local out = {}
    for key, value in pairs(type(source) == "table" and source or {}) do
        local id = (type(key) == "number" or type(key) == "string") and tonumber(key) or nil
        if value == true and id and id == id and id > 0 and id < math.huge and id % 1 == 0 then
            out[math.floor(id)] = true
        end
    end
    return out
end

--- 日序是有限number；无值/错类型保持nil，不把未劫掠伪造成第0天。
---@param value any
---@return number|nil
local function finiteDay(value)
    if type(value) == "number" and value == value and value > -math.huge and value < math.huge then
        return value
    end
    return nil
end

function M.continueGame(savedData)
    if not MonthWork.canMutate() or not StartPreparation.canMutate()
        or (deps.TimeSystem.hasContinuation() and not deps.TimeSystem.isFailed() and not StaggeredAI.isFailed(deps.GameState))
        or StaggeredAI.getStatus(deps.GameState).running then
        return false, "世界推进尚未完成，暂不能读档换局"
    end
    local source = savedData or deps.SaveManager.load()
    if not source then
        print("[Main] 无存档，返回主菜单")
        deps.ShowMainMenu()
        return
    end
    local data = copyData(source)
    deps.setPhase("playing")

    -- 读档进入游戏 → 无缝切换到战略地图曲《运筹帷幄》
    deps.MusicManager.play("ycww")

    -- 1. 重建基础状态（静态数据从 Provinces.data / deps.Factions.data 重建）
    deps.GameState.init(data.playerFactionId)

    -- 1.2 战争迷雾开关（2026-09-24）：以存档为准（deps.GameState.init 是从选国页设置推的，
    --     读档时那条线不该生效）。老存档没有这个字段 → 保持 init 的默认（关）。
    if data.fogOfWar ~= nil then
        deps.GameState.fogOfWar = data.fogOfWar == true
        deps.GameState.fogCache_ = nil
        print(string.format("[Fog] 读档恢复战争迷雾：%s", deps.GameState.fogOfWar and "开" or "关"))
    end

    -- 1.5 事件运行时由init先清局；保存的待办在国家/人物/时间恢复后重建。

    -- 1.55 AI 备战队列（2026-10-27）：老存档没有这个字段 → 空表。
    deps.GameState.warPrep = data.warPrep or {}

    -- 1.6 模组自己的**全局**格子（2026-09-14 · 洞 2）：整格恢复。
    --     老档没有 modState → 兜底成空表（deps.GameState.init 已经建了一个，这里只覆盖）
    deps.GameState.mods = data.modState or deps.GameState.mods or {}

    -- 1.7 人物 id 计数器（2026-09-17）：跟存档一起恢复，避免读档后新人物撞 id
    -- 人物生死开关（2026-09-28）：老存档没有这个字段 → 视为开启
    deps.GameState.mortalityEnabled = data.mortalityEnabled ~= false
    -- 难度与AI侵略度（2026-10-24）：以存档为准；老档没有 → 普通(2)
    deps.GameState.difficulty = tonumber(data.difficulty) or 2
    deps.GameState.aggression = tonumber(data.aggression) or 2
    -- 沙盒模式（2026-10-24）：老档没有 → 关闭
    deps.GameState.sandboxMode = data.sandboxMode == true
    if data.characterNextId then
        require("systems.CharacterSystem")._nextId = data.characterNextId
    end
    -- 侠客稍后在国家人物和亡故档案恢复后替换，避免与正规人物ID重复。

    -- 2. 应用势力动态字段
    local preservedCharacters = {}
    if data.factions then
        for key, saved in pairs(data.factions) do
            local fid = tonumber(key)
            local f = deps.GameState.factions[fid]
            if not f and fid and fid > 0 and fid % 1 == 0 and type(saved) == "table" then
                -- 动态国家只重建数据壳，不重放建国/占领、不给资源、不重新抽ID或国色。
                f = { id = fid, provinces = {}, characters = {}, consorts = {}, traits = {},
                    taxRate = 2, diplomacyBonus = 0, militaryPenalty = 0,
                    bonuses = { diplomacy = 0, military = 0, trade = 0, defense = 0, farming = 0, militaryPenalty = 0 } }
                deps.GameState.factions[fid] = f
                print(string.format("[Load] 恢复动态国家实体 %d", fid))
            end
            if f then
                f.name = saved.name or f.name
                f.fullName = saved.fullName or f.fullName
                f.color = saved.color or f.color
                f.culture = saved.culture -- 国家历史快照不随迁都重算；老档缺项不沿前局。
                f.gold      = saved.gold or 0
                f.food      = saved.food or 0
                f.armySize  = saved.armySize or 0
                f.prestige  = saved.prestige or 0
                f.stability = saved.stability or 0
                f.morale    = saved.morale or 100
                f.alive     = saved.alive
                f.wantedWanderers = wantedOf(saved.wantedWanderers) -- 旧档缺项清空，不沿前局。
                f.vassalOf  = saved.vassalOf
                if saved.capitalId then f.capitalId = saved.capitalId end
                if saved.aiPersonality then f.aiPersonality = saved.aiPersonality end
                if saved.leader then f.leader = saved.leader end
                -- 人物/官职/后宫 + 特质（2026-09-17）：特质是"人"的一部分，必须随档走
                if type(saved.characters) == "table" then
                    f.characters = saved.characters
                    preservedCharacters[fid] = true
                end
                if saved.consorts then f.consorts = saved.consorts end
                f.leaderId = saved.leaderId
                f.regentId = saved.regentId
                f.tempModifiers = saved.tempModifiers or {}
                if saved.policies then f.policies = saved.policies end
                if saved.policyAxes then f.policyAxes = saved.policyAxes end
                f.reformsKnown = saved.reformsKnown or {} -- 不调用解锁/实行，避免通知与重复收费。
                if saved.reforms then f.reforms = saved.reforms end
                if saved.reformEffects then f.reformEffects = saved.reformEffects end
                -- 科技与在研（含建筑累计的小数进度）；旧档明确清空，不沿用初始化值。
                f.techs = saved.techs or {}
                f.research = saved.research
                if saved.provinces then f.provinces = saved.provinces end
                -- 资源注册表（2026-09-13）：注册型资源（积分/人力…）随档恢复；
                -- 老档没有这个字段 → 下面 ensure 会补上初始值
                if saved.resources then f.resources = saved.resources end
                -- 模组自己的格子（2026-09-14 · 洞 2）：整格恢复
                --   ⚠️ 老档没有这字段 → **必须兜底成空表**，不能留 nil（模组会往上写）
                f.mods = saved.mods or {}
                ResourcesData.ensure(f)
            end
        end
    end

    -- 3. 应用省份动态字段（ownerId / garrison / stability / population）
    if data.provinceStates then
        for key, ps in pairs(data.provinceStates) do
            local pid = tonumber(key)
            local p = deps.GameState.provinces[pid]
            if p then
                p.ownerId     = ps.ownerId
                if type(ps.culture) == "string" then p.culture = ps.culture end
                p.occupiedBy  = ps.occupiedBy
                p.garrison    = ps.garrison or 0
                -- 混编（2026-09-24）：兵种构成。老存档没有这个字段 → 置 nil，
                --   读取时 Units.mixOf 会自动按该势力主力兵种兜底
                p.unitMix     = ps.unitMix
                -- 驻军士气（2026-09-26）：老存档没有 → 默认满
                p.morale      = ps.morale or 100
                p.stability   = ps.stability or 60
                -- 民心（2026-10-19 考课制批 1）：老存档没有 → 默认 60；维护开关默认关
                p.mood        = ps.mood or 60
                p.orderMaintain = ps.orderMaintain == true
                p.orderMaintainOff = ps.orderMaintainOff == true
                -- 民变冷却（2026-10-24）：老档没有 → nil（视为不在冷却）
                p.moodRevoltUntil = tonumber(ps.moodRevoltUntil) or nil
                p.raidLastDay = finiteDay(ps.raidLastDay) -- 未劫掠/旧档缺项保持nil。
                -- 本月私吞额（2026-10-19 批 2）：老存档没有 → 0（下月月结重算）
                p.taxSiphon   = ps.taxSiphon or 0
                -- 考课（2026-10-19 批 3）：老存档没有 → 默认值
                p.taxSiphonTotal    = ps.taxSiphonTotal or 0
                p.corruptionExposed = ps.corruptionExposed == true
                p.quotaShort        = ps.quotaShort == true
                p.inspected         = ps.inspected == true
                -- 上缴定额（2026-10-20 补）：老存档没有 → 0（下月月结重算定额）
                p.quotaTarget       = ps.quotaTarget or 0
                p.quotaPaid         = ps.quotaPaid or 0
                p.extortedThisMonth = ps.extortedThisMonth or 0
                p.population  = ps.population or 0
                p.isWasteland = ps.isWasteland or false

                -- 自愈：无主地不该有驻军（2026-09-26）
                --   老存档里可能残留 ownerId=nil + garrison>0 的矛盾数据
                --   （上一版"无主地只设 occupiedBy"造成的）——地图画成灰色却挂着
                --   "?" + 兵力数字的旗标，看起来像"无主但有守军"谁也占不了。
                --   这里统一清掉：无主地（非废土）驻军归零。
                if not p.ownerId and not p.isWasteland and (p.garrison or 0) > 0 then
                    print(string.format("[Load] 修正无主地残留驻军：省 %s 驻军 %d → 0",
                        tostring(p.name or pid), p.garrison))
                    p.garrison = 0
                    p.occupiedBy = nil
                end
            end
        end
    end

    -- 4. 重建 factionProvinces 反向索引（依据省份 ownerId）
    deps.GameState.factionProvinces = {}
    for fid, _ in pairs(deps.GameState.factions) do
        deps.GameState.factionProvinces[fid] = {}
    end
    for pid, p in pairs(deps.GameState.provinces) do
        if p.ownerId and deps.GameState.factionProvinces[p.ownerId] then
            local tbl = deps.GameState.factionProvinces[p.ownerId]
            tbl[#tbl + 1] = pid
        end
    end

    -- 5. 外交关系
    deps.GameState.relations = {}
    if data.relations then
        for key, rel in pairs(data.relations) do
            local a, b = key:match("^(%d+)_(%d+)$")
            if a and b then
                local ai, bi = tonumber(a), tonumber(b)
                local rec = {
                    value         = rel.value or 0,
                    atWar         = rel.atWar or false,
                    peaceCooldown = rel.peaceCooldown or 0,
                }
                deps.GameState.relations[ai] = deps.GameState.relations[ai] or {}
                deps.GameState.relations[ai][bi] = rec
                deps.GameState.relations[bi] = deps.GameState.relations[bi] or {}
                deps.GameState.relations[bi][ai] = rec
            end
        end
    end

    -- 缺省外交只补中立格，已保存关系不覆盖；动态国家下次建国需要完整行列。
    for fid in pairs(deps.GameState.factions) do
        deps.GameState.relations[fid] = deps.GameState.relations[fid] or {}
    end
    for fid in pairs(deps.GameState.factions) do
        for otherId in pairs(deps.GameState.factions) do
            if fid ~= otherId and not deps.GameState.relations[fid][otherId] then
                deps.GameState.relations[fid][otherId] = { value = 0, atWar = false, peaceCooldown = 0 }
            end
        end
    end

    -- 6/7. 军事字段共用独立恢复器：兵源/战斗/军令/战争/统帅/和谈与真实总账。
    -- 省份归属、驻军及混编仍由上面的原有加载逻辑负责；旧档不沿用上一局军事残留。
    require("save.MilitarySave").restore(deps.GameState, data)

    -- 7.5 人物官职迁移（2026-10-13 E1）：旧档 c.post（字符串）→ c.posts 表。
    --   必须在人物恢复之后、任何读 posts 的逻辑（UI/AI/修正器）之前。
    -- 家族档案必须先于人物索引/注册恢复；旧档不沿用上一局的谱系和任务。
    deps.GameState.familyState = data.familyState
    -- 2026-11-14：游侠并入 people 开关 —— 关掉人物时不恢复游侠数据
    --   （数据仍留在档里，重新开启模组后照常读回）。
    do
        local okF, Features = pcall(require, "core.Features")
        local peopleOn = true
        if okF and type(Features) == "table" and type(Features.on) == "function" then
            peopleOn = Features.on("people")
        end
        if peopleOn then
            require("systems.WandererSystem").restore(deps.GameState, data.wanderers)
        else
            deps.GameState.wanderers = {}
        end
    end
    deps.GameState.successionState = data.successionState
    require("systems.PersonSuccession").ensure(deps.GameState)
    require("systems.CharacterSystem").migratePosts(deps.GameState)
    require("systems.CharacterSystem").ensureInit(deps.GameState, nil, preservedCharacters)
    require("systems.FamilySystem").ensure(deps.GameState, data.time)
    deps.GameState.playerCharacterId = data.playerCharacterId
    deps.GameState.viewFactionId = data.viewFactionId
    deps.GameState.playerContextVersion = data.playerContextVersion
    deps.GameState.playerCharacterRecord = data.playerCharacterRecord
    require("core.PlayerContext").restore(deps.GameState)

    -- 7.6 建筑状态先恢复再补结构；旧档缺字段明确清空，不能继承上局。
    deps.GameState.buildingState = data.buildingState
    -- 旧档缺地方财政须明确清空；先共同赋值，再迁移稳定公共账户/付款字段。
    deps.GameState.localFinanceState = data.localFinanceState
    -- 考课 / 官阶（2026-10-19 批 3+4）：旧档缺 → nil，各自 ensure 时重建（不继承上局）
    deps.GameState.assessmentState = data.assessmentState
    deps.GameState.commanderyState = data.commanderyState
    deps.GameState.playerPublicAccountId = data.playerPublicAccountId
    require("systems.BuildingSystem").ensure(deps.GameState)
    require("systems.LocalFinance").ensure(deps.GameState)
    -- 科技模块关闭时跳过重放：不往修正器管道挂任何科技规则，
    --   已经存下来的 f.techs 保留在档里（重新开启模组后照常生效）。
    local techOn = true
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function" then
            techOn = Features.on("tech")
        end
    end
    if techOn then
        require("systems.TechSystem").reapplyAll(deps.GameState)
    end

    -- 8. 时间
    deps.TimeSystem.restore(data.time)
    local Core = require("systems.CoreSystem")
    Core.restoreHistory(deps.GameState, data)
    Core.registerHooks()
    require("systems.CharacterSystem").processRegency(deps.GameState)
    require("systems.PersonSuccession").process(deps.GameState, data.time)
    require("systems.LocalFinance").reconcile(deps.GameState)
    deps.GameState.speed = select(1, deps.TimeSystem.getSpeed())
    deps.GameState.paused = deps.TimeSystem.isPaused()
    require("systems.EventSystem").restore(deps.GameState, data.eventState)
    -- 对象、身份与历法全部恢复后再复绑稳定ID；坏队列不能静默当成新局重跑。
    local restored, restoreError = StaggeredAI.restore(deps.GameState, data.staggeredAI, deps.TimeSystem.getState())
    if not restored then
        deps.TimeSystem.pause()
        print("[Main] 错峰AI恢复失败：" .. tostring(restoreError))
        deps.ShowMainMenu()
        return false, restoreError
    end

    -- 9. 重新注册月度/每日/年度回调 + 构建 deps.UI
    deps.TimeSystem.onNamed("month", "game.month", function(t)
        OnNewMonth(t)
    end)
    deps.TimeSystem.onNamed("day", "game.day", function(t)
        deps.OnNewDay(t)
    end)
    deps.TimeSystem.onNamed("year", "game.year", function(t)
        deps.GameState._successionYearInProgress = true
        local CS = require("systems.CharacterSystem")
        CS.processYear(deps.GameState, t)
        deps.LeaderSystem.processYear(deps.GameState, t)
        -- 合法配偶家庭的年度生育统一交给 FamilySystem，避免双生育。
        CS.processYearBirths(deps.GameState, t)
        -- 幼主成年 → 亲政
        CS.processRegency(deps.GameState)
        -- 游方士人上门（每年 25% 概率来一位求仕者）
        CS.processYearWanderers(deps.GameState)
        deps.GameState._successionYearInProgress = nil
        require("systems.PersonSuccession").process(deps.GameState, t)
        require("systems.LocalFinance").reconcile(deps.GameState)
        -- 脚本钩子（2026-09-13）：给"每年"开一个口子
        require("systems.Hooks").fire("year", { gameState = deps.GameState, time = t })
    end)
    deps.BuildGameUI()

    deps.GameState.addMessage("读档成功，继续你的霸业！", "system")
    print("[Main] 读档成功")
end


--- 注入 main.lua 的模块级依赖
---@param t table { GameState, TimeSystem, UI, Factions, LeaderSystem, MusicManager, SaveManager, BuildGameUI, ShowMainMenu, OnNewDay, setPhase }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
