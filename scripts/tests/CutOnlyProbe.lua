-- CutOnlyProbe：单独测 WatershedProvince._cutOnly 能否直接使用
--   背景：landOnly=true 让它从未被执行过（300+ 行死代码），先验证可用性。
--   输出：/workspace/_q1/cut/*.png + 统计数据
local M = {}

local SEA_PX   = 0xFFD4B79C   -- 156,183,212
local UNOWNED  = 0xFFCECCCB   -- 206,204,199
local WASTE    = 0xFF9EC4D2   -- 210,196,158
local BORDER   = 0xFF24241E   -- 30,30,36
local LAND_RAW = 0xFF64A05E   -- 94,160,100 草绿（原陆地色）

--- 渲染：land + labels → PNG
local function savePNG(land, labels, W, H, scale, path, showBorders)
    local img = Image.new()
    img:SetSize(W * scale, H * scale, 4)
    local base = {}
    for i = 0, W * H - 1 do
        if not land[i] then base[i] = SEA_PX
        elseif labels and (labels[i] or 0) > 0 then base[i] = UNOWNED
        else base[i] = WASTE end
    end
    -- 省界：4 邻域省号不同就画
    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local i = y * W + x
            local v = base[i]
            if showBorders and land[i] then
                local id = labels and (labels[i] or 0) or 0
                local edge = false
                if x > 0 then
                    local j = i - 1
                    if land[j] and (labels and (labels[j] or 0) or 0) ~= id then edge = true end
                end
                if not edge and x + 1 < W then
                    local j = i + 1
                    if land[j] and (labels and (labels[j] or 0) or 0) ~= id then edge = true end
                end
                if not edge and y > 0 then
                    local j = i - W
                    if land[j] and (labels and (labels[j] or 0) or 0) ~= id then edge = true end
                end
                if not edge and y + 1 < H then
                    local j = i + W
                    if land[j] and (labels and (labels[j] or 0) or 0) ~= id then edge = true end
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
    print("[CUT] 写出 " .. path)
end

--- 统计连通块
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

--- 检查省份形状质量：是否有 1 格宽的突出（红框那类问题）
---   做法：统计每个省格子的 4 邻域里属于别省的数量；
---     若某格有 1~2 个异类邻居且自身邻居数为 4，说明它在边界上；
---     "细颈"检测：找不到 2x2 全同省块的省格子占比高的省 → 可疑
local function analyzeShape(labels, W, H, n)
    local cnt, thin = {}, {}
    for i = 1, n do cnt[i] = 0; thin[i] = 0 end

    -- ① 统计每省格子数 + 有多少格子属于"2x2 全同省"块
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

    -- ② 报告"细长格占比"高的省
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
    for k = 1, math.min(8, #list) do print("[CUT]   ⚠ " .. list[k]) end
    return bad, n
end

function Start()
    print("================ CutOnlyProbe ================")
    local WS = require("systems.WatershedProvince")
    local Carto = require("systems.CartoPort")

    local S = 192            -- 与区块大陆的真实块网格一致（1536/8）
    local seed = 9007

    -- ① 先用制图师造陆地（与真实流程一致）
    print("[CUT] 制图师造陆地 " .. S .. "x" .. S .. " seed=" .. seed)
    local cElev = Carto.buildTerrain(S, S, seed, {
        plates = 10, landRatio = 0.36, coastRoughness = 0.55,
        mountains = 1, fast = true,
    })
    local land = {}
    local landCnt = 0
    for i = 0, S * S - 1 do
        land[i] = (cElev[i] or 0) > 0
        if land[i] then landCnt = landCnt + 1 end
    end
    print(string.format("[CUT] 陆地 %d / %d = %.1f%%", landCnt, S*S, landCnt/(S*S)*100))

    -- ② 测 _cutOnly（这是从未被执行过的路径）
    local target = math.max(8, math.min(400, math.floor(landCnt / 220)))
    print("[CUT] 目标省数 = " .. target)
    local tAll = os.clock()
    local ok, labels, outLand, nprov = pcall(function()
        return WS._cutOnly(S, S, seed, {
            targetProvinces = target,
            buckets = 1024,
        }, land, cElev, function() end, tAll)
    end)

    if not ok then
        print("[CUT] ❌ _cutOnly 报错: " .. tostring(labels))
        print("================ END ================")
        engine:Exit()
        return
    end
    print(string.format("[CUT] ✅ _cutOnly 跑通：%d 省，%.0f ms",
        nprov or 0, (os.clock() - tAll) * 1000))

    if not labels or not outLand then
        print("[CUT] ❌ 返回值为空")
        engine:Exit(); return
    end

    -- ③ 覆盖率检查：所有陆地是否都有省号
    local landTotal, noProv = 0, 0
    for i = 0, S * S - 1 do
        if outLand[i] then
            landTotal = landTotal + 1
            if (labels[i] or 0) == 0 then noProv = noProv + 1 end
        end
    end
    print(string.format("[CUT] 陆地覆盖：%d / %d（无省 %d，%.2f%%）",
        landTotal - noProv, landTotal, noProv, noProv / math.max(1, landTotal) * 100))

    -- ④ 形状质量
    local bad, total = analyzeShape(labels, S, S, nprov)
    print(string.format("[CUT] 细长省（细格占比>15%%）：%d / %d", bad, total))

    -- ⑤ 陆地连通块
    local sizes, total2 = countBlocks(outLand, S, S, 0.02)
    print(string.format("[CUT] 陆地 %.1f%%，大块 %d", total2/(S*S)*100, #sizes))

    -- ⑥ 出图
    savePNG(outLand, labels, S, S, 4, "/workspace/_q1/cut/watershed.png", true)
    savePNG(outLand, nil,    S, S, 4, "/workspace/_q1/cut/land_only.png", false)

    print("================ END ================")
    engine:Exit()
end

return M
