-- buildIndex 内部拆解（只读诊断，不改玩法代码）。
-- 量：① pairs 收集+分组 ② provinceKeys 排序 ③ 第二遍建 sources/supply 各占多少。
-- 用法：SHOT_MODE=1 UrhoXRuntime tests/PerfIndex.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--   环境变量：PERF_ROUNDS(默认9) PERF_WARMUP(默认60)

local Time = require("core.TimeSystem")
local GameState = require("core.GameState")
local Ledger = require("systems.MilitaryLedger")
require("main")
local gameStart = Start

local ROUNDS = tonumber(os.getenv("PERF_ROUNDS") or "") or 9
local WARMUP = tonumber(os.getenv("PERF_WARMUP") or "") or 60
local frames, started = 0, false

local function stat(label, samples)
    local s = {}
    for i = 1, #samples do s[i] = samples[i] end
    table.sort(s)
    local n = #s
    local sum = 0
    for _, v in ipairs(s) do sum = sum + v end
    local function p(q) local i = math.ceil(n * q); if i < 1 then i = 1 end; if i > n then i = n end; return s[i] end
    print(string.format("[PerfIndex] %-40s 中位 %7.3f ms | 平均 %7.3f | 最大 %7.3f | n=%d",
        label, p(0.5), n > 0 and sum / n or 0, s[n] or 0, n))
end

local function sample(fn)
    local t = {}
    for i = 1, ROUNDS do
        collectgarbage("collect")
        local t0 = os.clock()
        fn()
        t[i] = (os.clock() - t0) * 1000
    end
    return t
end

local function breakdown()
    local provinces = GameState.provinces or {}
    local nAll, nNum, nOwned, nOcean = 0, 0, 0, 0
    for pid, p in pairs(provinces) do
        nAll = nAll + 1
        if type(pid) == "number" then nNum = nNum + 1 end
        if (p.occupiedBy or p.ownerId) ~= nil then nOwned = nOwned + 1 end
        if p.isOcean or p.isWasteland then nOcean = nOcean + 1 end
    end
    print(string.format("[PerfIndex] 全省 %d（数字键 %d，有主 %d，海洋/废土 %d），轮数 %d",
        nAll, nNum, nOwned, nOcean, ROUNDS))

    -- 整段
    stat("buildIndex(整段)", sample(function() Ledger.buildIndex(GameState) end))

    -- ① pairs 收集 + 按 fid 分组（不排序）
    stat("① pairs 收集+分组(不排序)", sample(function()
        local keys, grouped = {}, {}
        for pid, p in pairs(provinces) do
            keys[#keys + 1] = pid
            local fid = p.occupiedBy or p.ownerId
            if fid ~= nil then
                local ids = grouped[fid]
                if not ids then ids = {}; grouped[fid] = ids end
                ids[#ids + 1] = pid
            end
        end
    end))

    -- ② 对收集到的键排序（带类型检查的比较器，即现状）
    local keys = {}
    for pid in pairs(provinces) do keys[#keys + 1] = pid end
    stat("② 排序(现状比较器 type+tostring)", sample(function()
        local k = {}
        for i = 1, #keys do k[i] = keys[i] end
        table.sort(k, function(a, b)
            if type(a) == "number" and type(b) == "number" then return a < b end
            return tostring(a) < tostring(b)
        end)
    end))
    stat("② 排序(纯数字比较器)", sample(function()
        local k = {}
        for i = 1, #keys do k[i] = keys[i] end
        table.sort(k, function(a, b) return a < b end)
    end))

    -- ③ 第二遍：按已排序键建 sources/supply
    local sortedKeys = {}
    for i = 1, #keys do sortedKeys[i] = keys[i] end
    table.sort(sortedKeys, function(a, b)
        if type(a) == "number" and type(b) == "number" then return a < b end
        return tostring(a) < tostring(b)
    end)
    stat("③ 第二遍建 sources/supply", sample(function()
        local sources, supply = {}, {}
        local function add(fid, source, field)
            if fid == nil then return end
            local list = sources[fid]
            if not list then list = {}; sources[fid] = list end
            list[#list + 1] = { source = source, field = field, size = 0 }
        end
        for _, pid in ipairs(sortedKeys) do
            local p = provinces[pid]
            local fid = p.occupiedBy or p.ownerId
            add(fid, p, "garrison")
            if fid ~= nil and not p.isOcean and not p.isWasteland then
                local ids = supply[fid]
                if not ids then ids = {}; supply[fid] = ids end
                ids[#ids + 1] = pid
            end
        end
    end))

    -- 对照：连排序一起（现状 ①②③ 合计）
    stat("①+②+③ 合计(模拟现状)", sample(function()
        local k, grouped = {}, {}
        for pid, p in pairs(provinces) do
            k[#k + 1] = pid
            local fid = p.occupiedBy or p.ownerId
            if fid ~= nil then
                local ids = grouped[fid]
                if not ids then ids = {}; grouped[fid] = ids end
                ids[#ids + 1] = pid
            end
        end
        table.sort(k, function(a, b)
            if type(a) == "number" and type(b) == "number" then return a < b end
            return tostring(a) < tostring(b)
        end)
        local sources, supply = {}, {}
        local function add(fid, source, field)
            if fid == nil then return end
            local list = sources[fid]
            if not list then list = {}; sources[fid] = list end
            list[#list + 1] = { source = source, field = field, size = 0 }
        end
        for _, pid in ipairs(k) do
            local p = provinces[pid]
            local fid = p.occupiedBy or p.ownerId
            add(fid, p, "garrison")
            if fid ~= nil and not p.isOcean and not p.isWasteland then
                local ids = supply[fid]
                if not ids then ids = {}; supply[fid] = ids end
                ids[#ids + 1] = pid
            end
        end
    end))
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandlePerfIndex")
end

function HandlePerfIndex()
    frames = frames + 1
    if frames < WARMUP then return end
    if started then return end
    started = true
    breakdown()
    print("[PerfIndex] 完成（headless：渲染未测）")
    engine:Exit()
end
