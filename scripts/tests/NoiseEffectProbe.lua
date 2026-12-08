-- 最小验证：噪声强度对切省结果的影响
local WG = require("systems.WorldGenLua")

local function run(label, opts)
    local W, H = 128, 96
    -- 造一个 60% 陆地的块网格（全陆，简单）
    local land, elev = {}, {}
    math.randomseed(42)
    for i = 0, W * H - 1 do
        land[i] = true
        elev[i] = 0.5
    end
    local ids, n = WG.cutProvinces(elev, land, nil, W, H, 20, 91, opts)
    -- 统计每个省的面积
    local cnt = {}
    for i = 0, W * H - 1 do
        local id = ids[i]
        if id > 0 then cnt[id] = (cnt[id] or 0) + 1 end
    end
    local mn, mx = 1e9, 0
    for _, c in pairs(cnt) do
        if c < mn then mn = c end
        if c > mx then mx = c end
    end
    print(string.format("[DBG] %s: %d 省，面积 %d~%d（比值 %.1f）", label, n, mn, mx, mx / math.max(mn, 1)))
    -- 输出一张 ASCII 缩略图帮助判断形状
    local stepX, stepY = 4, 3
    for y = 0, H - 1, stepY do
        local row = {}
        for x = 0, W - 1, stepX do
            local id = ids[y * W + x]
            row[#row + 1] = string.format("%X", id % 16)
        end
        print("  " .. table.concat(row))
    end
    return ids
end

function Start()
    print("[DBG] 噪声强度对比测试")
    run("A 无噪声", { cutRelief = false })
    run("B 噪声默认(0.25~3.2)", {})
    run("C 噪声倍率x3", { reliefCells = 6, reliefCells2 = 16 })
    engine:Exit()
end
