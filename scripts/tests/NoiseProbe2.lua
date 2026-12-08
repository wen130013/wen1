-- 直接测 WatershedProvince 的噪声造陆，检查群岛模板是否真的碎
local M = {}

local SEA_PX  = 0xFFD4B79C
local LAND_PX = 0xFFCECCCB

local function savePNG(land, W, H, scale, path)
    local img = Image.new()
    img:SetSize(W * scale, H * scale, 4)
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local v = land[y * W + x] and LAND_PX or SEA_PX
            for sy = 0, scale - 1 do
                for sx = 0, scale - 1 do
                    img:SetPixelInt(x * scale + sx, y * scale + sy, v)
                end
            end
        end
        if y % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    img:SavePNG(path)
end

local function stats(land, W, H)
    local seen, sizes, total = {}, {}, 0
    for i = 0, W * H - 1 do if land[i] then total = total + 1 end end
    for i = 0, W * H - 1 do
        if land[i] and not seen[i] then
            local stack, n = { i }, 0
            seen[i] = true
            local head = 1
            while head <= #stack do
                local c = stack[head]; head = head + 1
                n = n + 1
                local y, x = c // W, c % W
                if x > 0 and land[c-1] and not seen[c-1] then seen[c-1]=true; stack[#stack+1]=c-1 end
                if x+1 < W and land[c+1] and not seen[c+1] then seen[c+1]=true; stack[#stack+1]=c+1 end
                if y > 0 and land[c-W] and not seen[c-W] then seen[c-W]=true; stack[#stack+1]=c-W end
                if y+1 < H and land[c+W] and not seen[c+W] then seen[c+W]=true; stack[#stack+1]=c+W end
            end
            sizes[#sizes+1] = n
        end
    end
    table.sort(sizes, function(a,b) return a > b end)
    return sizes, total
end

function Start()
    print("================ NoiseProbe ================")
    local WS = require("systems.WatershedProvince")
    local S = 192
    local seed = 7118

    local cases = {
        { name = "群岛(模板默认)", tpl = "archipelago", mn = nil, dn = nil, en = nil, lr = 0.40 },
        { name = "群岛+主噪声0",   tpl = "archipelago", mn = 0, dn = 1, en = 0, lr = 0.40 },
        { name = "大陆(模板默认)", tpl = "continent",   mn = nil, dn = nil, en = nil, lr = 0.36 },
    }

    for idx, c in ipairs(cases) do
        local labels, land = WS.generate(S, S, seed, {
            targetProvinces = 60, landRatio = c.lr,
            template = c.tpl, mainNoise = c.mn, detailNoise = c.dn, extraNoise = c.en,
            landOnly = true,
        })
        local sizes, total = stats(land, S, S)
        local pct = {}
        for i = 1, math.min(6, #sizes) do
            pct[#pct+1] = string.format("%.1f%%", sizes[i]/total*100)
        end
        print(string.format("%-14s 陆地%.1f%% 块数%d [%s]",
            c.name, total/(S*S)*100, #sizes, table.concat(pct, "/")))
        savePNG(land, S, S, 4, string.format("/workspace/_q1/noise_%d.png", idx))
    end
    print("================ END ================")
    engine:Exit()
end

return M
