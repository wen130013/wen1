-- 分水岭陆地形状检查：输出 PNG 便于肉眼对比
local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[LAND] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local WS = require("systems.WatershedProvince")

    for _, cfg in ipairs({
        { seed = 20241128, label = "main_5",  main = 5,  detail = 3, extra = 2 },
        { seed = 20241128, label = "main_15", main = 15, detail = 5, extra = 3 },
        { seed = 20241128, label = "main_28", main = 28, detail = 8, extra = 6 },
    }) do
        local W, H = 512, 512
        local labels, land, nprov = WS.generate(W, H, cfg.seed, {
            targetProvinces = 60,
            landRatio = 0.45,
            mainNoise = cfg.main,
            detailNoise = cfg.detail,
            extraNoise = cfg.extra,
        })

        -- 统计
        local landCnt = 0
        for i = 0, W * H - 1 do if land[i] then landCnt = landCnt + 1 end end

        -- 陆地包围盒
        local minX, maxX, minY, maxY = W, 0, H, 0
        for y = 0, H - 1 do
            for x = 0, W - 1 do
                if land[y * W + x] then
                    if x < minX then minX = x end
                    if x > maxX then maxX = x end
                    if y < minY then minY = y end
                    if y > maxY then maxY = y end
                end
            end
        end
        print(string.format("[LAND] %s: 陆地 %.1f%%  包围盒 %dx%d (图 %dx%d)  省 %d",
            cfg.label, landCnt / (W * H) * 100, maxX - minX + 1, maxY - minY + 1, W, H, nprov))

        -- 画陆地掩膜（白=陆，黑=海）
        local maskImg = Image.new()
        maskImg:SetSize(W, H, 4)
        for y = 0, H - 1 do
            for x = 0, W - 1 do
                maskImg:SetPixelInt(x, y, land[y * W + x] and 0xFFFFFFFF or 0xFF000000)
            end
        end
        saveImage(maskImg, "/tmp/land_" .. cfg.label .. ".png")

        -- 画省份
        local provImg = Image.new()
        provImg:SetSize(W, H, 4)
        math.randomseed(99)
        local pal = {}
        for id = 1, nprov do
            pal[id] = 0xFF000000
                + math.random(90, 230) * 65536
                + math.random(90, 230) * 256
                + math.random(90, 230)
        end
        for y = 0, H - 1 do
            for x = 0, W - 1 do
                local i = y * W + x
                local id = labels[i]
                local c
                if land[i] and id > 0 then
                    c = pal[id]
                else
                    c = 0xFFD6B59C   -- 海
                end
                provImg:SetPixelInt(x, y, c)
            end
        end
        saveImage(provImg, "/tmp/prov_" .. cfg.label .. ".png")
    end

    print("[LAND] 已输出 /tmp/land_*.png 和 /tmp/prov_*.png")
    engine:Exit()
end
