-- 分水岭 Lua 版性能测试
local M = { checks = 0, fails = 0 }
local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[WST] %s %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[WST] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local WS = require("systems.WatershedProvince")
    print("[WST] 分水岭 Lua 版测试")

    -- 256 先试
    for _, cfg in ipairs({
        { W = 256, H = 256, N = 30 },
        { W = 512, H = 512, N = 60 },
    }) do
        local t0 = os.clock()
        local labels, land, nprov = WS.generate(cfg.W, cfg.H, 20241128, {
            targetProvinces = cfg.N,
            landRatio = 0.45,
        })
        local dt = (os.clock() - t0) * 1000

        local landCnt = 0
        for i = 0, cfg.W * cfg.H - 1 do if land[i] then landCnt = landCnt + 1 end end

        -- 省份面积统计
        local cnt = {}
        for i = 0, cfg.W * cfg.H - 1 do
            local id = labels[i]
            if id > 0 then cnt[id] = (cnt[id] or 0) + 1 end
        end
        local mn, mx, sum, k = 1e9, 0, 0, 0
        for _, c in pairs(cnt) do
            if c < mn then mn = c end
            if c > mx then mx = c end
            sum = sum + c
            k = k + 1
        end

        print(string.format("[WST] %dx%d: %d 省  陆地%.1f%%  面积 %d~%d  耗时 %.0fms",
            cfg.W, cfg.H, nprov, landCnt / (cfg.W * cfg.H) * 100, mn, mx, dt))
        check(string.format("%dx%d 切出省份", cfg.W, cfg.H), nprov >= cfg.N * 0.5)
        check(string.format("%dx%d 耗时<30s", cfg.W, cfg.H), dt < 30000,
            string.format("%.0fms", dt))
    end

    print(string.format("[WST] 结果: %d 项, %d 失败", M.checks, M.fails))
    engine:Exit()
end
