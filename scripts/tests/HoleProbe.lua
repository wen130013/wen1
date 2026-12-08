-- 采样分辨率对比：看清镂空是算法特征还是采样太粗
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

local function stat(elev, W, H, label)
    local land, holes = 0, 0
    -- 统计封闭水域（不与图边相连的水）
    local seen = {}
    local q = {}
    -- 从图边所有水格 flood fill，标记外部海
    for x = 0, W - 1 do
        local i = x
        if elev[i] < 0 and not seen[i] then seen[i] = 1; q[#q+1] = i end
        local j = (H - 1) * W + x
        if elev[j] < 0 and not seen[j] then seen[j] = 1; q[#q+1] = j end
    end
    for y = 0, H - 1 do
        local i = y * W
        if elev[i] < 0 and not seen[i] then seen[i] = 1; q[#q+1] = i end
        local j = y * W + W - 1
        if elev[j] < 0 and not seen[j] then seen[j] = 1; q[#q+1] = j end
    end
    local head = 1
    while head <= #q do
        local ci = q[head]; head = head + 1
        local y = ci // W
        local x = ci - y * W
        if x > 0 and elev[ci-1] < 0 and not seen[ci-1] then seen[ci-1] = 1; q[#q+1] = ci-1 end
        if x+1 < W and elev[ci+1] < 0 and not seen[ci+1] then seen[ci+1] = 1; q[#q+1] = ci+1 end
        if y > 0 and elev[ci-W] < 0 and not seen[ci-W] then seen[ci-W] = 1; q[#q+1] = ci-W end
        if y+1 < H and elev[ci+W] < 0 and not seen[ci+W] then seen[ci+W] = 1; q[#q+1] = ci+W end
    end
    for i = 0, W * H - 1 do
        if elev[i] >= 0 then land = land + 1
        elseif not seen[i] then holes = holes + 1 end
    end
    print(string.format("[HOLE] %s: %dx%d 陆地 %.1f%% 封闭水域 %.2f%%",
        label, W, H, land / (W*H) * 100, holes / (W*H) * 100))
end

local body

function Start()
    local co = coroutine.create(body)
    while true do
        local ok, err = coroutine.resume(co)
        if not ok then print("[HOLE] ERROR: " .. tostring(err)); break end
        if coroutine.status(co) == "dead" then break end
    end
end

function body()
    local Carto = require("systems.CartoPort")
    print("[HOLE] 采样分辨率对比开始")

    -- 三档采样：粗 / 中 / 细
    for _, cfg in ipairs({
        { W = 256,  H = 192,  name = "sample_256" },
        { W = 512,  H = 384,  name = "sample_512" },
        { W = 1024, H = 768,  name = "sample_1024" },
    }) do
        local t0 = os.clock()
        local elev = Carto.buildTerrain(cfg.W, cfg.H, 6301, {
            landRatio = 0.42, plates = 13, coastRoughness = 0.55,
        })
        local dt = (os.clock() - t0) * 1000
        stat(elev, cfg.W, cfg.H, cfg.name .. string.format(" (%.0fms)", dt))
        render(elev, cfg.W, cfg.H, "/tmp/hole_" .. cfg.name .. ".png")
    end

    print("[HOLE] 完成")
    engine:Exit()
end
