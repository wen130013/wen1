-- PureWatershedProbe：完全用分水岭造陆 + 切省（不用制图师）
--   用户要求：陆地显示为纯色（海/陆两色），高程只在内部用于切省
local M = {}

local SEA_PX  = 0xFFD4B79C   -- 156,183,212
local LAND_PX = 0xFFCECCCB   -- 206,204,199
local BORDER  = 0xFF24241E   -- 30,30,36

local function savePNG(land, labels, W, H, scale, path)
    local img = Image.new()
    img:SetSize(W * scale, H * scale, 4)
    -- 预计算基础色
    local base = {}
    for i = 0, W * H - 1 do
        if not land[i] then base[i] = SEA_PX
        else base[i] = LAND_PX end
    end
    -- 省界：4 邻域省号不同
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            local v = base[i]
            if land[i] and labels then
                local id = labels[i] or 0
                local edge = false
                local j
                if x > 0 then
                    j = i - 1
                    if land[j] and (labels[j] or 0) ~= id then edge = true end
                end
                if not edge and x + 1 < W then
                    j = i + 1
                    if land[j] and (labels[j] or 0) ~= id then edge = true end
                end
                if not edge and y > 0 then
                    j = i - W
                    if land[j] and (labels[j] or 0) ~= id then edge = true end
                end
                if not edge and y + 1 < H then
                    j = i + W
                    if land[j] and (labels[j] or 0) ~= id then edge = true end
                end
                if edge then v = BORDER end
            end
            for sy = 0, scale - 1 do
                for sx = 0, scale - 1 do
                    img:SetPixelInt(x * scale + sx, y * scale + sy, v)
                end
            end
        end
        if y % 32 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end
    img:SavePNG(path)
    print("[PWS] 写出 " .. path)
end

--- 形状质量：细格占比（2x2 不完整的格子）
local function analyzeShape(labels, W, H, n)
    local cnt, thin = {}, {}
    for i = 1, n do cnt[i] = 0; thin[i] = 0 end
    local in2x2 = {}
    for y = 0, H - 2 do
        for x = 0, W - 2 do
            local a = labels[y*W + x]
            if a > 0 and labels[y*W + x + 1] == a
                and labels[(y+1)*W + x] == a and labels[(y+1)*W + x + 1] == a then
                in2x2[y*W + x] = true
                in2x2[y*W + x + 1] = true
                in2x2[(y+1)*W + x] = true
                in2x2[(y+1)*W + x + 1] = true
            end
        end
    end
    for i = 0, W * H - 1 do
        local id = labels[i]
        if id > 0 then
            cnt[id] = cnt[id] + 1
            if not in2x2[i] then thin[id] = thin[id] + 1 end
        end
    end
    local bad, list = 0, {}
    for id = 1, n do
        if cnt[id] > 0 then
            local ratio = thin[id] / cnt[id]
            if ratio > 0.15 then
                bad = bad + 1
                list[#list + 1] = string.format("省%d 面积%d 细格%d (%.0f%%)",
                    id, cnt[id], thin[id], ratio * 100)
            end
        end
    end
    table.sort(list)
    for k = 1, math.min(6, #list) do print("[PWS]   ⚠ " .. list[k]) end
    return bad, n
end

local function countBlocks(land, W, H, minPct)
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
            if n >= total * minPct then sizes[#sizes+1] = n end
        end
    end
    table.sort(sizes, function(a,b) return a > b end)
    return sizes, total
end

function Start()
    print("================ PureWatershedProbe ================")
    local WS = require("systems.WatershedProvince")

    -- 用真实区块大陆的采样分辨率
    local S = 192
    local seed = 9007
    local templates = { "continent", "archipelago" }

    for _, tpl in ipairs(templates) do
        print(string.format("---- 模板=%s ----", tpl))
        local tAll = os.clock()
        -- 🔴 关键：不传 land / elev → 分水岭自己用噪声造陆
        --         不传 landOnly  → 顺手切省
        local ok, labels, land, nprov = pcall(function()
            return WS.generate(S, S, seed, {
                targetProvinces = 60,
                landRatio = 0.36,
                template = tpl,
                buckets = 1024,
            })
        end)

        if not ok then
            print("[PWS] ❌ 报错: " .. tostring(labels))
        else
            print(string.format("[PWS] ✅ %d 省，%.0f ms", nprov or 0,
                (os.clock() - tAll) * 1000))

            local landTotal, noProv = 0, 0
            for i = 0, S * S - 1 do
                if land[i] then
                    landTotal = landTotal + 1
                    if (labels[i] or 0) == 0 then noProv = noProv + 1 end
                end
            end
            print(string.format("[PWS] 陆地 %d 格（%.1f%%），无省 %d（%.2f%%）",
                landTotal, landTotal/(S*S)*100, noProv,
                noProv / math.max(1, landTotal) * 100))

            local bad, total = analyzeShape(labels, S, S, nprov)
            print(string.format("[PWS] 细长省：%d / %d", bad, total))

            local sizes = countBlocks(land, S, S, 0.02)
            print(string.format("[PWS] 大块 %d（最大 %.0f%%）",
                #sizes, sizes[1] and (sizes[1]/landTotal*100) or 0))

            savePNG(land, labels, S, S, 4,
                string.format("/workspace/_q1/cut/pure_%s.png", tpl))
        end
    end

    print("================ END ================")
    engine:Exit()
end

return M
