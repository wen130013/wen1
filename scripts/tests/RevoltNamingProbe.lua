-- 叛军命名 + 民变节奏验证（2026-10-24）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/RevoltNamingProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① 国名不再等于省名（都带政权后缀）
--   ② 不再出现「（2）」这种数字括号
--   ③ 同地多国时后缀递进，不重复
--   ④ 民变有月度全局配额
--   ⑤ 同省冷却生效
--   ⑥ 交战中的省不触发
local Core = require("systems/CoreSystem")
local Mood = require("systems/MoodRevoltSystem")
local GameConfig = require("config.GameConfig")
local Hooks = require("systems.Hooks")

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Revolt] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Revolt] %s %s%s", ok and "PASS" or "FAIL", name,
        detail and (" " .. tostring(detail)) or ""))
end

--- 造一个最小世界
local function fixture()
    local gs = { factions = {}, relations = {}, provinces = {}, battles = {} }
    gs.factions[1] = { id = 1, name = "楚", fullName = "楚国", capitalId = 100,
        provinces = {}, alive = true, color = { 200, 120, 60, 255 }, mods = {} }
    -- 三个同名"流沙"省（模拟 eu4 包的重名省）
    for i, pid in ipairs({ 100, 101, 102 }) do
        gs.provinces[pid] = {
            id = pid, name = "流沙", center = { 1000 + i * 100, 1000 },
            ownerId = 1, mood = 60, stability = 60, population = 1000,
            isOcean = false, isWasteland = false,
        }
    end
    gs.factions[1].provinces = { 100, 101, 102 }
    gs.relations[1] = {}
    return gs
end

print("[Revolt] ===== 开始验证 =====")

-- ① 国名不再等于省名
do
    local gs = fixture()
    local name, fullName = Core.suggestName(gs, 100, 1)
    checkTrue("国名不等于省名", name ~= "流沙", "name=" .. tostring(name))
    -- 两条合法路径：① 方位+母国名（东楚）② 省名+政权后缀（流沙伯国）
    --   两者都与省名可区分；路径 ① 不带后缀是正确的（"东楚"本来就是国名形态）
    local isDirectional = (name:find("楚") ~= nil)
    local hasSuffix = name:find("伯国") ~= nil or name:find("侯国") ~= nil
        or name:find("公国") ~= nil or name:find("王国") ~= nil
    checkTrue("国名可辨识（方位名或带后缀）", isDirectional or hasSuffix,
        "name=" .. tostring(name))
    checkTrue("无数字括号", name:find("（") == nil and name:find("%(") == nil, "name=" .. tostring(name))
    checkTrue("fullName 非空", fullName ~= nil and fullName ~= "")
end

-- ② 同地第二国后缀递进
do
    local gs = fixture()
    local n1 = Core.suggestName(gs, 100, 1)
    gs.factions[2] = { id = 2, name = n1, fullName = n1, alive = true }
    local n2 = Core.suggestName(gs, 101, 1)
    checkTrue("第二个同地名不同", n2 ~= n1, "n1=" .. tostring(n1) .. " n2=" .. tostring(n2))
    checkTrue("第二个仍无数字括号", n2:find("（") == nil and n2:find("%(") == nil, "n2=" .. tostring(n2))

    gs.factions[3] = { id = 3, name = n2, fullName = n2, alive = true }
    local n3 = Core.suggestName(gs, 102, 1)
    checkTrue("第三个仍不同", n3 ~= n1 and n3 ~= n2, "n3=" .. tostring(n3))
    checkTrue("第三个仍无数字括号", n3:find("（") == nil and n3:find("%(") == nil, "n3=" .. tostring(n3))
end

-- ③ 后缀用尽后走上位方向前缀，不用数字
do
    local gs = fixture()
    -- 手动占用 4 个同地名
    for i = 1, 4 do
        gs.factions[10 + i] = { id = 10 + i, name = "流沙" .. i .. "国", fullName = "流沙" .. i .. "国", alive = true }
    end
    local name = Core.suggestName(gs, 100, 1)
    checkTrue("超出上限仍不用数字括号", name:find("（") == nil and name:find("%(") == nil, "name=" .. tostring(name))
end

-- ④ 民变：全局配额（**单月**硬上限）
--   ⚠️ 不能只断言"50 个月总共触发次数 < 配额×50" —— 那个条件恒真，抓不到 bug
--   （2026-10-24 反向验证实证：把配额改 0（不限）后仍然 PASS）。
--   正确做法：造**大量**低民心省，只看**单个月**的触发次数。
--     有配额 → 单月必然 ≤ 配额；无配额 → 概率 0.08 × 200 省 ≈ 16 次/月，必然超。
do
    local cfg = GameConfig.ProvinceOrder
    check("配置有概率上限", cfg.MOOD_REVOLT_CHANCE ~= nil, true)
    check("配置有月度配额", cfg.MOOD_REVOLT_MAX_PER_MONTH ~= nil, true)
    checkTrue("概率上限已降低", (cfg.MOOD_REVOLT_CHANCE or 1) <= 0.10,
        "chance=" .. tostring(cfg.MOOD_REVOLT_CHANCE))

    local quota = cfg.MOOD_REVOLT_MAX_PER_MONTH or 1
    local gs = { factions = {}, relations = {}, provinces = {}, battles = {} }
    gs.factions[1] = { id = 1, name = "楚", fullName = "楚国", capitalId = 1,
        provinces = {}, alive = true, color = { 200, 120, 60, 255 }, mods = {} }
    gs.relations[1] = {}
    -- 200 个省，民心全 0（最高概率），且互不冷却
    for i = 1, 200 do
        gs.provinces[i] = { id = i, name = "省" .. i,
            ownerId = 1, mood = 0, stability = 60, population = 1000,
            isOcean = false, isWasteland = false }
        gs.factions[1].provinces[#gs.factions[1].provinces + 1] = i
    end

    -- 只跑 1 个月，重复 30 次，记录单月最大触发数
    local origFire = Hooks.fire
    local maxPerOneMonth = 0
    math.randomseed(20261024)
    for _ = 1, 30 do
        -- 每次重置民心（避免上月抬高影响）
        for i = 1, 200 do
            gs.provinces[i].mood = 0
            gs.provinces[i].moodRevoltUntil = nil
        end
        local fired = 0
        Hooks.fire = function(kind, payload)
            if kind == "rebellion" then fired = fired + 1 end
            return origFire(kind, payload)
        end
        Mood.processMonth(gs)
        Hooks.fire = origFire
        if fired > maxPerOneMonth then maxPerOneMonth = fired end
    end

    checkTrue("单月触发不超过配额", maxPerOneMonth <= quota,
        "单月最多=" .. maxPerOneMonth .. " 配额=" .. quota)
    checkTrue("确实会触发（不是完全不触发）", maxPerOneMonth >= 1,
        "单月最多=" .. maxPerOneMonth)
end

-- ⑤ 同省冷却
do
    local cfg = GameConfig.ProvinceOrder
    local gs = fixture()
    gs.provinces[100].mood = 0
    gs.provinces[100].moodRevoltUntil = 1e9   -- 永远在冷却
    gs.provinces[101].mood = 60
    gs.provinces[102].mood = 60

    local fired = 0
    local origFire = Hooks.fire
    Hooks.fire = function(kind, payload)
        if kind == "rebellion" then fired = fired + 1 end
        return origFire(kind, payload)
    end
    for _ = 1, 30 do Mood.processMonth(gs) end
    Hooks.fire = origFire
    check("冷却中的省不触发", fired, 0)
    checkTrue("冷却配置存在", (cfg.MOOD_REVOLT_COOLDOWN or 0) > 0,
        "cooldown=" .. tostring(cfg.MOOD_REVOLT_COOLDOWN))
end

-- ⑥ 交战中的省不触发
do
    local gs = fixture()
    for _, pid in ipairs({ 100, 101, 102 }) do
        gs.provinces[pid].mood = 0
        gs.battles[pid] = { att = {}, def = {} }
    end
    local fired = 0
    local origFire = Hooks.fire
    Hooks.fire = function(kind, payload)
        if kind == "rebellion" then fired = fired + 1 end
        return origFire(kind, payload)
    end
    for _ = 1, 30 do Mood.processMonth(gs) end
    Hooks.fire = origFire
    check("交战中的省不触发", fired, 0)
end

-- ⑦ 阈值可通过配置关闭
do
    local gs = fixture()
    local cfg = GameConfig.ProvinceOrder
    local saved = cfg.MOOD_REVOLT
    cfg.MOOD_REVOLT = 0
    local fired = 0
    local origFire = Hooks.fire
    Hooks.fire = function(kind, payload)
        if kind == "rebellion" then fired = fired + 1 end
        return origFire(kind, payload)
    end
    for _, pid in ipairs({ 100, 101, 102 }) do gs.provinces[pid].mood = 0 end
    for _ = 1, 30 do Mood.processMonth(gs) end
    Hooks.fire = origFire
    cfg.MOOD_REVOLT = saved
    check("阈值 0 = 关闭机制", fired, 0)
end

print(string.format("[Revolt] 结果 PASS=%d FAIL=%d", pass, fail))
engine:Exit()
