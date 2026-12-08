-- 端到端：生成世界 → 装入游戏 → 检查省份索引真的换了
local M = { checks = 0, fails = 0 }
local function check(name, cond, extra)
    M.checks = M.checks + 1
    print(string.format("[E2E] %s  %s%s", cond and "PASS" or "FAIL", name,
        extra and ("  (" .. extra .. ")") or ""))
    if not cond then M.fails = M.fails + 1 end
end

function Start()
    print("[E2E] 开始端到端验证")
    local RWP = require("systems.RuntimeWorldPack")
    local MapPack = require("data.MapPack")
    local Provinces = require("data.Provinces")

    local before = #Provinces.data
    print(string.format("[E2E] 装入前：包=%s，省份 %d 个，尺寸 %dx%d",
        MapPack.activeId, before, MapPack.MAP_W, MapPack.MAP_H))

    local t0 = os.clock()
    local world = RWP.generate(424242, { w = 300, h = 150, provinceCount = 120 })
    check("生成成功", world ~= nil, string.format("%.0f ms", (os.clock() - t0) * 1000))

    local ok, err = pcall(RWP.applyToGame, world)
    check("装入游戏成功", ok, tostring(err))

    check("尺寸已更新", MapPack.MAP_W == 300 and MapPack.MAP_H == 150,
        string.format("%dx%d", MapPack.MAP_W, MapPack.MAP_H))
    check("运行时省ID纹理已挂", MapPack.runtimeIdTexture ~= nil)
    check("运行时底图已挂", MapPack.runtimeWholeTexture ~= nil)
    -- 2026-11-19：地形图必须同时挂给 3D 层的 terrain_map，且无主省要露底图。
    --   原来只挂 runtimeWholeTexture，而 3D shader 路线只认 TERRAIN_SHADE_PATH，
    --   该字段被清成 nil → 生成的世界在 3D 下是一片无主米色（用户截图）。
    check("3D 地形纹理已挂", MapPack.runtimeTerrainTexture ~= nil)
    check("terrain_base=1（无主省露底图）", MapPack.TERRAIN_BASE == 1,
        tostring(MapPack.TERRAIN_BASE))
    check("terrain_pure=0（仍画海/领土）", MapPack.TERRAIN_PURE == 0,
        tostring(MapPack.TERRAIN_PURE))
    check("运行时省份表已挂", MapPack.runtimeProvinces ~= nil,
        tostring(#(MapPack.runtimeProvinces or {})))

    -- 省份索引真的重建了
    local after = #Provinces.data
    print(string.format("[E2E] 装入后：省份 %d 个", after))
    check("省份索引已换成新世界", after == world.provinceCount,
        string.format("%d vs %d (旧 %d)", after, world.provinceCount, before))

    -- byId 可查
    local p1 = Provinces.byId[1]
    check("byId[1] 可查", p1 ~= nil, p1 and tostring(p1.name) or "nil")

    -- 投影函数已替换
    local x, y = MapPack.project(-180, 90)
    check("新投影左上角=(0,0)", math.abs(x) < 0.01 and math.abs(y) < 0.01,
        string.format("%.2f,%.2f", x, y))
    local x2, y2 = MapPack.project(0, 0)
    check("新投影中心=(150,75)",
        math.abs(x2 - 150) < 0.01 and math.abs(y2 - 75) < 0.01,
        string.format("%.2f,%.2f", x2, y2))

    -- 残留字段必须清干净
    check("地形明暗图已清除", MapPack.TERRAIN_SHADE_PATH == nil,
        tostring(MapPack.TERRAIN_SHADE_PATH))
    check("旧的整图路径已清除", MapPack.WHOLE_IMAGE_PATH == nil,
        tostring(MapPack.WHOLE_IMAGE_PATH))

    -- 底图能存成 PNG（NanoVG 建句柄要用这条路）
    local srcImg = MapPack.runtimeWholeImage
    check("原始 Image 已保留", srcImg ~= nil)
    if srcImg then
        local wrote = pcall(function() srcImg:SavePNG("probe_runtime_world.png") end)
        check("底图能存成 PNG", wrote)
        local f = GetCache():GetFile("probe_runtime_world.png")
        check("PNG 文件真实存在", f ~= nil)
        if f then
            local sz = f:GetSize()
            f:Close()
            check("PNG 大小合理", sz > 1000, tostring(sz) .. " bytes")
        end
    end

    -- 切回磁盘包后运行时世界的开关必须清掉（否则真实包的荒地也改成露底图了）
    MapPack.switchTo("eu4")
    check("切包后 terrain_base 已清除", MapPack.TERRAIN_BASE == nil,
        tostring(MapPack.TERRAIN_BASE))
    check("切包后 3D 地形纹理已清除", MapPack.runtimeTerrainTexture == nil,
        tostring(MapPack.runtimeTerrainTexture))
    print(string.format("[E2E] 切包后 省份=%d prefix=%d asset=%s",
        #Provinces.data, #(MapPack.provincePrefixes or {}),
        tostring(MapPack.provinceAsset)))
    check("切包后省份数据已恢复", #Provinces.data == before,
        string.format("%d vs 装入前的 %d", #Provinces.data, before))

    print(string.format("[E2E] 结果: %d 项, %d 失败", M.checks, M.fails))
    print(M.fails == 0 and "[E2E] ALL PASS" or "[E2E] HAS FAIL")
end
