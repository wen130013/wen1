-- WorldGenLua 专项：验证纯 Lua 世界生成能跑通并测耗时
local M = { checks = 0, fails = 0 }

local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[WGL] %s  %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

function Start()
    local WG = require("systems.WorldGenLua")
    print("[WGL] 开始")

    local W, H = 300, 150
    local t0 = os.clock()
    local elev, biome, land, acc, RW, RH = WG.generate(26, W, H)
    local dt = (os.clock() - t0) * 1000
    print(string.format("[WGL] generate 耗时 %.0f ms", dt))

    check("返回四张表", elev and biome and land and acc)
    check("尺寸正确", RW == W and RH == H, string.format("%dx%d", RW, RH))

    -- 海陆比
    local nland = 0
    for i = 0, W * H - 1 do
        if land[i] then nland = nland + 1 end
    end
    local lf = nland / (W * H)
    check("陆地占比 35~65%", lf > 0.35 and lf < 0.65, string.format("%.1f%%", lf * 100))

    -- 群系多样性
    local seen = {}
    local nseen = 0
    for i = 0, W * H - 1 do
        local b = biome[i]
        if b and b >= 0 and not seen[b] then seen[b] = true; nseen = nseen + 1 end
    end
    check("群系种类 >= 5", nseen >= 5, tostring(nseen))

    -- 高程范围
    local mn, mx = 9, -9
    for i = 0, W * H - 1 do
        local v = elev[i]
        if v < mn then mn = v end
        if v > mx then mx = v end
    end
    check("陆地最高点接近 1", mx > 0.95, string.format("max=%.3f", mx))
    check("海洋最低点为负", mn < -0.3, string.format("min=%.3f", mn))

    -- 同种子可复现
    local e2 = WG.generate(26, W, H)
    local same = true
    for i = 0, W * H - 1, 977 do
        if math.abs(elev[i] - e2[i]) > 1e-6 then same = false end
    end
    check("同种子结果一致", same)

    -- 不同种子结果不同
    local e3 = select(1, WG.generate(999, W, H))
    local diff = false
    for i = 0, W * H - 1, 977 do
        if math.abs(elev[i] - e3[i]) > 1e-3 then diff = true end
    end
    check("不同种子结果不同", diff)

    -- 渲染（耗时）
    local t1 = os.clock()
    local img = WG.renderTerrain(elev, biome, land, acc, RW, RH)
    local dt2 = (os.clock() - t1) * 1000
    print(string.format("[WGL] renderTerrain 耗时 %.0f ms", dt2))
    check("地形图已生成", img ~= nil)
    check("渲染在 5 秒内", dt2 < 5000, string.format("%.0f ms", dt2))

    -- 切省
    local t2 = os.clock()
    local ids, nprov = WG.cutProvinces(elev, land, acc, RW, RH, 120, 11)
    local dt3 = (os.clock() - t2) * 1000
    print(string.format("[WGL] cutProvinces 耗时 %.0f ms", dt3))
    check("切出省份", nprov > 10, tostring(nprov))
    check("切省在 8 秒内", dt3 < 8000, string.format("%.0f ms", dt3))

    -- 省 id 范围
    local mx = 0
    local covered = 0
    for i = 0, RW * RH - 1 do
        if ids[i] > mx then mx = ids[i] end
        if land[i] and ids[i] > 0 then covered = covered + 1 end
    end
    check("省 id 压缩到 1..N", mx == nprov, string.format("max=%d n=%d", mx, nprov))

    -- 覆盖率：陆地格应该基本都有归属
    local nland2 = 0
    for i = 0, RW * RH - 1 do if land[i] then nland2 = nland2 + 1 end end
    local cov = covered / math.max(nland2, 1)
    check("陆地覆盖率 > 90%", cov > 0.90, string.format("%.1f%%", cov * 100))

    -- 省 ID 位图渲染
    local t3 = os.clock()
    local pimg = WG.renderProvinceIds(ids, RW, RH)
    print(string.format("[WGL] renderProvinceIds 耗时 %.0f ms", (os.clock() - t3) * 1000))
    check("省 ID 位图已生成", pimg ~= nil)

    print(string.format("[WGL] 结果: %d 项, %d 失败", M.checks, M.fails))
    print(M.fails == 0 and "[WGL] ALL PASS" or "[WGL] HAS FAIL")
end
