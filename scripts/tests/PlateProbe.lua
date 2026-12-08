-- 区块大陆板块法对比探针：旧纯 fbm vs 新板块法
-- 输出 /tmp 下的省界图，直接看大陆分布是否改善
local M = { checks = 0, fails = 0 }

local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[PB] %s %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

local function renderProv(bIds, bLand, BW, BH, scale)
    local W, H = BW * scale, BH * scale
    local img = Image.new()
    img:SetSize(W, H, 4)
    math.randomseed(4242)
    local palette = {}
    for id = 1, 400 do
        palette[id] = 0xFF000000
            + math.random(60, 230) * 65536
            + math.random(60, 230) * 256
            + math.random(60, 230)
    end
    for y = 0, H - 1 do
        local by = y // scale
        for x = 0, W - 1 do
            local bx = x // scale
            local bi = by * BW + bx
            local px
            if not bLand[bi] then
                px = 0xFFD6B59C
            else
                local id = bIds[bi] or 0
                px = id > 0 and (palette[id] or 0xFFFFFFFF) or 0xFF8CB4D2
            end
            img:SetPixelInt(x, y, px)
        end
    end
    return img
end

local function countComponents(bLand, BW, BH)
    local comp, n = {}, 0
    local sizes = {}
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
        end
    end
    local maxSize, total = 0, 0
    for _, s in ipairs(sizes) do
        total = total + s
        if s > maxSize then maxSize = s end
    end
    return n, maxSize, total
end

local function runCase(W, H, disp, usePlates, plates, label, scale)
    local WG = require("systems.WorldGenLua")
    local t0 = os.clock()
    local bElev, _, bLand, BW, BH =
        WG.tileTerrain(W, H, 1234, {
            landRatio = 0.45, dispersion = disp, blockSize = 8,
            usePlates = usePlates, plates = plates,
        })
    local dt = (os.clock() - t0) * 1000
    check(label .. " 生成", bLand ~= nil, string.format("%.0fms", dt))

    local nComp, maxSize, total = countComponents(bLand, BW, BH)
    local landBlocks = 0
    for i = 0, BW * BH - 1 do if bLand[i] then landBlocks = landBlocks + 1 end end

    local target = math.max(8, math.min(400, math.floor(landBlocks / 220)))
    local bIds, n = WG.cutProvinces(bElev, bLand, nil, BW, BH, target, 91)
    check(label .. " 切省", n > 0, tostring(n))

    print(string.format("[PB] %s: 网格%dx%d 陆地%d块(%.1f%%) 大陆块%d 最大块%.0f%% 省%d 耗时%.0fms",
        label, BW, BH, landBlocks, landBlocks / (BW * BH) * 100,
        nComp, maxSize / math.max(landBlocks, 1) * 100, n, dt))

    local img = renderProv(bIds, bLand, BW, BH, scale or 2)
    saveImage(img, "/tmp/pb_" .. label .. ".png")
    return nComp, maxSize / math.max(landBlocks, 1) * 100
end

function Start()
    print("[PB] 板块法对比开始")
    local W, H = 1536, 1024

    runCase(W, H, 50, false, nil, "old_fbm", 2)
    runCase(W, H, 50, true,  6,   "plate6",  2)
    runCase(W, H, 50, true,  10,  "plate10", 2)
    runCase(W, H, 50, true,  16,  "plate16", 2)
    runCase(W, H, 50, true,  22,  "plate22", 2)

    print(string.format("[PB] 结果: %d 项, %d 失败", M.checks, M.fails))
    print(M.fails == 0 and "[PB] ALL PASS" or "[PB] HAS FAIL")
    engine:Exit()
end
