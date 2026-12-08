-- 区块大陆接入 CartoPort 后的端到端验证
local M = { checks = 0, fails = 0 }
local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[E2E] %s %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

-- 用块级数据渲染（省界着色）
local function renderBlocks(bIds, bLand, BW, BH, scale, path)
    local W, H = BW * scale, BH * scale
    local img = Image.new()
    img:SetSize(W, H, 4)
    math.randomseed(20261126)
    local pal = {}
    for id = 1, 400 do
        pal[id] = 0xFF000000
            + math.random(70, 220) * 65536
            + math.random(70, 220) * 256
            + math.random(70, 220)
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

local function countComps(bLand, BW, BH)
    local comp, n, sizes = {}, 0, {}
    for i = 0, BW * BH - 1 do
        if bLand[i] and not comp[i] then
            n = n + 1
            local q, head, size = { i }, 1, 0
            comp[i] = n
            while head <= #q do
                local ci = q[head]; head = head + 1
                size = size + 1
                local cy = ci // BW
                local cx = ci - cy * BW
                if cx > 0 then local m = ci - 1; if bLand[m] and not comp[m] then comp[m] = n; q[#q+1] = m end end
                if cx + 1 < BW then local m = ci + 1; if bLand[m] and not comp[m] then comp[m] = n; q[#q+1] = m end end
                if cy > 0 then local m = ci - BW; if bLand[m] and not comp[m] then comp[m] = n; q[#q+1] = m end end
                if cy + 1 < BH then local m = ci + BW; if bLand[m] and not comp[m] then comp[m] = n; q[#q+1] = m end end
            end
            sizes[n] = size
            if n % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
        end
    end
    local mx = 0
    for _, v in ipairs(sizes) do if v > mx then mx = v end end
    return n, mx
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[E2E] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local WG = require("systems.WorldGenLua")
    print("[E2E] 区块大陆 + CartoPort 端到端测试")

    -- 中等尺寸：1024x768 → 块网格 128x96
    local W, H = 1024, 768
    local t0 = os.clock()
    local bElev, _, bLand, BW, BH, BLOCK =
        WG.tileTerrain(W, H, 6301, { landRatio = 0.42, dispersion = 50, blockSize = 8 })
    local dt = (os.clock() - t0) * 1000
    check("生成", bLand ~= nil, string.format("%.0fms", dt))

    local landCnt = 0
    for i = 0, BW * BH - 1 do if bLand[i] then landCnt = landCnt + 1 end end
    local pct = landCnt / (BW * BH) * 100
    check("陆地占比合理", pct > 20 and pct < 70, string.format("%.1f%%", pct))

    local n, mx = countComps(bLand, BW, BH)
    check("大陆块数合理", n >= 1 and n <= 40, string.format("%d 块", n))
    print(string.format("[E2E] 网格 %dx%d  陆地 %d 块 (%.1f%%)  大陆 %d 块  最大块 %.0f%%",
        BW, BH, landCnt, pct, n, mx / math.max(landCnt, 1) * 100))

    -- 切省
    local target = math.max(8, math.min(400, math.floor(landCnt / 220)))
    local t1 = os.clock()
    local bIds, nProv = WG.cutProvinces(bElev, bLand, nil, BW, BH, target, 91)
    check("切省", nProv > 0, string.format("%d 省 %.0fms", nProv, (os.clock() - t1) * 1000))

    -- 覆盖率
    local covered = 0
    for i = 0, BW * BH - 1 do
        if bLand[i] and (bIds[i] or 0) > 0 then covered = covered + 1 end
    end
    check("陆地全覆盖", covered == landCnt, string.format("%d/%d", covered, landCnt))

    renderBlocks(bIds, bLand, BW, BH, 4, "/tmp/e2e_block.png")
    print("[E2E] 已输出 /tmp/e2e_block.png")
    print(string.format("[E2E] 结果: %d 项, %d 失败", M.checks, M.fails))
    engine:Exit()
end
