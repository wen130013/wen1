-- 生成「游戏里实际效果」的对比图
-- 走 tileTerrain(useWatershed) 真实路径，用游戏的配色渲染
local function saveImage(img, path)
    return pcall(function() img:SavePNG(path) end)
end

-- 游戏配色：海 = 0xFFD6B59C (packed BGR: 156,181,214)
-- 陆地 = 0xFF64A05E (94,160,100)
local SEA  = 0xFFD6B59C
local LAND = 0xFF64A05E

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[CUR] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local WG = require("systems.WorldGenLua")

    local cases = {
        { label = "s1", tpl = "continent", seed = 1111 },
        { label = "s2", tpl = "continent", seed = 2222 },
        { label = "s3", tpl = "continent", seed = 3333 },
        { label = "s4", tpl = "continent", seed = 4444 },
        { label = "s5", tpl = "continent", seed = 5555 },
    }

    for _, c in ipairs(cases) do
        local PW, PH = 1024, 1024     -- 像素尺寸
        local bElev, _, bLand, BW, BH, BLOCK =
            WG.tileTerrain(PW, PH, c.seed or 20241128, {
                landRatio = 0.45,
                blockSize = 8,
                useWatershed = true,
                targetProvinces = 60,
                mapTemplate = c.tpl,
            })

        -- 按游戏的方式渲染：海/陆双色（这是玩家看到的）
        local img = Image.new()
        img:SetSize(BW, BH, 4)
        for by = 0, BH - 1 do
            for bx = 0, BW - 1 do
                img:SetPixelInt(bx, by, bLand[by * BW + bx] and LAND or SEA)
            end
        end
        saveImage(img, "/tmp/cur_land_" .. c.label .. ".png")

        local landCnt = 0
        for i = 0, BW * BH - 1 do if bLand[i] then landCnt = landCnt + 1 end end
        print(string.format("[CUR] %s: 陆地 %.1f%%  网格 %dx%d", c.label,
            landCnt / (BW * BH) * 100, BW, BH))
    end

    print("[CUR] 已输出 /tmp/cur_land_*.png")
    engine:Exit()
end
