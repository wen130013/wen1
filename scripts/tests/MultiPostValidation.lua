-- E1 专项：一人多职（对照 CK3：一个角色可同时担任多个职务）。
-- 同时验证：职位**不再给数值加成**（改为"解锁操作"，本批只做去掉加成）。
--
-- 守住：
--   ① 一人可同时担任两个职位（现在做不到 —— 任命第二个会把第一个顶掉）
--   ② getHolder 两个职位各返回同一人
--   ③ 同一职位只能有一人（任命新的，旧的自动卸任）
--   ④ 罢免只卸指定职位，其他职位保留
--   ⑤ 君主是身份（isRuler），可同时兼职位
--   ⑥ 职位不再注册数值加成规则
local Char = require("systems.CharacterSystem")
local Config = require("config.GameConfig")

local function world()
    local gs = {
        playerFactionId = 1,
        factions = {
            [1] = { id = 1, name = "甲", provinces = { 1 }, capitalId = 1, armySize = 0,
                gold = 10000, food = 10000, characters = {}, provinceCommanders = {},
                mainUnitId = "light_inf", policies = {} },
        },
        provinces = { [1] = { id = 1, ownerId = 1, garrison = 0, morale = 100, neighbors = {} } },
        armies = {}, battles = {}, wars = {}, relations = {}, manpower = {},
    }
    Char.ensureInit(gs)
    return gs
end

-- 造一个测试人物（直接塞进势力）
local function addChar(gs, fid, name)
    local f = gs.factions[fid]
    local c = { id = (gs._nextTestId or 9000) + 1, name = name, age = 30, gender = "男",
        diplomacy = 5, military = 5, management = 5, intrigue = 5, learning = 5,
        loyalty = 70, factionId = fid, alive = true, traits = {} }
    gs._nextTestId = c.id
    f.characters[#f.characters + 1] = c
    return c
end

local function run()
    local gs = world()
    local a = addChar(gs, 1, "甲某")

    -- ① 一人任两职
    assert(Char.appoint(gs, 1, "chancellor", a.id), "任命丞相失败")
    local ok2, reason2 = Char.appoint(gs, 1, "generalissimo", a.id)
    assert(ok2, "兼任大将军失败：" .. tostring(reason2))

    -- ② 两个职位都指向同一人
    local h1 = Char.getHolder(gs, 1, "chancellor")
    local h2 = Char.getHolder(gs, 1, "generalissimo")
    assert(h1 and h1.id == a.id, "丞相不是甲某")
    assert(h2 and h2.id == a.id, "大将军不是甲某（一人多职未生效）")
    print("[MultiPost] PASS ① 一人同时担任丞相 + 大将军")

    -- ③ 同一职位只能一人：任命新的，旧的自动卸任（但**其他**职位保留）
    local b = addChar(gs, 1, "乙某")
    assert(Char.appoint(gs, 1, "chancellor", b.id), "任命乙为丞相失败")
    assert(Char.getHolder(gs, 1, "chancellor").id == b.id, "新丞相未上任")
    -- 甲某的**丞相**没了，但**大将军**应该还在
    local h2b = Char.getHolder(gs, 1, "generalissimo")
    assert(h2b and h2b.id == a.id, "换丞相时误卸了甲某的大将军（应只卸丞相）")
    print("[MultiPost] PASS ② 同职位换人只卸该职位，其他职位保留")

    -- ④ 罢免只卸指定职位
    assert(Char.dismiss(gs, 1, "generalissimo"), "罢免大将军失败")
    assert(Char.getHolder(gs, 1, "generalissimo") == nil, "罢免后仍有人")
    assert(Char.getHolder(gs, 1, "chancellor").id == b.id, "罢免误伤了别的职位")
    print("[MultiPost] PASS ③ 罢免只卸指定职位")

    -- ⑤ 君主身份可兼职位（君主是 isRuler 身份，不是职位）
    local ruler = addChar(gs, 1, "君主某")
    ruler.isRuler = true
    assert(Char.appoint(gs, 1, "astrologer", ruler.id) ~= false, "君主不能兼职位（应可以）")
    local ast = Char.getHolder(gs, 1, "astrologer")
    assert(ast and ast.id == ruler.id, "君主兼任未生效")
    assert(ast.isRuler == true and Char.hasPost(ast, "astrologer"),
        "君主身份与官职未分离")
    print("[MultiPost] PASS ④ 君主可兼任职位（身份与官职分离）")

    -- ⑤b 旧档迁移：post 字符串 → posts 表
    local old = addChar(gs, 1, "旧档某")
    old.posts = nil
    old.post = "censor"          -- 模拟旧档字段
    local oldRuler = addChar(gs, 1, "旧档君")
    oldRuler.posts = nil
    oldRuler.post = "君主"
    Char.migratePosts(gs)
    assert(Char.hasPost(old, "censor"), "旧档 post 未迁移成 posts")
    assert(old.post == nil, "旧档 post 字段未清空")
    assert(oldRuler.isRuler == true, "旧档 '君主' 未迁成 isRuler")
    assert(oldRuler.post == nil, "旧档君主 post 未清空")
    print("[MultiPost] PASS ⑤ 旧档 post 字符串迁移成 posts 表 / isRuler")

    -- ⑥ 职位不再注册数值加成
    local Modifiers = require("systems.Modifiers")
    local hasPostRule = false
    for _, r in ipairs(Modifiers.rules_ or {}) do
        if r.source and tostring(r.source):find("^post:") then hasPostRule = true end
    end
    assert(not hasPostRule, "职位仍在注册数值加成规则（应已移除）")
    print("[MultiPost] PASS ⑥ 职位不再给数值加成")

    print("[MultiPost] ALL PASS")
end

function Start()
    local ok, err = pcall(run)
    if not ok then
        print("[MultiPost] FAIL " .. tostring(err))
        log:Write(LOG_ERROR, "[MultiPost] FAIL " .. tostring(err))
    end
    engine:Exit()
end
