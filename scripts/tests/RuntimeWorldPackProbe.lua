-- RuntimeWorldPack 专项：验证「生成 → 建省份表」能跑通
local M = { checks = 0, fails = 0 }
local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[RWP] %s  %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

function Start()
    local RWP = require("systems.RuntimeWorldPack")
    print("[RWP] 开始")

    local t0 = os.clock()
    local w = RWP.generate(26, { w = 300, h = 150, provinceCount = 120 })
    local dt = (os.clock() - t0) * 1000
    print(string.format("[RWP] 总耗时 %.0f ms", dt))

    check("返回世界对象", w ~= nil)
    check("尺寸 300x150", w.W == 300 and w.H == 150, string.format("%dx%d", w.W, w.H))
    check("有省份", w.provinceCount > 10, tostring(w.provinceCount))
    check("省份表非空", #w.provinces == w.provinceCount,
        string.format("%d vs %d", #w.provinces, w.provinceCount))
    check("地形纹理已建", w.terrainTex ~= nil)
    check("省ID纹理已建", w.idTex ~= nil)

    local p1 = w.provinces[1]
    check("首省有中心", p1 and p1.center and #p1.center == 2)
    check("首省有多边形", p1 and p1.polygon and #p1.polygon >= 3,
        p1 and tostring(#(p1.polygon or {})))
    check("首省有邻接", p1 and p1.neighbors and #p1.neighbors > 0,
        p1 and tostring(#(p1.neighbors or {})))

    -- 面积守恒：所有省面积之和 <= 总像素
    local sum = 0
    for _, p in ipairs(w.provinces) do sum = sum + p.area end
    check("面积不超过画布", sum <= w.W * w.H, string.format("%d / %d", sum, w.W * w.H))

    -- 经纬度换算
    check("经纬度在范围内",
        p1.centerLon >= -180 and p1.centerLon <= 180
        and p1.centerLat >= -90 and p1.centerLat <= 90,
        string.format("%.1f,%.1f", p1.centerLon, p1.centerLat))

    print(string.format("[RWP] 结果: %d 项, %d 失败", M.checks, M.fails))
    print(M.fails == 0 and "[RWP] ALL PASS" or "[RWP] HAS FAIL")
end
