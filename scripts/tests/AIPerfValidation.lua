-- AI 性能测试（真实开局）：量真实对局里每月 tick 的耗时。
-- 走真实入口，游戏已注入全部系统依赖。
-- 关注：真实规模（24 国）下每月耗时多少；国家被灭后是否变快。
local GameState = require("core.GameState")
local TimeSystem = require("core.TimeSystem")
require("main")
local gameStart = Start

local frames, done = 0, false
local samples = {}

function Start()
    gameStart()
    SubscribeToEvent("Update", "H")
end

function H()
    frames = frames + 1
    if done then return end
    -- 等开局稳定
    if frames < 60 then return end
    done = true

    local nFactions = 0
    for _, f in pairs(GameState.factions or {}) do
        if f.alive ~= false then nFactions = nFactions + 1 end
    end
    local nProv = 0
    for _ in pairs(GameState.provinces or {}) do nProv = nProv + 1 end

    -- 量 20 个月 tick 的真实耗时
    local N = 20
    local MonthlyTick = require("systems/MonthlyTick")
    local t0 = os.clock()
    for i = 1, N do
        -- ⚠️ 必须传真实时间状态：月结里 Family.month(t) 要读 t.year/t.month
        MonthlyTick.onNewMonth(TimeSystem.getState())
    end
    local dt = (os.clock() - t0) * 1000

    print(string.format("[AIPerf] 真实对局：存活国家 %d，省份 %d", nFactions, nProv))
    print(string.format("[AIPerf] %d 次月度 tick 共 %.1f ms，单月 %.2f ms", N, dt, dt / N))
    print(string.format("[AIPerf] 换算：每秒 60 帧的预算 = 16.67 ms/帧；单月 %.2f ms 占 %.2f%%",
        dt / N, (dt / N) / 16.67 * 100))
    print("[AIPerf] 完成")
    engine:Exit()
end
