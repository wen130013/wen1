-- CartoPort（Lua 移植版）验证：与 TS 版逐像素对比
local Carto = require("systems.CartoPort")

local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

local function render(elev, W, H, sea, path)
    local img = Image.new()
    img:SetSize(W, H, 4)
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local e = elev[base + x]
            local r, g, b
            -- elev 已经是 raw - sea，所以判据是 0，不是 sea
            if e < 0 then
                local d = math.min(1, (-e) / 3)
                r = math.floor(48 - d * 22)
                g = math.floor(74 - d * 28)
                bb = math.floor(110 - d * 32)
            else
                local t = math.min(1, e / 2)
                r = math.floor(196 - t * 30)
                g = math.floor(205 - t * 25)
                bb = math.floor(178 - t * 20)
            end
            -- packed 是 0xAABBGGRR
            img:SetPixelInt(x, y, 0xFF000000 + bb * 65536 + g * 256 + r)
        end
        if y % 128 == 0 then
            coroutine.yield()
        end
    end
    saveImage(img, path)
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[CP] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local W, H = 1200, 750
    print("[CP] 开始 Lua 移植版测试")

    local t0 = os.clock()
    local elev, sea, landMask = Carto.buildTerrain(W, H, 'aurelia', {
        plates = 8, landRatio = 0.40, coastRoughness = 0.95,
    })
    local dt = (os.clock() - t0) * 1000
    print(string.format("[CP] buildTerrain %.0f ms", dt))

    -- 统计陆地比例
    local land = 0
    for i = 0, W * H - 1 do if elev[i] > 0 then land = land + 1 end end
    print(string.format("[CP] 陆地比例 %.1f%% (sea=%.4f)", land / (W * H) * 100, sea))

    -- 连通块统计
    local comp, n = {}, 0
    local sizes = {}
    for i = 0, W * H - 1 do
        if elev[i] > 0 and not comp[i] then
            n = n + 1
            local q, head, size = { i }, 1, 0
            comp[i] = n
            while head <= #q do
                local ci = q[head]; head = head + 1
                size = size + 1
                local cy = ci // W
                local cx = ci - cy * W
                if cx > 0 and elev[ci - 1] > 0 and not comp[ci - 1] then comp[ci - 1] = n; q[#q+1] = ci - 1 end
                if cx + 1 < W and elev[ci + 1] > 0 and not comp[ci + 1] then comp[ci + 1] = n; q[#q+1] = ci + 1 end
                if cy > 0 and elev[ci - W] > 0 and not comp[ci - W] then comp[ci - W] = n; q[#q+1] = ci - W end
                if cy + 1 < H and elev[ci + W] > 0 and not comp[ci + W] then comp[ci + W] = n; q[#q+1] = ci + W end
            end
            sizes[n] = size
        end
    end
    table.sort(sizes, function(a, b) return a > b end)
    print(string.format("[CP] 陆地连通块 %d 个，最大块 %.0f 像素", n, sizes[1] or 0))

    render(elev, W, H, sea, "/tmp/carto_lua.png")
    print("[CP] 已输出 /tmp/carto_lua.png")
    engine:Exit()
end
