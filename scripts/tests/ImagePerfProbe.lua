-- 测量 Image 逐像素写入与 PNG 存盘的真实成本（用于判断大尺寸渲染瓶颈）
--   .cli/UrhoXRuntime tests/ImagePerfProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
function Start()
    local lines = {}
    for _, side in ipairs({ 384, 768, 1024 }) do
        local t0 = os.clock()
        local img = Image.new()
        img:SetSize(side, side, 4)
        local t1 = os.clock()
        for y = 0, side - 1 do
            for x = 0, side - 1 do
                img:SetPixel(x, y, Color((x % 255) / 255, (y % 255) / 255, 0.5, 1.0))
            end
        end
        local t2 = os.clock()
        -- 读取成本（探针里统计像素数用的）
        local sum = 0
        for y = 0, side - 1, 4 do
            for x = 0, side - 1, 4 do
                local c = img:GetPixel(x, y)
                sum = sum + c.r
            end
        end
        local t3 = os.clock()
        local out = string.format("/workspace/_perf_%d.png", side)
        local ok = pcall(function() img:SavePNG(out) end)
        local t4 = os.clock()
        lines[#lines + 1] = string.format(
            "%4dx%4d  create=%.0fms  setPixel=%.0fms  getPixel(1/16)=%.0fms  savePNG=%.0fms ok=%s",
            side, side, (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000,
            (t4 - t3) * 1000, tostring(ok))
    end
    local f = File("/workspace/_img_perf.txt", FILE_WRITE)
    if f then
        f:WriteString(table.concat(lines, "\n") .. "\n")
        f:Close()
    end
    engine:Exit()
end
