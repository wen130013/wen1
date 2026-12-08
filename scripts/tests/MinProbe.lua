-- 最小探针：逐步定位卡在哪
local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[MIN] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    print("[MIN] 1 开始")
    local Carto = require("systems.CartoPort")
    print("[MIN] 2 CartoPort 已加载")

    local t0 = os.clock()
    local elev = Carto.buildTerrain(128, 128, 1111, {
        plates = 10, landRatio = 0.45, coastRoughness = 0.55,
        mountains = 1, fast = true,
    })
    print(string.format("[MIN] 3 制图师完成 %.0fms", (os.clock() - t0) * 1000))

    local land, cnt = {}, 0
    for i = 0, 128 * 128 - 1 do
        land[i] = (elev[i] or 0) > 0
        if land[i] then cnt = cnt + 1 end
    end
    print(string.format("[MIN] 4 陆地 %.1f%%", cnt / (128 * 128) * 100))

    local WS = require("systems.WatershedProvince")
    print("[MIN] 5 分水岭已加载")

    t0 = os.clock()
    local labels, outLand, nprov = WS.generate(128, 128, 1111, {
        targetProvinces = 40,
        land = land,
        elev = elev,
    })
    print(string.format("[MIN] 6 切省完成 %.0fms → %d 省", (os.clock() - t0) * 1000, nprov))

    engine:Exit()
end
