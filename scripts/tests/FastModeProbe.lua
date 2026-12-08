-- fast 模式前后对比：耗时 + 形状保真度
local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

local function render(elev, W, H, path)
    local img = Image.new()
    img:SetSize(W, H, 4)
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local e = elev[base + x]
            local r, g, b
            if e < 0 then
                local d = math.min(1, (-e) / 3)
                r = math.floor(48 - d * 22)
                g = math.floor(74 - d * 28)
                b = math.floor(110 - d * 32)
            else
                local t = math.min(1, e / 2)
                r = math.floor(196 - t * 30)
                g = math.floor(205 - t * 25)
                b = math.floor(178 - t * 20)
            end
            img:SetPixelInt(x, y, 0xFF000000 + b * 65536 + g * 256 + r)
        end
        if y % 128 == 0 then coroutine.yield() end
    end
    saveImage(img, path)
end

local function landStats(elev, W, H)
    local land = 0
    local mask = {}
    for i = 0, W * H - 1 do
        if elev[i] > 0 then land = land + 1; mask[i] = true end
    end
    return land / (W * H) * 100, mask
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[FAST] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local Carto = require("systems.CartoPort")
    local W, H = 1024, 768
    print("[FAST] 1024x768 对比开始")

    -- A. 原版（全精度）
    local t0 = os.clock()
    local elevA = Carto.buildTerrain(W, H, 6301, {
        landRatio = 0.42, plates = 13, coastRoughness = 0.55,
    })
    local dtA = (os.clock() - t0) * 1000
    local pctA, maskA = landStats(elevA, W, H)
    print(string.format("[FAST] A 原版   %.0f ms  陆地 %.2f%%", dtA, pctA))
    render(elevA, W, H, "/tmp/fast_A.png")

    -- B. fast 模式
    t0 = os.clock()
    local elevB = Carto.buildTerrain(W, H, 6301, {
        landRatio = 0.42, plates = 13, coastRoughness = 0.55, fast = true,
    })
    local dtB = (os.clock() - t0) * 1000
    local pctB, maskB = landStats(elevB, W, H)
    print(string.format("[FAST] B fast   %.0f ms  陆地 %.2f%%  提速 %.1fx", dtB, pctB, dtA / math.max(dtB, 1)))
    render(elevB, W, H, "/tmp/fast_B.png")

    -- 形状差异：多少像素的海陆判定不同
    local diff = 0
    for i = 0, W * H - 1 do
        local a = maskA[i] and 1 or 0
        local b = maskB[i] and 1 or 0
        if a ~= b then diff = diff + 1 end
    end
    print(string.format("[FAST] 海陆判定差异 %.2f%%（%d / %d 像素）",
        diff / (W * H) * 100, diff, W * H))

    engine:Exit()
end
