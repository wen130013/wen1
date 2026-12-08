-- 区块大陆 + 分水岭：端到端验证
local M = { checks = 0, fails = 0 }
local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[E2EW] %s %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

local function renderBlocks(bIds, bLand, BW, BH, scale, path)
    local W, H = BW * scale, BH * scale
    local img = Image.new()
    img:SetSize(W, H, 4)
    math.randomseed(20261128)
    local pal = {}
    for id = 1, 500 do
        pal[id] = 0xFF000000
            + math.random(70, 225) * 65536
            + math.random(70, 225) * 256
            + math.random(70, 225)
    end
    for y = 0, H - 1 do
        local by = y // scale
        local base = by * BW
        for x = 0, W - 1 do
            local bx = x // scale
            local bi = base + bx
            local px
            if bLand[bi] then
                local id = bIds and bIds[bi] or 0
                px = id > 0 and (pal[id] or 0xFFFFFFFF) or 0xFFD2C48C
            else
                px = 0xFFD6B59C
            end
            img:SetPixelInt(x, y, px)
        end
        if y % 128 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    saveImage(img, path)
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[E2EW] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local WG = require("systems.WorldGenLua")
    print("[E2EW] 区块大陆 + 分水岭 端到端")

    local W, H = 2048, 2048
    local t0 = os.clock()
    local bElev, _, bLand, BW, BH, BLOCK, bIds =
        WG.tileTerrain(W, H, 424242, {
            landRatio = 0.45,
            blockSize = 8,
            useWatershed = true,
            targetProvinces = 60,
        })
    local dt = (os.clock() - t0) * 1000
    check("tileTerrain 产出", bLand ~= nil and bIds ~= nil, string.format("%.0fms", dt))

    if not bIds then
        print("[E2EW] 分水岭没产出 ids，测试中止")
        engine:Exit()
        return
    end

    local landCnt, provCnt = 0, 0
    local seen = {}
    for i = 0, BW * BH - 1 do
        if bLand[i] then landCnt = landCnt + 1 end
        local id = bIds[i]
        if id > 0 and not seen[id] then
            seen[id] = true
            provCnt = provCnt + 1
        end
    end
    local pct = landCnt / (BW * BH) * 100
    print(string.format("[E2EW] 网格 %dx%d  陆地 %d (%.1f%%)  省 %d",
        BW, BH, landCnt, pct, provCnt))
    check("陆地占比合理", pct > 25 and pct < 70, string.format("%.1f%%", pct))
    check("省份数合理", provCnt >= 20, tostring(provCnt))

    -- 覆盖：所有陆地都该有省
    local covered = 0
    for i = 0, BW * BH - 1 do
        if bLand[i] and (bIds[i] or 0) > 0 then covered = covered + 1 end
    end
    check("陆地全覆盖", covered == landCnt, string.format("%d/%d", covered, landCnt))

    renderBlocks(bIds, bLand, BW, BH, 4, "/tmp/e2e_ws.png")
    print("[E2EW] 已输出 /tmp/e2e_ws.png")
    print(string.format("[E2EW] 结果: %d 项, %d 失败", M.checks, M.fails))
    engine:Exit()
end
