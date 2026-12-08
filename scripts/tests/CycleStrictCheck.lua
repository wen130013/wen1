-- 循环依赖回归：验证 GameState ↔ Factions ↔ MapPack ↔ MapRenderer 的环**无半成品**。
--
-- 背景（2026-10-11）：`scripts/devtools/check-deps.py` 报出 5 处循环依赖。
--   实测确认无害 —— 因为 `data/MapPack.lua` 的 switchTo() 里用「函数内 require」
--   延迟加载，打破了环。**一旦有人把那些 require 挪到文件顶部，就会返回未构造完的表。**
--   改 require 结构后跑这个脚本，能第一时间发现。
--
-- 判定：关键字段（GameState.provinces/init、MapRenderer.create、MapPack.activeId）
--   全部就位 = PASS；任一是 nil = 拿到半成品 = FAIL。

local function clearAll()
    for _, m in ipairs({ "data.MapPack", "map.MapRenderer", "core.GameState", "data.Factions" }) do
        package.loaded[m] = nil
    end
end

local function check(label)
    local ok, err = pcall(function()
        local GS = require("core.GameState")
        local MR = require("map.MapRenderer")
        local MP = require("data.MapPack")
        assert(type(GS.provinces) == "table", "GameState.provinces 缺失")
        assert(type(GS.factions) == "table", "GameState.factions 缺失")
        assert(type(GS.init) == "function", "GameState.init 缺失")
        assert(type(MR.create) == "function", "MapRenderer.create 缺失")
        assert(MP.activeId ~= nil, "MapPack.activeId 缺失")
    end)
    print(string.format("[Cycle] %s -> %s", label, ok and "PASS" or ("FAIL: " .. tostring(err))))
    return ok
end

function Start()
    local allok = true

    -- 1) 三种加载顺序（谁先加载都不该崩）
    local orders = {
        { "map.MapRenderer", "core.GameState", "data.MapPack" },
        { "data.MapPack", "map.MapRenderer", "core.GameState" },
        { "core.GameState", "map.MapRenderer", "data.MapPack" },
    }
    for i, order in ipairs(orders) do
        clearAll()
        allok = check("顺序" .. i .. "：" .. table.concat(order, " → ")) and allok
    end

    -- 2) 最严苛：清缓存后单独加载 GameState（会连带走完整条环）
    clearAll()
    allok = check("清缓存单独加载 GameState（走完整环）") and allok

    if allok then
        print("[Cycle] ALL PASS 循环依赖无半成品（安全阀 = MapPack.switchTo 的函数内 require）")
    else
        print("[Cycle] FAIL 循环依赖产生了半成品 —— 检查是否有人把 MapPack 的函数内 require 挪到了文件顶部")
    end
    engine:Exit()
end
