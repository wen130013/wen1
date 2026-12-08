-- 隔离测量 renderTerrain / renderOverlay 在大尺寸下的成本（合成数据，不跑生成）
--   .cli/UrhoXRuntime tests/RenderPerfProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local WGL = require("systems.WorldGenLua")

function Start()
    local lines = {}
    for _, side in ipairs({ 768, 1024 }) do
        local W, H = side, side
        local n = W * H
        local elev, biome, land, acc = {}, {}, {}, {}
        for i = 0, n - 1 do
            local e = math.sin(i * 0.0007) * 0.5 + math.cos(i * 0.00013) * 0.3
            elev[i] = e
            land[i] = e > 0
            biome[i] = (i * 7) % 11
            acc[i] = (i % 97) * 3.0
        end

        local t0 = os.clock()
        local img = WGL.renderTerrain(elev, biome, land, acc, W, H)
        local t1 = os.clock()
        local ok = pcall(function() img:SavePNG(string.format("/workspace/_rperf_%d.png", side)) end)
        local t2 = os.clock()
        lines[#lines + 1] = string.format("%4dx%4d renderTerrain=%.0fms savePNG=%.0fms ok=%s",
            side, side, (t1 - t0) * 1000, (t2 - t1) * 1000, tostring(ok))
        img:Dispose()
    end
    local f = File("/workspace/_render_perf.txt", FILE_WRITE)
    if f then f:WriteString(table.concat(lines, "\n") .. "\n"); f:Close() end
    engine:Exit()
end
