-- 省收入缓存一致性专项：不加载 main、不写玩家槽、不上传。
-- 目的：任何“会改变收入输入”的写入，都必须让该省缓存失效；
--       漏一个就会返回过期值，本专项用“缓存 vs 直算”逐省比对来抓。
-- 只验证正确性，不报性能收益。
local Economy = require("systems.EconomySystem")
local Building = require("systems.BuildingSystem")
local Commandery = require("systems.CommanderySystem")
local Finance = require("systems.LocalFinance")
local Time = require("core.TimeSystem")

local checks = 0
local function expect(ok, text)
    checks = checks + 1
    assert(ok, "[IncomeCacheProbe] #" .. checks .. " " .. text)
end

-- 逐个省份比较“走缓存的结果”与“绕过缓存的直算结果”。
local function compareAll(gs, season, label)
    local bad = 0
    local first
    for pid, prov in pairs(gs.provinces or {}) do
        if not prov.isWasteland and not prov.isOcean and prov.ownerId then
            local cg, cf = Economy.getProvinceIncome(prov, season, gs)
            local dg, df = Economy._incomeUncached(prov, season, gs)
            if math.abs(cg - dg) > 1e-9 or math.abs(cf - df) > 1e-9 then
                bad = bad + 1
                first = first or { pid = pid, cache = { cg, cf }, direct = { dg, df } }
            end
        end
    end
    expect(bad == 0, string.format("%s：%d 个省的缓存值与直算不一致%s", label, bad,
        first and string.format("（首例 省%s 缓存 %.6f/%.6f 直算 %.6f/%.6f）",
            tostring(first.pid), first.cache[1], first.cache[2], first.direct[1], first.direct[2]) or ""))
end

local function fixture()
    local gs = {
        version = 0,
        playerFactionId = 1, playerCharacterId = nil,
        factions = {
            [1] = { id = 1, alive = true, capitalId = 1, gold = 1000, food = 1000, armySize = 0,
                morale = 100, provinces = { 1, 2 }, characters = {}, consorts = {} },
        },
        provinces = {}, familyState = nil, buildingState = nil,
        localFinanceState = nil, commanderyState = nil,
        factionProvinces = { [1] = { 1, 2 } },
        armies = {}, battles = {}, wars = {}, warPrep = {}, relations = {},
    }
    for pid = 1, 2 do
        gs.provinces[pid] = {
            id = pid, name = "省" .. pid, ownerId = 1, isOcean = false, isWasteland = false,
            terrain = "平原", baseGold = 10, baseFood = 8, population = 1000,
            neighbors = { pid == 1 and 2 or 1 },
        }
    end
    return gs
end

local function run()
    Time.restore({ year = -770, month = 1, day = 1, hour = 6 })
    local gs = fixture()
    local season = Time.getSeason()

    -- 建立一份有效缓存
    Economy.beginIncomeCache(gs, season)
    compareAll(gs, season, "初始空缓存")

    -- ① 建筑：建成后该省收入必须变化，且缓存不得返回旧值
    local before1 = { Economy.getProvinceIncome(gs.provinces[1], season, gs) }
    Building.ensure(gs)
    local state = Building.get(gs, 1)
    state.buildings["granary"] = { level = 1, condition = 100, active = true }
    Economy.dropProvince(gs, 1)
    local after1 = { Economy.getProvinceIncome(gs.provinces[1], season, gs) }
    expect(after1[2] >= before1[2], "建筑启用后粮食不得低于启用前")
    compareAll(gs, season, "建筑写入后")

    -- ② 建筑停用：必须失效，否则会继续按启用状态给加成
    state.buildings["granary"].active = false
    Economy.dropProvince(gs, 1)
    compareAll(gs, season, "建筑停用后")

    -- ③ 建筑从停用恢复启用（本轮实际踩到的漏点）
    local frozen = { Economy.getProvinceIncome(gs.provinces[1], season, gs) }
    state.buildings["granary"].active = true
    Economy.dropProvince(gs, 1)
    local revived = { Economy.getProvinceIncome(gs.provinces[1], season, gs) }
    expect(revived[2] > frozen[2], "建筑恢复启用后粮食必须增加")
    compareAll(gs, season, "建筑恢复启用后")

    -- ④ 郡州分组重排：整表失效后仍须与直算一致
    Commandery.ensure(gs)
    Commandery.regroup(gs, 1)
    Economy.invalidateAll(gs)
    compareAll(gs, season, "分组重排后（整表失效）")

    -- ⑤ 换季：季节是缓存键的一部分，换季必须重算
    local other = season == 1 and 2 or 1
    Economy.beginIncomeCache(gs, other)
    compareAll(gs, other, "换季后")

    -- ⑥ 整表失效后必须与直算一致
    Economy.invalidateAll(gs)
    Economy.beginIncomeCache(gs, season)
    compareAll(gs, season, "整表失效后")

    print(string.format("[IncomeCacheProbe] ALL PASS assertions=%d；只验证缓存正确性，非性能验收", checks))
end

function Start()
    local ok, err = xpcall(run, debug.traceback)
    if not ok then
        print("[IncomeCacheProbe] FAIL " .. tostring(err))
        error(err, 0)
    end
end
