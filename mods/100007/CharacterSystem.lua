-- ============================================================================
-- CharacterSystem.lua — 人物 / 官职 / 后宫（2026-09-16）
--
-- 设计口径（用户拍板）：
--   * **属性挂在"人"身上，不挂在国家/君主身上** —— 一个人去当官、当祭司、
--     当将军，走到哪个位置，那套属性就在哪个位置生效
--   * 五维用 CK3 那套（用户："你这个太古代了听不懂，还不如直接用他的那个"）：
--       外交 diplomacy / 军事 military / 管理 management / 谋略 intrigue / 学识 learning
--     1~5，**3 = 基准**（与旧的 文治/武功/外交 口径一致：每点 ±5%）
--   * 职位用**各朝代最耳熟的官名**（用户："给我拼凑这些知名的职位——宰相、大将军、六部"）：
--       三公（丞相/大将军/御史大夫）+ 六部（吏户礼兵刑工）+ 学官（太史令）
--
-- 与旧系统的关系（**零破坏迁移**）：
--   * `faction.leader` 仍然存在、仍被 LeaderSystem 读写（经济/军事/外交的修正器照旧跑）
--   * 本系统只是把君主**同时**登记成 `faction.characters` 里的一员（post = "君主"），
--     并把五维补齐（leader.admin → management、leader.diplo → diplomacy、
--     leader.military → military，另加 intrigue/learning）
-- ============================================================================

local Names = require("data.Names")
local StartPreparation = require("core.StartPreparation")
local Traits = require("data.Traits")
-- 历练结算时才需要；EconomySystem 顶部依赖本模块，只能惰性解析。
local EconomyCache
local function economySystem()
    if not EconomyCache then EconomyCache = require("systems.EconomySystem") end
    return EconomyCache
end

local CharacterSystem = {}

--- 五维的展示名（顶栏/面板统一用这里，改口径只改一处）
CharacterSystem.ATTRS = {
    { id = "diplomacy",  name = "外交" },
    { id = "military",   name = "军事" },
    { id = "management", name = "管理" },
    { id = "intrigue",   name = "谋略" },
    { id = "learning",   name = "学识" },
}

--- 职位表（三公 + 六部 + 学官）
--- attr = 用哪一维；mod = 走修正器管道时的键与系数
--- mod.per = 该维**每高出基准 1 点**带来的加成（3 = 基准 → 0）
--- mod.op  = "mul"（百分比，默认）| "flat"（直接加数）
---
--- 层级（2026-10-20 补，朝官升迁链）：照汉唐官制加 tier / order。
---   tier 越大越高（照《汉书·百官公卿表》+《唐六典》）：
---     4 = 三公（丞相/大将军，汉"万石"）
---     3 = 御史大夫（副相，汉"中二千石"）
---     2 = 六部尚书（九卿，汉"中二千石"）
---     1 = 太史令（低位技术官）
---   order = **同 tier 内的位次**（照唐制"前行/中行/后行"）：
---     前行（吏、兵）> 中行（刑、户）> 后行（工、礼）；太史令最低。
---   升迁 = 按 (tier, order) 向上找空缺；同 tier 内先升 order。
CharacterSystem.POSTS = {
    { id = "chancellor",     name = "丞相",     attr = "management", tier = 4, order = 20, mod = { key = "goldIncome",     per = 0.03 } },
    { id = "generalissimo",  name = "大将军",   attr = "military",   tier = 4, order = 10, mod = { key = "recruit",        per = 0.04 } },
    { id = "censor",         name = "御史大夫", attr = "intrigue",   tier = 3, order = 10, mod = { key = "stabilityDelta", per = 0.5, op = "flat" } },
    -- 六部尚书：同 tier 2，order 照唐制"前行/中行/后行"
    { id = "minister_personnel", name = "吏部尚书", attr = "management", tier = 2, order = 60, mod = { key = "stabilityDelta", per = 0.4, op = "flat" } },
    { id = "minister_war",       name = "兵部尚书", attr = "military",   tier = 2, order = 50, mod = { key = "foodIncome",     per = 0.04 } },
    { id = "minister_justice",   name = "刑部尚书", attr = "intrigue",   tier = 2, order = 40, mod = { key = "stabilityDelta", per = 0.4, op = "flat" } },
    { id = "minister_revenue",   name = "户部尚书", attr = "management", tier = 2, order = 30, mod = { key = "goldIncome",     per = 0.05 } },
    { id = "minister_works",     name = "工部尚书", attr = "learning",   tier = 2, order = 20, mod = { key = "popGrowth",      per = 0.05 } },
    { id = "minister_rites",     name = "礼部尚书", attr = "diplomacy",  tier = 2, order = 10, mod = { key = "diploImprove",   per = 1.0, op = "flat" } },
    { id = "astrologer",         name = "太史令",   attr = "learning",   tier = 1, order = 10, mod = { key = "goldIncome",     per = 0.02 } },
}

--- 后宫位号（按位次从高到低；先秦用 夫人/嫔/世妇/御 那一套）
CharacterSystem.CONSORT_RANKS = { "夫人", "嫔", "世妇", "御" }

-- ---------------------------------------------------------------------------
-- 人物生成
-- ---------------------------------------------------------------------------
--- 随机一维（1~5，3 居多）
---@return integer
local function rollAttr()
    local r = math.random()
    if r < 0.08 then return 5 end
    if r < 0.28 then return 4 end
    if r < 0.70 then return 3 end
    return 2
end

--- 造一个新人
---@param factionId number
---@param gender string "男"|"女"
---@param ageMin number
---@param ageMax number
---@return table
local function makeCharacter(factionId, gender, ageMin, ageMax)
    local person = Names.randomPerson()
    local id = CharacterSystem._nextId or 1
    CharacterSystem._nextId = id + 1
    local c = {
        id = id,
        name = person.name,
        titleFrom = person.title,          -- 出身/自称（"布衣李悝"那种）
        age = math.random(ageMin, ageMax),
        gender = gender,
        diplomacy = rollAttr(),
        military = rollAttr(),
        management = rollAttr(),
        intrigue = rollAttr(),
        learning = rollAttr(),
        loyalty = math.random(40, 80),
        factionId = factionId,
        posts = nil,                       -- 官职表 { [postId]=true }（2026-10-13 E1：一人可多职）
        post = nil,                        -- ⚠️ 旧字段，读档迁移后清空；勿再写
        isRuler = false,                   -- 君主身份（与官职分离，可兼任）
        alive = true,
        ancestryKnown = true,             -- 程序生成的创始人；旧档注册不补此标记
    }
    -- 特质（2026-09-17，照 CK3）：1~2 个，第 3 个约 1/4 概率
    Traits.roll(c, math.random(1, 4) == 1 and 3 or 2)
    Traits.applyAttrs(c)                   -- 特质带来的属性修正（如"勇敢"军事 +2）
    return c
end

--- 取势力人物表（不存在就地建）
---@param faction table
---@return table
local function charactersOf(faction)
    faction.characters = faction.characters or {}
    return faction.characters
end

-- ---------------------------------------------------------------------------
-- 初始化（幂等）
-- ---------------------------------------------------------------------------
---@param gameState table
---@param isNewGame? boolean 仅新局造君主时允许标记创始谱系完整
---@param preservedCharacters? table<number, boolean> 读档明确名单不随机补人才，旧档缺字段仍迁移
function CharacterSystem.ensureInit(gameState, isNewGame, preservedCharacters)
    if gameState._charactersReady then return end
    gameState._charactersReady = true
    -- 旧档可能没有计数器；先收全部活/亡故ID，再允许补君主或人才。
    CharacterSystem.rebuildIndex(gameState)
    StartPreparation.checkpoint("characters.rebuild-initial")

    for _, f in pairs(gameState.factions or {}) do
        local list = charactersOf(f)

        -- ① 君主：把旧的 faction.leader 登记成人物（补齐五维 + 五维映射）
        if f.leader and not f.leaderId then
            local l = f.leader
            local pid = CharacterSystem._nextId or 1
            CharacterSystem._nextId = pid + 1
            local leaderChar = {
                id = pid,
                name = l.name,
                titleFrom = "国君",
                age = l.age or 40,
                gender = "男",
                diplomacy  = l.diplo or 3,
                military   = l.military or 3,
                management = l.admin or 3,
                intrigue   = rollAttr(),
                learning   = rollAttr(),
                loyalty = 100,
                factionId = f.id,
                isRuler = true,          -- 2026-10-13 E1：君主是身份，与官职分离（可兼任）
                alive = true,
                ancestryKnown = isNewGame == true and true or nil,
            }
            l.intrigue = leaderChar.intrigue
            l.learning = leaderChar.learning
            -- 君主特质（2026-09-17，照 CK3）：2~3 个
            Traits.roll(leaderChar, math.random(1, 2) == 1 and 3 or 2)
            Traits.applyAttrs(leaderChar)
            list[#list + 1] = leaderChar
            f.leaderId = pid
        elseif f.leader and f.leaderId then
            -- 读档/重入：五维回填到 leader（LeaderSystem 只认 admin/diplo/military）
            local c = CharacterSystem.getById(gameState, f.leaderId)
            if c then
                c.diplomacy  = c.diplomacy or f.leader.diplo or 3
                c.military   = c.military or f.leader.military or 3
                c.management = c.management or f.leader.admin or 3
                c.intrigue   = c.intrigue or rollAttr()
                c.learning   = c.learning or rollAttr()
            end
        end

        -- ② 在野人才（可被任命的官员候选人）：每国 4~6 人
        if #list <= 1 and not (preservedCharacters and preservedCharacters[f.id]) then
            local n = math.random(4, 6)
            for i = 1, n do
                -- 新局保留一位成年女性机会，不自动配婚；旧档补人仍沿用原规则。
                if isNewGame == true and i == n then
                    list[#list + 1] = makeCharacter(f.id, "女", 18, 40)
                else
                    list[#list + 1] = makeCharacter(f.id, "男", 20, 55)
                end
                StartPreparation.checkpoint("characters.create-talent")
            end
        end
        -- 登记进全局索引（含君主）
        for _, c in ipairs(list) do
            CharacterSystem._index(gameState, c)
            StartPreparation.checkpoint("characters.index-person")
        end
        StartPreparation.checkpoint("characters.faction")
    end
    CharacterSystem.rebuildIndex(gameState)
    StartPreparation.checkpoint("characters.rebuild-final")
    CharacterSystem.registerModifiers()
    StartPreparation.checkpoint("characters.register-modifiers")
    -- 家族领地加成（2026-10-23）：名声 + 招兵上限，按势力聚合注册
    require("systems.FamilySystem").registerModifiers()
    StartPreparation.checkpoint("characters.family-modifiers")
    -- 2026-10-26：君主的性格特质 → 势力的 AI 性格（开局 + 读档都要跑一次）
    CharacterSystem.syncAllAiPersonalities(gameState)
    StartPreparation.checkpoint("characters.ai-personalities")
    print("[Character] 人物系统就绪")
end

-- ============================================================================
-- 君主性格 → AI 性格推导（2026-10-26）
--
-- 用户："和国家没关系，国家看皇帝的性格，没有固定的"。
--   原来 f.aiPersonality 由 gen_factions_geo.py 硬编码（8/24 都是「掠夺」），
--   跟君主毫无关系；现在改成**由君主的性格特质推导**，换君就换行为。
--
-- 映射（用户拍板）：
--   勇敢 / 暴躁 / 野心勃勃 / 专断 / 傲慢  → 霸者（好战）
--   慷慨 / 诚实 / 仁慈 / 冷静 / 勤勉 / 节制 / 谦卑 / 知足 / 信任 / 合群 / 公正 → 守成（稳重）
--   怯懦 / 多疑 / 孤僻 / 懒惰 → 求存（保守）
--   贪婪 / 狡诈 / 冷酷 / 放纵 → 商贾（趋利）
--
-- ⚠️ 判定方式：数各阵营的特质个数，取最多的那个；平手时按
--   霸者 > 守成 > 商贾 > 求存 的顺序优先（好战优先，符合春秋争霸基调）。
--   没有任何性格特质 → 默认「守成」。
-- ============================================================================

--- 特质 id → AI 性格
local TRAIT_TO_AI = {
    ["勇敢"] = "霸者", ["暴躁"] = "霸者", ["野心勃勃"] = "霸者",
    ["专断"] = "霸者", ["傲慢"] = "霸者",

    ["慷慨"] = "守成", ["诚实"] = "守成", ["仁慈"] = "守成",
    ["冷静"] = "守成", ["勤勉"] = "守成", ["节制"] = "守成",
    ["谦卑"] = "守成", ["知足"] = "守成", ["信任"] = "守成",
    ["合群"] = "守成", ["公正"] = "守成",

    ["怯懦"] = "求存", ["多疑"] = "求存", ["孤僻"] = "求存",
    ["懒惰"] = "求存",

    ["贪婪"] = "商贾", ["狡诈"] = "商贾", ["冷酷"] = "商贾",
    ["放纵"] = "商贾",
}

--- 平手时的优先顺序（越靠前越优先）
local AI_PRIORITY = { "霸者", "守成", "商贾", "求存" }

--- 由君主特质算 AI 性格
---@param traits string[]|nil
---@return string aiPersonality
function CharacterSystem.deriveAiPersonality(traits)
    if not traits or #traits == 0 then return "守成" end
    local count = {}
    for _, t in ipairs(traits) do
        local ai = TRAIT_TO_AI[t]
        if ai then count[ai] = (count[ai] or 0) + 1 end
    end
    local best, bestN = nil, 0
    for _, name in ipairs(AI_PRIORITY) do
        local n = count[name] or 0
        if n > bestN then best, bestN = name, n end
    end
    return best or "守成"
end

--- 同步某个势力的 AI 性格（读它的君主特质）
---@param gameState table
---@param factionId number
---@return string|nil
function CharacterSystem.syncAiPersonality(gameState, factionId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return nil end
    local ruler = f.leaderId and CharacterSystem.getById(gameState, f.leaderId) or nil
    local traits = ruler and ruler.traits or nil
    local ai = CharacterSystem.deriveAiPersonality(traits)
    f.aiPersonality = ai
    return ai
end

--- 全部势力同步一次（开局 / 读档 / 换君时调用）
---@param gameState table
function CharacterSystem.syncAllAiPersonalities(gameState)
    for fid in pairs(gameState.factions or {}) do
        CharacterSystem.syncAiPersonality(gameState, fid)
    end
end

--- 把各职位的加成接进修正器管道（幂等）
---   加成 = (该维 - 3) × per → 3 点 = 不增不减；5 点 = 满配
function CharacterSystem.registerModifiers()
    if CharacterSystem._modsReady then return end
    CharacterSystem._modsReady = true
    local Modifiers = require("systems.Modifiers")

    -- 2026-10-18：**接回职位数值加成**（用户确认，推翻 2026-10-13 的"职位只给操作"）。
    --   口径与特质一致：按势力聚合，每个 key 只有一条规则，内部遍历在位官员。
    --   加成 = (该职位属性 - 3) × per → 3 点 = 不增不减，5 点 = 满配。
    --   职位定义里的 `mod`（见 CharacterSystem.POSTS）就是 key/per/op。
    local POST_FLAT = { diploImprove = true, stabilityDelta = true }
    -- 收集"职位会作用的全部 key"（去重）
    local postKeys = {}
    for _, p in ipairs(CharacterSystem.POSTS) do
        if p.mod and not postKeys[p.mod.key] then postKeys[p.mod.key] = true end
    end
    for key in pairs(postKeys) do
        Modifiers.rule {
            scope = "faction",
            key = key,
            op = POST_FLAT[key] and "flat" or "scale",
            source = "post:" .. key,
            value = function(gameState, ctx)
                local f = ctx and ctx.faction
                if not f then return POST_FLAT[key] and 0 or 1 end
                -- 🔴 2026-11-18：原来对每个职位各调一次 getHolder，而 getHolder 会
                --   **整表遍历人物**。stabilityDelta 有 3 个职位 → 每国每月 3 次全表扫描，
                --   实测这条规则单项 13.6ms（经济月结最大单项）。
                --   改成**一次遍历**人物表，顺手把该势力全部职位加成累加起来。
                local perByPost, modByPost = nil, nil
                for _, p in ipairs(CharacterSystem.POSTS) do
                    if p.mod and p.mod.key == key then
                        if not perByPost then perByPost, modByPost = {}, {} end
                        perByPost[p.id] = p.mod.per or 0
                        modByPost[p.id] = p
                    end
                end
                if not perByPost then return POST_FLAT[key] and 0 or 1 end
                -- 语义与 getHolder 一致：每个职位只认**人物列表里第一个**在任者。
                --   appoint 保证一职一人，这里再防一手旧档/改档的重复数据。
                local sum = 0
                local taken = {}
                for _, c in ipairs(charactersOf(f)) do
                    local posts = c.posts
                    if posts then
                        for postId, per in pairs(perByPost) do
                            if posts[postId] and not taken[postId] then
                                taken[postId] = true
                                sum = sum + ((c[modByPost[postId].attr] or 3) - 3) * per
                            end
                        end
                    end
                end
                return POST_FLAT[key] and sum or (1.0 + sum)
            end,
        }
    end
    local postKeyCount = 0
    for _ in pairs(postKeys) do postKeyCount = postKeyCount + 1 end
    print("[Character] 已把职位的数值加成接进修正器（按势力聚合，共 " .. tostring(postKeyCount) .. " 条）")

    -- --------------------------------------------------------------------
    -- 特质（2026-09-17，照 CK3）：**按势力聚合**，不是每个人一条规则
    --   为什么：世界大起来（1000 国 / 1.6 万人）如果每人注册一条，
    --   每月经济结算要把上万条规则走一遍。这里每个 key 只有一条规则，
    --   内部再去遍历"该势力当前在位的人"（君主 + 有职位的，通常 ≤ 11 人）。
    -- --------------------------------------------------------------------
    --- 特质能作用的键（= Modifiers.KEYS 清单里军事/经济/外交/文化那几个）
    local TRAIT_KEYS = {
        "goldIncome", "foodIncome", "popGrowth", "recruit",
        "militaryPower", "defensePower", "diploImprove", "stabilityDelta",
        "prestigeDelta",   -- 名声（2026-09-17：原「威望」，忠义/残暴这类名声特质吃这条）
    }
    local flatKeys = { diploImprove = true, stabilityDelta = true, prestigeDelta = true }   -- 加法口 vs 乘法口
    for _, key in ipairs(TRAIT_KEYS) do
        Modifiers.rule {
            scope = "faction",
            key = key,
            op = flatKeys[key] and "flat" or "scale",
            source = "trait:" .. key,
            value = function(gameState, ctx)
                local f = ctx and ctx.faction
                if not f then return flatKeys[key] and 0 or 1 end
                local sum = Traits.sumMods(CharacterSystem.activeOf(gameState, f.id))[key] or 0
                -- scale 口是"倍率"（1.0 = 不变），flat 口是"加数"（0 = 不变）
                return flatKeys[key] and sum or (1.0 + sum)
            end,
        }
    end
    print("[Character] 已把特质的加成接进修正器（按势力聚合，共 " .. tostring(#TRAIT_KEYS) .. " 条）")
end

--- 军职（将领特质的生效载体；与 data/Traits.lua 的 Traits.MILITARY_POSTS 一致）
CharacterSystem.MILITARY_POSTS = {
    generalissimo = true,   -- 大将军
    minister_war  = true,   -- 兵部尚书
}

--- 某势力**当前在位的人**：君主 + 所有在职官员（特质只在这时生效）
---   （口径与"属性挂在人身上，走到哪个位置在哪个位置生效"一致）
---@param gameState table
---@param factionId number
---@return table[]
function CharacterSystem.activeOf(gameState, factionId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return {} end
    local out = {}
    for _, c in ipairs(f.characters or {}) do
        if CharacterSystem.isActive(c) then
            out[#out + 1] = c
        end
    end
    return out
end

--- 人物的特质文案（面板/提示用）
---@param char table
---@return string 例："勇敢、经世之才"
function CharacterSystem.traitText(char)
    if not char or not char.traits or #char.traits == 0 then return "——" end
    return table.concat(char.traits, "、")
end

-- ---------------------------------------------------------------------------
-- 查询
-- ---------------------------------------------------------------------------
--- 按 id 找人物
---@param gameState table
---@param charId number
---@return table|nil
function CharacterSystem.getById(gameState, charId)
    if not charId then return nil end
    -- ① 先查**全局人物索引**（2026-09-29 加）
    --   为什么需要：原来只遍历"活人列表"，人一旦移出（如君主去世）就查不到了。
    --   但**血脉追溯要靠 getById 找父辈** —— 移出后父辈查不到 → 继承顺序算不出血缘
    --   → 血缘链断裂（实测：200 年 7 次换君，parentId 有值但父查不到）。
    --   索引里保留所有出现过的人（含死者），活人列表只管"当前在朝的人"。
    local idx = gameState._charIndex
    if idx and idx[charId] then return idx[charId] end
    -- ② 兜底：索引没建/没收录 → 老路子遍历
    for _, f in pairs(gameState.factions or {}) do
        for _, c in ipairs(f.characters or {}) do
            if c.id == charId then return c end
        end
        for _, c in ipairs(f.consorts or {}) do
            if c.id == charId then return c end
        end
    end
    local deceased = gameState.familyState and gameState.familyState.deceased
    return deceased and deceased[require("systems.FamilySystem").key(charId)] or nil
end

--- 把人登记进全局索引（含死者，供血脉追溯）
---@param gameState table
---@param char table
function CharacterSystem._index(gameState, char)
    if not (gameState and char and char.id) then return end
    require("core.PlayerContext").ensurePerson(gameState, char)
    require("systems.FamilySystem").register(gameState, char)
    gameState._charIndex = gameState._charIndex or {}
    local existing = gameState._charIndex[char.id]
    if not existing or existing.alive == false or char.alive ~= false then
        gameState._charIndex[char.id] = char
    end
end

--- 重建全局索引（读档后 / ensureInit 时调）
---@param gameState table
function CharacterSystem.rebuildIndex(gameState)
    if not gameState then return end
    gameState._charIndex = {}
    -- 先收亡故档案，再收当前人物，JSON中的重复ID以活人对象为准。
    for _, c in pairs((gameState.familyState and gameState.familyState.deceased) or {}) do
        if c and c.id then gameState._charIndex[c.id] = c end
    end
    for _, f in pairs(gameState.factions or {}) do
        for _, c in ipairs(f.characters or {}) do
            if c and c.id then CharacterSystem._index(gameState, c) end
        end
        for _, c in ipairs(f.consorts or {}) do
            if c and c.id then CharacterSystem._index(gameState, c) end
        end
    end
    -- 🔴 2026-11-17：恢复月结闸门标记。
    --   `_anyTraining` / `_anySchemeCooldown` 是**运行期优化标记**，不进存档
    --   （存档只序列化 faction.characters）。读档后必须按人物实际字段重建，
    --   否则有历练/冷却的人会被 processMonth* 整段跳过 → 计数永不递减（真 bug）。
    gameState._anyTraining = nil
    gameState._anySchemeCooldown = nil
    for _, c in pairs(gameState._charIndex) do
        if c.training_ then gameState._anyTraining = true end
        if c.schemeCooldown_ and c.schemeCooldown_ > 0 then gameState._anySchemeCooldown = true end
        if gameState._anyTraining and gameState._anySchemeCooldown then break end
    end
    local nextId = math.max(1, math.floor(tonumber(CharacterSystem._nextId) or 1))
    for id in pairs(gameState._charIndex) do
        nextId = math.max(nextId, math.floor(tonumber(id) or 0) + 1)
    end
    CharacterSystem._nextId = nextId
end

--- 某势力的人物表
---@param gameState table
---@param factionId number
---@return table[]
function CharacterSystem.listOf(gameState, factionId)
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return {} end
    return charactersOf(f)
end

--- 某职位的在任者
---@param gameState table
---@param factionId number
---@param postId string
---@return table|nil
function CharacterSystem.getHolder(gameState, factionId, postId)
    for _, c in ipairs(CharacterSystem.listOf(gameState, factionId)) do
        if c.posts and c.posts[postId] then return c end
    end
    return nil
end

-- ===========================================================================
-- 官职读写（2026-10-13 E1：一人可多职）
--   存储：c.posts = { [postId]=true }；君主身份用 c.isRuler（与官职分离，可兼任）。
--   ⚠️ 旧档迁移：读档时把 c.post（字符串）转成 c.posts 并清空 c.post（见 migratePosts）。
-- ===========================================================================

--- 该人物是否担任某官职
---@param c table|nil
---@param postId string
---@return boolean
function CharacterSystem.hasPost(c, postId)
    return (c and c.posts and c.posts[postId] == true) or false
end

--- 该人物担任的官职数量
---@param c table|nil
---@return number
function CharacterSystem.postCount(c)
    if not c or not c.posts then return 0 end
    local n = 0
    for _ in pairs(c.posts) do n = n + 1 end
    return n
end

--- 该人物是否在朝（君主 或 有任意官职）
---@param c table|nil
---@return boolean
function CharacterSystem.isActive(c)
    if not c or c.alive == false then return false end
    return c.isRuler == true or CharacterSystem.postCount(c) > 0
end

--- 取该人物的官职 id 列表（排序稳定，供 UI 显示）
---@param c table|nil
---@return string[]
function CharacterSystem.postList(c)
    local out = {}
    if not c or not c.posts then return out end
    for pid in pairs(c.posts) do out[#out + 1] = pid end
    table.sort(out)
    return out
end

--- 读档迁移：旧档 c.post（单个字符串）→ c.posts 表（2026-10-13 E1）
---   旧档里君主写的是 post="君主"，迁成 isRuler=true。
---@param gameState table
function CharacterSystem.migratePosts(gameState)
    if not gameState or not gameState.factions then return end
    local n = 0
    for _, f in pairs(gameState.factions) do
        for _, c in ipairs(f.characters or {}) do
            if c.post ~= nil then
                if c.post == "君主" then
                    c.isRuler = true
                elseif c.post ~= "" then
                    c.posts = c.posts or {}
                    c.posts[c.post] = true
                end
                c.post = nil
                n = n + 1
            end
        end
    end
    if n > 0 then
        print(string.format("[Character] 官职迁移：%d 个人物由 post 字符串转为 posts 表", n))
    end
end

--- 官职候选（本势力**没有职位**的人）——后宫不在候选里
---@param gameState table
---@param factionId number
---@return table[]
function CharacterSystem.candidatesFor(gameState, factionId)
    local out = {}
    for _, c in ipairs(CharacterSystem.listOf(gameState, factionId)) do
        if CharacterSystem.postCount(c) == 0 and c.gender == "男" then
            out[#out + 1] = c
        end
    end
    table.sort(out, function(a, b) return a.age < b.age end)
    return out
end

--- 某职位定义
---@param postId string
---@return table|nil
function CharacterSystem.postDef(postId)
    for _, p in ipairs(CharacterSystem.POSTS) do
        if p.id == postId then return p end
    end
    return nil
end

--- 该人物当前的最高中央官职定义（无则 nil）
---@param c table|nil
---@return table|nil
function CharacterSystem.highestPost(c)
    if not c or not c.posts then return nil end
    local best = nil
    for pid in pairs(c.posts) do
        local d = CharacterSystem.postDef(pid)
        if d and (not best or (d.tier or 0) > (best.tier or 0)
            or ((d.tier or 0) == (best.tier or 0) and (d.order or 0) > (best.order or 0))) then
            best = d
        end
    end
    return best
end

--- 比某职位**更高**的空缺职位（照 (tier, order) 排序；同 tier 内先升 order）
---   用于朝官升迁链（2026-10-20 补）。
---@param gameState table
---@param factionId number
---@param curPostId string|nil 当前职位（nil = 还没有朝职，从最低找）
---@return table[] 空缺且更高的职位，按 (tier, order) **升序**（先给最接近的）
function CharacterSystem.vacantAbove(gameState, factionId, curPostId)
    local cur = curPostId and CharacterSystem.postDef(curPostId) or nil
    local curTier = cur and (cur.tier or 0) or 0
    local curOrder = cur and (cur.order or 0) or 0
    local out = {}
    for _, p in ipairs(CharacterSystem.POSTS) do
        local higher = (p.tier or 0) > curTier
            or ((p.tier or 0) == curTier and (p.order or 0) > curOrder)
        if higher and not CharacterSystem.getHolder(gameState, factionId, p.id) then
            out[#out + 1] = p
        end
    end
    table.sort(out, function(a, b)
        if (a.tier or 0) ~= (b.tier or 0) then return (a.tier or 0) < (b.tier or 0) end
        return (a.order or 0) < (b.order or 0)
    end)
    return out
end

--- 某职位的「部门指标」——朝官功绩的代理（2026-10-20 补）
---   朝官**没有辖区**，无法像县令那样量政绩 → 用**该职分管事务的全国表现**当功绩。
---   查证结论：全网无"无辖区朝官功绩"先例（CK3 council 平级无层级、EU4 靠钱），必须自研。
---   只给 4 个关键职配指标；其余职位「政」格默认过（只看守/才/年）。
---@type table<string, string>
CharacterSystem.POST_DUTY = {
    minister_revenue = "tax",      -- 户部尚书 → 全国税收
    minister_war     = "army",     -- 兵部尚书 → 全国兵力
    censor           = "corrupt",  -- 御史大夫 → 任内查出贪官数
    minister_personnel = "office", -- 吏部尚书 → 任免得当（无空缺县令）
}

--- 该势力的部门指标当前值（供朝官考课用）
---@param gameState table
---@param factionId number
---@param duty string
---@param cache table|nil 按国缓存（性能：避免每个官职重复全图扫描）
---@return number 指标值（越大越好）
function CharacterSystem.dutyValue(gameState, factionId, duty, cache)
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return 0 end
    -- ⚠️ 性能（2026-10-20）：原先 army/tax 分支**每次调用都遍历全图 2457 省**，
    --   而朝官考课是「24 国 × 10 官职」→ 24×2457 次扫描，占考课 197 ms 的大头。
    --   改成按国缓存。
    local c = cache and cache[factionId]
    if not c then
        c = {}
        if cache then cache[factionId] = c end
    end
    if duty == "tax" then
        if c.tax == nil then
            local Econ = require("systems.EconomySystem")
            local sum = Econ.getFactionSummary(gameState, factionId)
            c.tax = sum and (sum.income or 0) or 0
        end
        return c.tax
    elseif duty == "army" then
        if c.army == nil then
            local n = 0
            for _, a in ipairs(gameState.armies or {}) do
                if a.factionId == factionId then n = n + (a.size or 0) end
            end
            -- 驻军：只扫本国省（用 f.provinces，不全图扫）
            for _, pid in ipairs(f.provinces or {}) do
                local p = gameState.provinces and gameState.provinces[pid]
                if p then n = n + (p.garrison or 0) end
            end
            c.army = n
        end
        return c.army
    elseif duty == "corrupt" then
        -- 任内查出贪官数：考课记录里 verdict=greed 的条数（按国缓存，避免每国重扫）
        if c.corrupt == nil then
            local s = gameState.assessmentState
            local n = 0
            for _, r in pairs(s and s.records or {}) do
                if r.verdict == "greed" then n = n + 1 end
            end
            c.corrupt = n
        end
        return c.corrupt
    elseif duty == "office" then
        -- 任免得当：本国**无空缺县令**的省数（越多越好）
        --   ⚠️ 性能（2026-10-20）：原先逐省调 Finance.appointment（内含 reconcile 全表扫描），
        --   且遍历全图省 → 极慢。改：只扫本国省 + 直读 appointments 表。
        if c.office == nil then
            local apps = gameState.localFinanceState and gameState.localFinanceState.appointments
            local n = 0
            for _, pid in ipairs(f.provinces or {}) do
                local p = gameState.provinces and gameState.provinces[pid]
                if p and not p.isOcean and not p.isWasteland then
                    local a = apps and apps[string.format("%.0f", pid)]
                    if a and a.active ~= false then n = n + 1 end
                end
            end
            c.office = n
        end
        return c.office
    end
    return 0
end
-- ⚠️ 2026-10-22 删除 CharacterSystem.postBonus：
--   它算的是"单职位加成"，但真正的加成走 registerModifiers（按势力聚合、
--   接修正器管道、能被模组/事件叠加）。postBonus 全项目**零调用**，
--   留着只会让人误以为要改这里 —— 是纯粹的重复逻辑。

-- ---------------------------------------------------------------------------
-- 任免
-- ---------------------------------------------------------------------------
--- 任命：把某人物放到某职位（原来那位自动卸任；同一人只能占一个职位）
---@param gameState table
---@param factionId number
---@param postId string
---@param charId number
---@return boolean ok
---@return string|nil reason
function CharacterSystem.appoint(gameState, factionId, postId, charId)
    -- 职位必须真实存在（不然会静默挂上一个不存在的职位 —— 离屏测试踩过：
    --   SHOT_COURT=1,harem 把 "harem" 当成职位 id 任命成功了）
    local known = false
    for _, p in ipairs(CharacterSystem.POSTS) do
        if p.id == postId then known = true end
    end
    if not known then return false, "没有这个职位：" .. tostring(postId) end

    local c = CharacterSystem.getById(gameState, charId)
    if not c or c.factionId ~= factionId then return false, "此人不在你麾下" end
    if c.gender ~= "男" then return false, "后宫不任官职" end

    -- 2026-10-13 E1：一人可多职（照 CK3）。**不再**顶掉该人物原有的其他职位。
    -- 原任者卸任（同一职位只能有一人）—— 只卸这一个职位。
    local holder = CharacterSystem.getHolder(gameState, factionId, postId)
    if holder and holder.id ~= charId then
        holder.posts[postId] = nil
        if next(holder.posts) == nil then holder.posts = nil end
    end
    c.posts = c.posts or {}
    c.posts[postId] = true
    return true
end

--- 罢免某职位（2026-10-13 E1：只卸这一个职位，其他职位保留）
---@param gameState table
---@param factionId number
---@param postId string
---@return boolean
function CharacterSystem.dismiss(gameState, factionId, postId)
    local holder = CharacterSystem.getHolder(gameState, factionId, postId)
    if not holder then return false end
    holder.posts[postId] = nil
    if next(holder.posts) == nil then holder.posts = nil end
    return true
end

-- ---------------------------------------------------------------------------
-- 培养（2026-09-28 第4步）
--
--   两种方式（用户："两者都要"）：
--     ① 培养属性：花金/粮，立即 +1（受上限约束）
--     ② 历练：花更多资源，进入"历练中"状态，若干月后回来随机得一个特质
--
--   设计口径：
--     * 属性上限 **10**（与 Traits.applyAttrs 的 math.min(10,...) 一致）
--     * 培养越接近上限越贵（避免无脑堆满）
--     * 历练的产物由 Traits.roll 决定（可能好可能坏，有随机性）
--     * 历练期间该人物**不能**被任命/当将军（状态字段 training_）
-- ---------------------------------------------------------------------------

--- 培养一次属性的花费（金/粮），越接近上限越贵
---@param current number 当前属性值
---@return number gold
---@return number food
function CharacterSystem.trainCost(current)
    local v = math.max(1, math.min(10, current or 3))
    -- 基础 40 金 / 60 粮，每高 1 点 +60%（1→2 便宜，9→10 很贵）
    local mult = 1.0 + (v - 1) * 0.6
    return math.floor(40 * mult + 0.5), math.floor(60 * mult + 0.5)
end

--- 历练的花费（金/粮）与时长（月）
---@return number gold
---@return number food
---@return number months
function CharacterSystem.trainingCost()
    return 120, 180, 6
end

--- 培养某人的一项属性（花资源，立即 +1）
---@param gameState table
---@param factionId number
---@param charId number
---@param attrId string "diplomacy"|"military"|"management"|"intrigue"|"learning"
---@return boolean ok
---@return string|nil msg
function CharacterSystem.trainAttr(gameState, factionId, charId, attrId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return false, "势力不存在" end
    local c = CharacterSystem.getById(gameState, charId)
    if not c or c.alive == false then return false, "人物不存在" end
    if c.factionId ~= factionId then return false, "此人不在你麾下" end
    if c.training_ then return false, "此人正在历练中" end

    -- 属性 id 必须合法
    local valid = false
    for _, a in ipairs(CharacterSystem.ATTRS) do
        if a.id == attrId then valid = true end
    end
    if not valid then return false, "没有这项属性" end

    local cur = c[attrId] or 3
    if cur >= 10 then return false, "该项已至上限（10）" end

    local gold, food = CharacterSystem.trainCost(cur)
    if (f.gold or 0) < gold then return false, string.format("金钱不足（需 %d）", gold) end
    if (f.food or 0) < food then return false, string.format("粮草不足（需 %d）", food) end

    f.gold = f.gold - gold
    f.food = f.food - food
    c[attrId] = cur + 1
    print(string.format("[Character] 培养 %s：%s %d→%d（花 %d 金 %d 粮）",
        tostring(c.name), attrId, cur, cur + 1, gold, food))
    return true, string.format("%s %s +1", tostring(c.name), attrId)
end

--- 派某人去历练（花资源，若干月后回来随机得特质）
---@param gameState table
---@param factionId number
---@param charId number
---@return boolean ok
---@return string|nil msg
function CharacterSystem.startTraining(gameState, factionId, charId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return false, "势力不存在" end
    local c = CharacterSystem.getById(gameState, charId)
    if not c or c.alive == false then return false, "人物不存在" end
    if c.factionId ~= factionId then return false, "此人不在你麾下" end
    if c.training_ then return false, "此人已在历练中" end
    if require("systems.FamilySystem").task(gameState, c) then return false, "此人已有持续主任务，须先本人停止后才能外出历练" end
    if c.isRuler then return false, "国君不可外出历练" end

    local gold, food, months = CharacterSystem.trainingCost()
    if (f.gold or 0) < gold then return false, string.format("金钱不足（需 %d）", gold) end
    if (f.food or 0) < food then return false, string.format("粮草不足（需 %d）", food) end

    f.gold = f.gold - gold
    f.food = f.food - food
    c.training_ = months                     -- 剩余月数
    -- 🔴 2026-11-17：同 _anySchemeCooldown —— 让月结在没人历练时整段跳过。
    --   全项目只有这里写 training_（PersonSuccession 只做清空）。
    gameState._anyTraining = true
    -- 历练期间卸任（人不在，不能当官/当将军）
    --   2026-10-13 E1：暂存**全部**官职（一人可多职），历练归来逐个恢复
    if c.posts and next(c.posts) then
        c.suspendedPosts_ = c.posts
        c.posts = nil
    end
    if f.provinceCommanders then
        for pid, cid in pairs(f.provinceCommanders) do
            if cid == c.id then f.provinceCommanders[pid] = nil end
        end
    end
    print(string.format("[Character] %s 外出历练（%d 个月）", tostring(c.name), months))
    return true, string.format("%s 已启程历练", tostring(c.name))
end

--- 月度推进历练：倒计时归零 → 回朝并随机得一个特质
---   由 main.lua 的 TimeSystem.on("month") 调用。
---@param gameState table
function CharacterSystem.processMonthTraining(gameState)
    if not gameState then return end
    -- 🔴 2026-11-17 性能：同 processMonthSchemes —— 没人历练时整段跳过。
    --   training_ 全项目只有一个写点（本文件 850 行），标记不会漏设。
    if not gameState._anyTraining then return end
    local stillAny = false
    for _, f in pairs(gameState.factions or {}) do
        for _, c in ipairs(f.characters or {}) do
            if c.training_ then
                c.training_ = c.training_ - 1
                -- ⚠️ stillAny 必须在**递减之后**判断：本月刚好归零的人不算"仍在历练"，
                --   否则所有训练都结束时标记会永久为 true，优化失效（不会出错，只是空转）。
                if c.training_ > 0 then stillAny = true end
                if c.training_ <= 0 then
                    c.training_ = nil
                    -- 历练成果：随机一个特质（可能好可能坏 —— Traits.roll 自己会挑）
                    local before = #(c.traits or {})
                    Traits.roll(c, 1)          -- 加 1 个（内部会去重）
                    local gained = nil
                    if #(c.traits or {}) > before then
                        gained = c.traits[#c.traits]
                    end
                    -- 属性也小涨一点（历练总有收获）
                    local attrs = { "diplomacy", "military", "management", "intrigue", "learning" }
                    local pick = attrs[math.random(#attrs)]
                    c[pick] = math.min(10, (c[pick] or 3) + 1)
                    -- 管理属性参与县令/郡守税收加成 → 只失效该人物当前所在省。
                    if pick == "management" then
                        local pid = c.personal and c.personal.provinceId
                        economySystem().dropProvince(gameState, pid)
                    end
                    -- 恢复原职（如果位置还空着）
                    if c.suspendedPosts_ then
                        c.posts = c.posts or {}
                        for pid in pairs(c.suspendedPosts_) do
                            local holder = CharacterSystem.getHolder(gameState, f.id, pid)
                            if not holder then c.posts[pid] = true end
                        end
                        if next(c.posts) == nil then c.posts = nil end
                        c.suspendedPosts_ = nil
                    end
                    if f.id == gameState.playerFactionId and gameState.addMessage then
                        gameState.addMessage(string.format("%s 历练归来%s",
                            tostring(c.name),
                            gained and ("，习得「" .. tostring(gained) .. "」") or ""), "system")
                    end
                    print(string.format("[Character] %s 历练归来（得特质 %s，%s +1）",
                        tostring(c.name), tostring(gained), pick))
                end
            end
        end
    end
    if not stillAny then gameState._anyTraining = nil end
end

-- ---------------------------------------------------------------------------
-- 家族与子嗣（2026-09-29）
--
--   用户："如果君王死掉怎么办他的孩子呢，十字军之王不是会有什么小孩吗"
--
--   为什么必须做：原来 LeaderSystem.generateHeir 是**凭空造一个陌生人**当新君
--   （随机名字 + 随机年龄 18~35）→ 君主死了跟自己毫无关系，人物系统因此"没用"。
--   有了子嗣，继承才成立：**你儿子继位**，而不是路人甲。
--
--   设计口径（用户拍板）：
--     * 君主 + 后宫/配偶，**每年按概率**生子（年龄影响概率，照 CK3）
--     * 孩子是**真实人物**（从 0 岁开始，进 faction.characters）
--     * 亲子关系用 parentId / childIds 双向记录（供继承排序用）
--     * 遗传：父母五维的平均值 ± 随机波动（照 CK3 的"父母影响子女基础值"）
-- ---------------------------------------------------------------------------

--- 生育年龄区间（照 CK3 的大致口径）
CharacterSystem.FERTILE_MIN = 16
CharacterSystem.FERTILE_MAX = 45

--- 年度生育概率（母亲年龄越大越低）
---@param motherAge number
---@return number 0~1
function CharacterSystem.birthChance(motherAge)
    local a = motherAge or 25
    if a < CharacterSystem.FERTILE_MIN or a > CharacterSystem.FERTILE_MAX then return 0 end
    -- 20~30 岁最高（约 35%），两端递减
    if a <= 30 then
        return 0.20 + (a - CharacterSystem.FERTILE_MIN) * 0.015
    end
    return math.max(0.03, 0.35 - (a - 30) * 0.03)
end

--- 生一个孩子（父母双方的五维做遗传）
---@param gameState table
---@param faction table
---@param father table|nil 父亲（通常是君主）
---@param mother table|nil 母亲（后宫/配偶）
---@param time? table
---@return table|nil child
---@return string|nil reason
function CharacterSystem.bearChild(gameState, faction, father, mother, time)
    local Family = require("systems.FamilySystem")
    local allowed, reason = Family.canBirth(gameState, father, mother, time)
    if not allowed then return nil, reason end
    if not faction or not father or not mother
        or faction.id ~= father.factionId or faction.id ~= mother.factionId then
        return nil, "子女必须登记到父母所属国"
    end
    local gender = (math.random() < 0.52) and "男" or "女"
    local child = makeCharacter(faction.id, gender, 0, 0)
    child.age = 0
    -- 遗传：父母同维平均 + 随机波动（±1），夹在 1~10
    --   照 CK3"父母能力影响子女基础值"的口径
    local attrs = { "diplomacy", "military", "management", "intrigue", "learning" }
    for _, k in ipairs(attrs) do
        local fv = father and father[k]
        local mv = mother and mother[k]
        local base
        if fv and mv then base = (fv + mv) / 2
        elseif fv then base = fv
        elseif mv then base = mv
        else base = 3 end
        local v = math.floor(base + 0.5) + math.random(-1, 1)
        -- 用 case 分支（动态索引赋值会被静态分析判类型不符）
        local val = math.max(1, math.min(10, v))
        if k == "diplomacy" then child.diplomacy = val
        elseif k == "military" then child.military = val
        elseif k == "management" then child.management = val
        elseif k == "intrigue" then child.intrigue = val
        else child.learning = val end
    end
    -- 新生特质修正必须落在遗传五维上，而不是被遗传值覆盖。
    child._traitAttrApplied = nil
    require("data.Traits").applyAttrs(child)
    -- 血缘
    child.parentId = father.id
    child.motherId = mother.id
    child.ancestryKnown = nil              -- 子代以双亲谱系判定，不伪装成创始人

    -- ⚠️ 2026-10-22 出身特质（照 CK3 的 Child of Concubine 对照口径）：
    --   母亲是**正妻** → 嫡出（外交 +1、名声 +2/月）
    --   母亲是**妃嫔** → 庶出（外交 −1）
    --   两者互斥，且只加一个。
    --   ⚠️ 不能重跑 applyAttrs（幂等锁会让其他特质翻倍）→ 直接扣该特质的效果。
    do
        local traitId = (father.spouseId == mother.id) and "嫡出" or "庶出"
        child.traits = child.traits or {}
        local has = false
        for _, id in ipairs(child.traits) do
            if id == traitId then has = true break end
        end
        if not has then
            child.traits[#child.traits + 1] = traitId
            local def = require("data.Traits").BY_ID[traitId]
            -- ① 五维效果（嫡出 +1 / 庶出 -1，都是外交）
            if def and def.attr then
                for k, d in pairs(def.attr) do
                    ---@type number
                    local cur = tonumber(child[k]) or 3
                    child[k] = math.max(1, math.min(10, cur + d))
                end
            end
            -- ② 名声效果由 Traits.sumMods 自动汇总（遍历 traits 里的 mods），
            --    不需要在这里单独记 —— 只要特质进了 traits 数组就会生效。
        end
    end

    if faction.leaderId == father.id or faction.leaderId == mother.id then
        child.titleFrom = child.gender == "男" and "公子" or "公主"
        child.loyalty = 100
    else
        child.titleFrom = "平民"
    end
    child.posts = nil
    faction.characters = faction.characters or {}
    faction.characters[#faction.characters + 1] = child
    Family.onBirth(gameState, child, father, mother, time)
    CharacterSystem._index(gameState, child)
    return child
end

--- 年度家庭生育统一委托，配偶资格与周期由家族系统维护。
---@param gameState table
---@param time? table
function CharacterSystem.processYearBirths(gameState, time)
    if not gameState then return end
    return require("systems.FamilySystem").processYear(gameState, time)
end

--- 取某人的子女（按年龄降序 = 长子在前，供继承用）
---@param gameState table
---@param char table|nil
---@param includeDead? boolean 默认只返回活人，谱系查看可包括亡故子女
---@return table[]
function CharacterSystem.childrenOf(gameState, char, includeDead)
    local out = {}
    if not char or not char.childIds then return out end
    -- childIds是谱系事实；查不到或已亡故只过滤显示，不删除父母的历史引用。
    for _, cid in ipairs(char.childIds) do
        local c = CharacterSystem.getById(gameState, cid)
        if c and (includeDead or c.alive ~= false) then
            out[#out + 1] = c
        end
    end
    table.sort(out, function(a, b)
        return (a.age or 0) == (b.age or 0) and a.id < b.id or (a.age or 0) > (b.age or 0)
    end)
    return out
end

-- ---------------------------------------------------------------------------
-- 继承（2026-09-29）
--
--   用户："如果君王死掉怎么办他的孩子呢"
--
--   长子继承法（用户拍板"只做长子继承"）：
--     继承顺序 = 嫡长子 → 次子 → … → 女儿（长→幼）
--              → 君主的兄弟（旁支）→ 都没有才"远房/空降"
--
--   ⚠️ 和 LeaderSystem 的分工：
--     * 本模块只**算顺序**（inheritanceOrder）和**执行继承**（applySuccession）
--     * LeaderSystem 仍负责"每年年龄+1、判死"，死后调这里拿继承人
--     * 这样"谁能继承"的知识集中在一处，UI 也能直接调来显示"继承顺序"
-- ---------------------------------------------------------------------------

--- 算某势力的继承顺序（长子继承法）
---   返回按顺位排列的候选人列表（第 1 个 = 第一顺位继承人）
---@param gameState table
---@param factionId number
---@return table[] ordered
function CharacterSystem.inheritanceOrder(gameState, factionId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return {} end
    local out = {}
    local ruler = f.leaderId and CharacterSystem.getById(gameState, f.leaderId)
    if not ruler then return out end

    local Context = require("core.PlayerContext")
    local Succ = require("systems.PersonSuccession")
    local out, seen = Succ.countryCandidates(gameState, ruler.id, factionId), {}
    for _, c in ipairs(out) do seen[c.id] = true end
    -- 本国男性旁支，死亡兄弟的后代可代位；既存男女/年龄优先规则不授外国王位。
    local parents = { ruler.parentId, ruler.motherId }
    for _, parentId in pairs(parents) do
        for _, c in ipairs(Succ.countryCandidates(gameState, parentId, factionId)) do
            if c.id ~= ruler.id and c.gender == "男" and not seen[c.id] then
                local isOwnDescendant = false
                for _, own in ipairs(out) do if own.id == c.id then isOwnDescendant = true; break end end
                if not isOwnDescendant then out[#out + 1], seen[c.id] = c, true end
            end
        end
    end
    if #out == 0 then
        for _, c in ipairs(f.characters or {}) do
            if c.alive ~= false and c.factionId == factionId and Context.find(gameState, c.id) == c
                and c.gender == "男" and c.id ~= ruler.id and (c.age or 0) >= 16 and not seen[c.id] then
                out[#out + 1], seen[c.id] = c, true
            end
        end
        table.sort(out, function(a, b)
            return (a.age or 0) == (b.age or 0) and a.id < b.id or (a.age or 0) > (b.age or 0)
        end)
    end
    return out
end

--- 执行继承：把王位给指定继承人（不传则现算第一顺位）
---
---   ⚠️ 为什么要支持**外部传入 heir**（2026-09-29 踩坑）：
---     LeaderSystem 必须在"移走旧君主**之前**"算好继承人（因为顺序靠 leaderId 查君主），
---     但它移走旧君主后再调本函数 → 本函数内部重算时 getById(leaderId) 已经是 nil
---     → 顺序为空 → 返回 nil → 调用方状态错乱（王位给了人但 f.leader 没换）。
---   所以让调用方把算好的继承人传进来，本函数只负责"登基"。
---@param gameState table
---@param factionId number
---@param heir table|nil 已选定的继承人（不传 = 内部现算）
---@return table|nil newRuler
function CharacterSystem.applySuccession(gameState, factionId, heir)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return nil end
    if not heir then
        heir = CharacterSystem.inheritanceOrder(gameState, factionId)[1]
    end
    if not heir or heir.alive == false or heir.factionId ~= factionId
        or require("core.PlayerContext").find(gameState, heir.id) ~= heir then return nil end

    -- 新君上位：登记成君主角色，回写 leaderId + leader（旧接口仍要）
    heir.isRuler = true
    heir.posts = nil       -- 继位者卸去原官职（一人可多职，但登基后清空旧职，按需重授）
    heir.titleFrom = "国君"
    f.leaderId = heir.id
    f.leader = {
        name     = heir.name,
        age      = heir.age or 0,
        admin    = heir.management or 3,     -- 旧接口：admin = 管理
        diplo    = heir.diplomacy or 3,
        military = heir.military or 3,
    }

    -- 幼主 → 指派摄政（2026-09-29）
    --   照 CK3：未成年君主不能亲政，由一位成年重臣代管。
    --   摄政只是"标记"，不改变 leader 归属 —— 等幼主成年自动解除。
    f.regentId = nil
    CharacterSystem.processRegency(gameState)

    -- 2026-10-26：新君登基 → AI 性格跟着变（用户："跟随君主变化"）
    --   新君的特质不同，国家的行为就不同：好战的新君继承和平的旧君，
    --   国家会从"守成"转向"霸者"。
    CharacterSystem.syncAiPersonality(gameState, f.id)

    print(string.format("[Character] %s 继位（%s，%d 岁）",
        tostring(heir.name), tostring(f.name), heir.age or 0))
    return heir
end

--- 幼主成年 → 亲政（解除摄政）
---   由 processYear 每年调一次。
---@param gameState table
function CharacterSystem.processRegency(gameState)
    if not gameState then return end
    local Context = require("core.PlayerContext")
    local function knownAge(c)
        return c and type(c.age) == "number" and c.age == c.age and c.age > -math.huge and c.age < math.huge
    end
    for _, f in pairs(gameState.factions or {}) do
        local ruler = Context.find(gameState, f.leaderId)
        if f.alive == false or not ruler or ruler.alive == false or ruler.factionId ~= f.id
            or not knownAge(ruler) then
            f.regentId = nil
        elseif ruler.age >= 16 then
            local hadRegent = f.regentId ~= nil
            f.regentId = nil
            if hadRegent and gameState.playerCharacterId == ruler.id and gameState.addMessage then
                gameState.addMessage((ruler.name or "幼主") .. "年满十六，正式亲政", "system")
            end
        else
            local regent = Context.find(gameState, f.regentId)
            if not regent or regent.alive == false or regent.factionId ~= f.id or regent.id == ruler.id
                or not knownAge(regent) or regent.age < 16 or regent.training_ then
                local best, bestSum = nil, -1
                for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
                    for _, c in ipairs(list) do
                        if c.alive ~= false and c.factionId == f.id and c.id ~= ruler.id
                            and knownAge(c) and c.age >= 16 and not c.training_ then
                            local sum = 0
                            for _, a in ipairs(CharacterSystem.ATTRS) do sum = sum + (c[a.id] or 3) end
                            if sum > bestSum or (sum == bestSum and best and c.id < best.id) then best, bestSum = c, sum end
                        end
                    end
                end
                f.regentId = best and best.id
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- 人才获取（2026-09-28）
--
--   用户："十字军之王他们那个人才获取有很多途径"
--   我们原来只有"开局给 4~6 个、死了才补" → 太被动。补三条途径：
--     ① recruitGuest：**花钱招募**在野人才（照 CK3 的 15 金招人，但按能力定价）
--     ② spawnWanderer：**游方士人上门**（每年概率触发，可收可不收）
--     ③ 战斗俘获（在 MilitarySystem 那边调 offerDefector）
--
--   设计口径：
--     * 招募价 = 基础 + 五维总和加成（人才越好越贵）
--     * 游方士人：每年小概率来一个，属性比在野的略好（"有本事的人才肯走动"）
--     * 俘获：打赢后有概率把对方一个**低忠诚**人物招降过来
-- ---------------------------------------------------------------------------

--- 招募在野人才的价钱（金）：能力越强越贵
---@param char table
---@return number gold
function CharacterSystem.recruitPrice(char)
    if not char then return 0 end
    local sum = 0
    for _, a in ipairs(CharacterSystem.ATTRS) do
        sum = sum + (char[a.id] or 3)
    end
    -- 五维总和 15 = 基准 → 60 金；每高 1 点 +12 金
    return math.max(30, 60 + (sum - 15) * 12)
end

--- 花钱招募一个在野人才（加入本国）
---@param gameState table
---@param factionId number
---@param charId number
---@return boolean ok
---@return string msg
function CharacterSystem.recruitGuest(gameState, factionId, charId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return false, "势力不存在" end
    local c = CharacterSystem.getById(gameState, charId)
    if not c or c.alive == false then return false, "人物不存在" end
    if c.factionId == factionId then return false, "此人已在你麾下" end
    if CharacterSystem.postCount(c) > 0 or c.rank then return false, "此人已有职位" end

    local price = CharacterSystem.recruitPrice(c)
    if (f.gold or 0) < price then
        return false, string.format("金钱不足（需 %d）", price)
    end
    f.gold = f.gold - price

    -- 从原势力（可能是 nil=无主）移出，加入本国
    local old = c.factionId and gameState.factions[c.factionId]
    if old and old.characters then
        for i = #old.characters, 1, -1 do
            if old.characters[i].id == c.id then table.remove(old.characters, i) end
        end
    end
    c.factionId = factionId
    c.loyalty = math.max(40, c.loyalty or 60)
    f.characters = f.characters or {}
    f.characters[#f.characters + 1] = c
    CharacterSystem._index(gameState, c)
    print(string.format("[Character] 招募 %s 入朝（花 %d 金）", tostring(c.name), price))
    return true, string.format("%s 已入朝（花 %d 金）", tostring(c.name), price)
end

--- 生成一位"游方士人"（上门求仕）
---   属性比普通在野略好（30% 概率某维 +1），有名字/出身
---@param factionId number
---@return table
function CharacterSystem.spawnWanderer(factionId)
    local c = makeCharacter(factionId, "男", 22, 50)
    c.titleFrom = "游方士人"
    c.loyalty = math.random(50, 75)
    -- 30% 概率某一维额外 +1（"有本事的人才肯走动"）
    --   用 case 分支直接写字段（不走 c[k] 动态索引）：
    --   makeCharacter 的返回类型被推断成含字面量字段的表，动态索引赋值会报类型不符
    if math.random() < 0.30 then
        local attrs = { "diplomacy", "military", "management", "intrigue", "learning" }
        local k = attrs[math.random(#attrs)]
        if k == "diplomacy" then
            c.diplomacy = math.min(10, (c.diplomacy or 3) + 1)
        elseif k == "military" then
            c.military = math.min(10, (c.military or 3) + 1)
        elseif k == "management" then
            c.management = math.min(10, (c.management or 3) + 1)
        elseif k == "intrigue" then
            c.intrigue = math.min(10, (c.intrigue or 3) + 1)
        else
            c.learning = math.min(10, (c.learning or 3) + 1)
        end
    end
    return c
end

--- 年度：游方士人上门（照 CK3 的访客机制）
---   用户："十字军之王他们那个人才获取有很多途径"
---   为什么不走事件系统：EventSystem 的效果只走"插座"（Resources/Modifiers/Hooks），
---     **不允许事件改游戏内部状态**（见 Events.lua 文件头）。而"加一个人"是改角色表，
---     所以这里直接在年度推进里做，用消息通知玩家。
---   口径：每年约 25% 概率来一位（有上限，免得人才泛滥）；只对玩家势力发通知。
---@param gameState table
function CharacterSystem.processYearWanderers(gameState)
    if not gameState then return end
    for _, f in pairs(gameState.factions or {}) do
        if f.alive ~= false then
            -- 在野人才够多就不来了（上限 8，避免人才泛滥）
            local idle = 0
            for _, c in ipairs(f.characters or {}) do
                if c.alive ~= false and CharacterSystem.postCount(c) == 0 and not c.rank then idle = idle + 1 end
            end
            if idle < 8 and math.random() < 0.25 then
                local w = CharacterSystem.spawnWanderer(f.id)
                f.characters = f.characters or {}
                f.characters[#f.characters + 1] = w
                CharacterSystem._index(gameState, w)
                if f.id == gameState.playerFactionId and gameState.addMessage then
                    -- 报一下最强的那一维，让玩家知道值不值得用
                    local bestId, bestV = nil, 0
                    for _, a in ipairs(CharacterSystem.ATTRS) do
                        if (w[a.id] or 0) > bestV then bestId, bestV = a.id, w[a.id] end
                    end
                    local bestName = bestId or "学识"
                    for _, a in ipairs(CharacterSystem.ATTRS) do
                        if a.id == bestId then bestName = a.name end
                    end
                    gameState.addMessage(string.format(
                        "游方士人 %s 前来求仕（%s %d）", tostring(w.name), bestName, bestV),
                        "system")
                end
                print(string.format("[Character] %s 来投（势力 %s）", tostring(w.name), tostring(f.name)))
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- 阴谋（2026-09-28 第4步）
--
--   两类（用户："都要有"）：
--     ① 对他国下手（"离间"）：降低目标人物的忠诚/属性，削弱敌国
--     ② 对内控忠诚（"安抚"/"威慑"）：提升/打压自己人的忠诚，防止叛变
--
--   设计口径：
--     * 消耗**名声**（prestige）—— 阴谋是暗箱操作，花的是声望不是钱
--     * 有**成功率**，失败有代价（名声白花 + 可能暴露）
--     * 成功率取决于主使者的**谋略**（intrigue）vs 目标的谋略
--     * 冷却：同一个人一年只能被搞一次（防刷）
-- ---------------------------------------------------------------------------

--- 阴谋基础花费（名声）
CharacterSystem.SCHEME_COST = 60

--- 计算阴谋成功率（0~1）
---@param actor table 主使（谋略越高越强）
---@param target table 目标（谋略越高越难搞）
---@return number 0~1
function CharacterSystem.schemeChance(actor, target)
    local a = (actor and actor.intrigue or 3)
    local t = (target and target.intrigue or 3)
    -- 基础 50%，双方谋略差每点 ±8%
    local p = 0.5 + (a - t) * 0.08
    return math.max(0.1, math.min(0.9, p))
end

--- 对他国人物下手：离间（降忠诚 / 削属性）
---@param gameState table
---@param factionId number 主使势力
---@param actorId number 主使者（本国人物）
---@param targetId number 目标人物（他国）
---@return boolean ok
---@return string msg
function CharacterSystem.schemeAlienate(gameState, factionId, actorId, targetId)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return false, "势力不存在" end
    local actor = CharacterSystem.getById(gameState, actorId)
    local target = CharacterSystem.getById(gameState, targetId)
    if not actor or actor.factionId ~= factionId then return false, "主使者不在你麾下" end
    if not target or target.alive == false then return false, "目标不存在" end
    if target.factionId == factionId then return false, "不能离间自己人（用安抚/威慑）" end
    if target.schemeCooldown_ and target.schemeCooldown_ > 0 then
        return false, "此人最近已被算计过"
    end
    local cost = CharacterSystem.SCHEME_COST
    if (f.prestige or 0) < cost then
        return false, string.format("名声不足（需 %d）", cost)
    end
    f.prestige = f.prestige - cost
    target.schemeCooldown_ = 12          -- 一年内不再被算计
    -- 🔴 2026-11-17：给月结一个"有没有人在冷却"的标记。
    --   没有这个标记时，processMonthSchemes 每月要遍历「全部国家 × 全部人物」，
    --   而绝大多数人从来没被算计过 —— 纯空转。
    --   全项目只有这里会写 schemeCooldown_，所以标记不会漏设。
    gameState._anySchemeCooldown = true

    local chance = CharacterSystem.schemeChance(actor, target)
    if math.random() < chance then
        -- 成功：忠诚暴跌；若忠诚本就低，还会掉一项属性
        target.loyalty = math.max(0, (target.loyalty or 50) - math.random(15, 30))
        local extra = ""
        if (target.loyalty or 50) < 30 and math.random() < 0.5 then
            local attrs = { "diplomacy", "military", "management", "intrigue", "learning" }
            local k = attrs[math.random(#attrs)]
            target[k] = math.max(1, (target[k] or 3) - 1)
            -- 管理属性参与税收加成 → 只失效该人物所在省。
            if k == "management" then
                local pid = target.personal and target.personal.provinceId
                require("systems.EconomySystem").dropProvince(gameState, pid)
            end
            extra = "，其" .. k .. "受损"
        end
        print(string.format("[Scheme] 离间成功：%s 对 %s", tostring(actor.name), tostring(target.name)))
        return true, string.format("离间成功！%s 忠诚大降%s", tostring(target.name), extra)
    end
    print(string.format("[Scheme] 离间失败：%s 对 %s", tostring(actor.name), tostring(target.name)))
    return false, "事泄！名声白费，对方提高了警惕"
end

--- 对内控忠诚：安抚（+忠诚，稳）或威慑（大幅 +忠诚但有代价）
---@param gameState table
---@param factionId number
---@param actorId number 主使者
---@param targetId number 目标（本国人物）
---@param mode string "soothe"（安抚）| "intimidate"（威慑）
---@return boolean ok
---@return string msg
function CharacterSystem.schemeLoyalty(gameState, factionId, actorId, targetId, mode)
    local f = gameState and gameState.factions and gameState.factions[factionId]
    if not f then return false, "势力不存在" end
    local actor = CharacterSystem.getById(gameState, actorId)
    local target = CharacterSystem.getById(gameState, targetId)
    if not actor or actor.factionId ~= factionId then return false, "主使者不在你麾下" end
    if not target or target.alive == false then return false, "目标不存在" end
    if target.factionId ~= factionId then return false, "只能对自己人用（对外用离间）" end
    if target.id == actor.id then return false, "不能对自己下手" end

    local cost = CharacterSystem.SCHEME_COST
    if (f.prestige or 0) < cost then
        return false, string.format("名声不足（需 %d）", cost)
    end
    f.prestige = f.prestige - cost

    if mode == "intimidate" then
        -- 威慑：忠诚涨得多，但**稳定度**受损（人人自危）
        target.loyalty = math.min(100, (target.loyalty or 50) + math.random(20, 35))
        f.stability = math.max(0, (f.stability or 60) - 3)
        print(string.format("[Scheme] 威慑 %s：忠诚 → %d（稳定 -3）",
            tostring(target.name), target.loyalty))
        return true, string.format("%s 忠诚升至 %d（稳定度 -3）",
            tostring(target.name), target.loyalty)
    end
    -- 安抚：忠诚稳步涨，无副作用
    target.loyalty = math.min(100, (target.loyalty or 50) + math.random(10, 20))
    print(string.format("[Scheme] 安抚 %s：忠诚 → %d", tostring(target.name), target.loyalty))
    return true, string.format("%s 忠诚升至 %d", tostring(target.name), target.loyalty)
end

--- 月度推进：阴谋冷却递减
---@param gameState table
function CharacterSystem.processMonthSchemes(gameState)
    if not gameState then return end
    -- 🔴 2026-11-17 性能（用户："每月会卡顿"）：
    --   原来无条件遍历「全部国家 × 全部人物」，只为把 schemeCooldown_ 减 1。
    --   但 schemeCooldown_ 只在**离间成功**时设为 12（本文件 1399 行，全项目唯一写点），
    --   因此绝大多数月份没有人处于冷却 —— 这两层循环完全是空转。
    --   现在用 gameState._anySchemeCooldown 做闸门：没有任何人在冷却就整段跳过。
    --   ⚠️ 标记必须在**所有冷却都归零**时清掉，否则会永久 true（见下面循环末尾）。
    if not gameState._anySchemeCooldown then return end
    local stillAny = false
    for _, f in pairs(gameState.factions or {}) do
        for _, c in ipairs(f.characters or {}) do
            if c.schemeCooldown_ and c.schemeCooldown_ > 0 then
                c.schemeCooldown_ = c.schemeCooldown_ - 1
                if c.schemeCooldown_ <= 0 then c.schemeCooldown_ = nil
                else stillAny = true end
            end
        end
    end
    if not stillAny then gameState._anySchemeCooldown = nil end
end

-- ---------------------------------------------------------------------------
-- 年度推进：年龄增长 / 死亡 / 职位清理（2026-09-28）
--
-- 为什么需要这个：
--   原来只有 LeaderSystem 管君主的年龄和死亡（faction.leader），而 CharacterSystem
--   里那份"君主角色"、以及官员/后宫**完全不老化、不死亡** —— 两套数据各走各的。
--   结果：君主继位后角色表还是旧的；官员当到天荒地老。
--
-- 设计口径（用户拍板）：
--   * "人物生死"做成**开局设置项**（选国页），存 GameState.mortalityEnabled
--   * 开启 → 官员/后宫也会随年龄老死，职位空出来要重新任命（像 CK3）
--   * 关闭 → 只有君主会老死（LeaderSystem 管），官员/后宫不受影响
--   * **君主不在这里判死**（LeaderSystem 已经在管，避免同一年死两次/双重继承）
-- ---------------------------------------------------------------------------

--- 按年龄算年度死亡概率（与 LeaderSystem.deathChance 同口径，保证体感一致）
---@param age number
---@return number
local function deathChance(age)
    if age >= 70 then return 0.30 end
    if age >= 60 then return 0.15 end
    if age >= 50 then return 0.08 end
    if age >= 40 then return 0.03 end
    return 0.01
end

--- 年度推进：所有人物 +1 岁；开启"人物生死"时判定官员/后宫死亡并清理职位
---   由 main.lua 的 TimeSystem.on("year") 调用（紧挨 LeaderSystem.processYear）。
---@param gameState table
---@param time? table
function CharacterSystem.processYear(gameState, time)
    if not gameState then return end
    local Family = require("systems.FamilySystem")
    local succession = require("systems.PersonSuccession").ensure(gameState)
    local year = time and time.year or require("core.TimeSystem").getState().year
    if succession.lastCharacterYear == year then return end
    succession.lastCharacterYear = year
    local aged = {}
    local mortality = gameState.mortalityEnabled ~= false   -- 默认开
    for _, f in pairs(gameState.factions or {}) do
        do
            -- ① 所有活人继续增龄，亡国不杀人、不停止自然生命周期。
            -- 🔴 2026-11-17：改成**倒序遍历**。
            --   原来用 ipairs 正向走，而 Family.archive 现在会把人从 list 里移除
            --   （归档死者 = 从在朝名单移出，见 FamilySystem.archive）。正向遍历边删
            --   会跳过下一个元素，漏掉一个人的增龄。
            local function ageUp(list)
                for i = #(list or {}), 1, -1 do
                    local c = list[i]
                    if c.alive == false then
                        Family.archive(gameState, c, time)
                    elseif not aged[c.id] then
                        aged[c.id] = true
                        if c.lastAgeYear ~= year then c.age = (c.age or 30) + 1 end
                        c.lastAgeYear = year
                        if f.leaderId == c.id and f.leader then f.leader.age = c.age end
                    end
                end
            end
            ageUp(f.characters)
            ageUp(f.consorts)

            if mortality then
                -- ② 死亡判定：**跳过君主**（LeaderSystem 管，避免双重继承）
                local died = {}
                local function checkList(list)
                    for i = #(list or {}), 1, -1 do
                        local c = list[i]
                        local activeRuler = f.alive ~= false and f.leaderId == c.id and c.factionId == f.id
                        if not activeRuler then
                            if c.alive == false or math.random() < deathChance(c.age or 30) then
                                c.alive = false
                                -- 🔴 2026-11-17：archive 现在会**从 f.characters 移除**死者。
                                --   所以这里不能再 `table.remove(list, i)` ——
                                --   那会删掉第 i 位上的**另一个人**（原 i 已被前移）。
                                --   对 consorts 列表 archive 不管，需要自己删。
                                local isCharacters = (list == f.characters)
                                Family.archive(gameState, c, time)
                                -- 死了就腾出职位（官职/统帅/后宫位号）
                                if c.posts then c.posts = nil end
                                died[#died + 1] = c
                                if not isCharacters then table.remove(list, i) end
                            end
                        end
                    end
                end
                checkList(f.characters)
                checkList(f.consorts)

                -- ③ 在职官员死了 → 清掉 provinceCommanders 里指向他的统帅位
                if #died > 0 and f.provinceCommanders then
                    local deadIds = {}
                    for _, c in ipairs(died) do deadIds[c.id] = true end
                    for pid, cid in pairs(f.provinceCommanders) do
                        if deadIds[cid] then f.provinceCommanders[pid] = nil end
                    end
                end

                -- ④ 通知玩家（只报自己势力的，AI 的不刷屏）
                if #died > 0 and f.id == gameState.playerFactionId and gameState.addMessage then
                    for _, c in ipairs(died) do
                        local role = c.gender == "女" and "后宫" or "臣属"
                        gameState.addMessage(string.format("%s %s 亡故（享年 %d）",
                            role, c.name or "?", c.age or 0), "system")
                    end
                end

                -- ⑤ 人才补充：死光了就补新人，否则国家会没人可用
                local list = charactersOf(f)
                if f.alive ~= false and #list < 3 then
                    local need = math.random(2, 4)
                    for _ = 1, need do
                        local nc = makeCharacter(f.id, "男", 20, 45)
                        list[#list + 1] = nc
                        CharacterSystem._index(gameState, nc)
                    end
                end
                -- 后宫同理（保持 1~3 人，别断档）
                f.consorts = f.consorts or {}
                local cs = f.consorts
                if f.alive ~= false and #cs < 1 then
                    local need = math.random(1, 3)
                    for i = 1, need do
                        local c = makeCharacter(f.id, "女", 16, 30)
                        c.rank = CharacterSystem.CONSORT_RANKS[math.min(i, #CharacterSystem.CONSORT_RANKS)]
                        c.posts = nil
                        cs[#cs + 1] = c
                        CharacterSystem._index(gameState, c)
                    end
                end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- 后宫
-- ---------------------------------------------------------------------------
--- 确保妃嫔记录带上 ownerId（2026-10-22）
---   为什么需要：妃嫔生育要求 `concubineOf == 国君.id`（见 FamilySystem.canBirth），
---   但历史代码在多个地方生成妃嫔（consortsOf / 月度补员 / 读档），
---   有的没写这个字段 → 那些妃嫔永远生不了孩子。
---   这里统一补：缺什么补什么，幂等，可随时调。
---@param gameState table
---@param factionId number
---@return table[] 该势力的妃嫔表
function CharacterSystem.ensureConcubineLinks(gameState, factionId)
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return {} end
    f.consorts = f.consorts or {}
    local rulerId = f.leaderId
    if not rulerId then return f.consorts end
    for _, c in ipairs(f.consorts) do
        if c.concubineOf == nil then
            c.concubineOf = rulerId
        end
    end
    return f.consorts
end

--- 遣散一位妃嫔（2026-10-22，照 CK3：**自由遣散，无代价**）
---   CK3 原文："Can be dismissed freely without penalty or piety cost"
---   这里：从后宫移除，人留在势力内成为普通在野人物（不删数据，履历保留）。
---@param gameState table
---@param factionId number
---@param consortId number
---@return boolean ok, string|nil reason
function CharacterSystem.dismissConsort(gameState, factionId, consortId)
    local f = gameState.factions and gameState.factions[factionId]
    if not f or not f.consorts then return false, "势力或后宫不存在" end
    if #f.consorts <= 1 then return false, "后宫至少留一人（可先纳新人再遣散）" end
    for i = #f.consorts, 1, -1 do
        local c = f.consorts[i]
        if c.id == consortId then
            table.remove(f.consorts, i)
            c.concubineOf = nil
            c.rank = nil
            -- 人还在势力里（能作为普通人物被查看/任用），只是不再是妃嫔
            if f.characters then
                local exists = false
                for _, x in ipairs(f.characters) do if x.id == c.id then exists = true break end end
                if not exists then f.characters[#f.characters + 1] = c end
            end
            return true, nil
        end
    end
    return false, "后宫没有此人"
end

--- 取（或生成）势力后宫
---@param gameState table
---@param factionId number
---@return table[]
function CharacterSystem.consortsOf(gameState, factionId)
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return {} end
    f.consorts = f.consorts or {}
    if #f.consorts == 0 then
        local n = math.random(2, 4)
        for i = 1, n do
            local c = makeCharacter(factionId, "女", 16, 35)
            c.rank = CharacterSystem.CONSORT_RANKS[math.min(i, #CharacterSystem.CONSORT_RANKS)]
            c.posts = nil
            f.consorts[#f.consorts + 1] = c
            CharacterSystem._index(gameState, c)
        end
    end
    return f.consorts
end

--- 人物模块是否启用（模组 100007）。
---   关闭时整个模块"空转"：查询返回空，动作不执行，不报错。
---   45 个调用方不用改 —— 它们拿到空表/0/nil，业务照常跑完。
---@return boolean
function CharacterSystem.isEnabled()
    local ok, Features = pcall(require, "core.Features")
    if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then return true end
    return Features.on("people") == true
end

--- 关闭时各查询函数该返回什么（键 = 函数名）。
---   ⚠️ 只列"返回值不是 nil 也安全"的；没列的返回 nil。
---   表类型：调用方通常直接 ipairs/for-in，空表最安全。
---   数值类型：调用方通常直接参与乘法/比较，0 最安全。
---@type table<string, any>
local EMPTY_RET = {
    -- 返回数组
    listOf = {}, candidatesFor = {}, activeOf = {}, consortsOf = {},
    inheritanceOrder = {}, childrenOf = {}, postList = {},
    -- 返回布尔（"没有这个人"）
    isActive = false, hasPost = false, isRuler = false,
    -- 返回数值
    dutyValue = 0, trainCost = 0, trainingCost = 0, recruitPrice = 0,
    schemeChance = 0, birthChance = 0, postCount = 0,
}

--- 关闭模式下：把函数替换成"返回空值"的版本；数据表原样保留。
local function makeDisabled()
    local proxy = {}
    for key, value in pairs(CharacterSystem) do
        if type(value) == "function" then
            local ret = EMPTY_RET[key]
            if ret == nil then
                proxy[key] = function() return nil end
            else
                proxy[key] = function() return ret end
            end
        else
            proxy[key] = value          -- ATTRS / POSTS / CONSORT_RANKS / MILITARY_POSTS 等
        end
    end
    -- ⚠️ 特殊：ensureInit 关闭时也必须标记"已就绪"。
    --   否则调用方（GameBootstrap / 存档）每帧都认为"人物还没初始化"，
    --   会反复调用，启动集成测试当场报"二次造人"。
    --   关闭时什么都不造，但状态位要照常推进。
    proxy.ensureInit = function(gameState)
        if gameState then gameState._charactersReady = true end
        return true
    end
    proxy.rebuildIndex = function() return 0 end
    proxy.registerModifiers = function() end
    proxy.migratePosts = function() end
    return proxy
end

if not CharacterSystem.isEnabled() then
    print("[Character] 人物模块已关闭（模组 100007）：所有查询返回空，任命/继承/考课不执行")
    return makeDisabled()
end

return CharacterSystem
