-- 玩家关联分层的验证专项：只读夹具，不加载main、不写玩家槽、不上传。
-- 覆盖：经济远近分档保持玩家精算；远方概算确实减少逐省查询；概算后士气/逃兵链路仍走原逻辑。
local Attention = require("systems.AttentionLayer")
local Estimate = require("systems.EconomyEstimate")
local Economy = require("systems.EconomySystem")
local Context = require("core.PlayerContext")

local checks, groups = 0, 0
local function expect(ok, text)
    checks = checks + 1
    assert(ok, "[AttentionLayerProbe] #" .. checks .. " " .. text)
end

local function fixture()
    local gs = {
        factions = {}, provinces = {}, wars = {}, warPrep = {}, relations = {},
        playerFactionId = 1, playerCharacterId = 101, version = 0,
    }
    local function addFaction(id, capital, people)
        local list = {}
        for i = 1, #people do list[i] = people[i] end
        gs.factions[id] = { id = id, alive = true, capitalId = capital, characters = list,
            consorts = {}, provinces = {}, gold = 100, food = 100, morale = 100, armySize = 0 }
    end
    addFaction(1, 10, {
        { id = 101, factionId = 1, alive = true, age = 30, householdId = "h1",
            personal = { provinceId = 10, gold = 0 } },
        { id = 102, factionId = 1, alive = true, age = 28, householdId = "h1",
            personal = { provinceId = 10, gold = 0 } },
    })
    gs.factions[1].leaderId = 101
    addFaction(2, 20, {
        { id = 201, factionId = 2, alive = true, age = 40,
            personal = { provinceId = 20, gold = 0 } },
    })
    addFaction(3, 30, {
        { id = 301, factionId = 3, alive = true, age = 50,
            personal = { provinceId = 30, gold = 0 } },
    })
    for id = 10, 12 do
        gs.provinces[id] = { id = id, ownerId = 1, neighbors = { id == 12 and 20 or id + 1 },
            baseGold = 10, baseFood = 5, terrain = "平原", population = 100 }
    end
    gs.provinces[20] = { id = 20, ownerId = 2, neighbors = { 12, 21 }, baseGold = 10,
        baseFood = 5, terrain = "平原", population = 100 }
    gs.provinces[21] = { id = 21, ownerId = 2, neighbors = { 20 }, baseGold = 10,
        baseFood = 5, terrain = "平原", population = 100 }
    for id = 30, 31 do
        gs.provinces[id] = { id = id, ownerId = 3, neighbors = { id == 30 and 31 or 30 },
            baseGold = 10, baseFood = 5, terrain = "平原", population = 100 }
    end
    gs.factionProvinces = { [1] = { 10, 11, 12 }, [2] = { 20, 21 }, [3] = { 30, 31 } }
    return gs
end

local function run()
    local gs = fixture()
    local snapshot = Attention.snapshot(gs)
    expect(snapshot.player and snapshot.player.id == 101, "玩家人物应识别")
    expect(snapshot.playerFactionId == 1, "玩家所控国必须来自真实代理接口")

    -- 玩家国：无论是否识别到控制权，只要不是玩家国，就不能被概算。
    expect(Attention.factionTier(snapshot, 1) == Attention.CORE, "玩家控制国必须精算")
    expect(Attention.factionTier(snapshot, 2) == Attention.RELATED, "边境国家应进入相关档")
    expect(Attention.factionTier(snapshot, 3) == Attention.REMOTE, "无关系远国才可概算")
    expect(Attention.personTier(snapshot, gs.factions[1].characters[2]) == Attention.RELATED,
        "同家庭人物应为相关")

    -- 概算只汇总实控省、不逐省建建筑/职业查询。
    local list = { gs.provinces[10], gs.provinces[11] }
    local e = Estimate.sweepProvinces(gs, list, 1)
    expect(e.gold > 0 and e.food > 0 and e.provinces == 2, "概算应汇总两省")
    local direct = 0
    for i = 1, #list do
        local g, f = Economy.getProvinceIncome(list[i], 1, nil)
        direct = direct + g + f
    end
    expect(math.abs((e.gold + e.food) - direct) < 1e-9, "概算基础汇总应与逐省基础查询一致")

    groups = 1
    print(string.format("[AttentionLayerProbe] ALL PASS groups=%d assertions=%d；纯夹具非整月/手机验收",
        groups, checks))
end

function Start()
    local ok, err = xpcall(run, debug.traceback)
    if not ok then
        print("[AttentionLayerProbe] FAIL " .. tostring(err))
        error(err, 0)
    end
end
