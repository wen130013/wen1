-- 验证 Image:Resize 的放大方式与性能
function Start()
    -- 建一个 4x4 的小图，每格不同颜色
    local small = Image.new()
    small:SetSize(4, 4, 4)
    local colors = {
        0xFFFF0000, 0xFF00FF00, 0xFF0000FF, 0xFFFFFFFF,
        0xFF00FFFF, 0xFFFF00FF, 0xFFFFFF00, 0xFF000000,
        0xFF808080, 0xFF404040, 0xFF202020, 0xFF101010,
        0xFF010203, 0xFF040506, 0xFF070809, 0xFF0A0B0C,
    }
    for y = 0, 3 do
        for x = 0, 3 do
            small:SetPixelInt(x, y, colors[y * 4 + x + 1])
        end
    end

    -- 放大 4 倍
    local t0 = os.clock()
    small:Resize(16, 16)      -- 原地放大（返回 boolean）
    local big = small
    local dt = (os.clock() - t0) * 1000
    print(string.format("[RSZ] Resize 4x4->16x16 %.2fms", dt))

    -- 检查是不是最近邻：查 (0,0),(1,1),(3,3),(4,4) 应该都是 colors[1]（红）
    local samples = { {0, 0}, {1, 1}, {3, 3}, {4, 4}, {8, 8}, {12, 12} }
    for _, s in ipairs(samples) do
        local c = big:GetPixelInt(s[1], s[2])
        print(string.format("[RSZ]   (%d,%d) = 0x%08X", s[1], s[2], c))
    end
    print("[RSZ] 期望: (0,0)(1,1)(3,3)=0xFFFF0000  (4,4)=0xFF00FF00  (8,8)=0xFF808080  (12,12)=0xFF010203")

    -- 性能测试：512x512 -> 4096x4096
    local t1 = os.clock()
    local mid = Image.new()
    mid:SetSize(512, 512, 4)
    for y = 0, 511 do
        for x = 0, 511 do
            mid:SetPixelInt(x, y, (x * 7 + y * 13) % 0xFFFFFF | 0xFF000000)
        end
    end
    local dtFill = (os.clock() - t1) * 1000

    local t2 = os.clock()
    mid:Resize(4096, 4096)
    local dtBig = (os.clock() - t2) * 1000

    print(string.format("[RSZ] 512x512 填充 %.0fms (26万次 SetPixelInt)", dtFill))
    print(string.format("[RSZ] 512->4096 Resize %.0fms", dtBig))
    print(string.format("[RSZ] 合计 %.0fms  （逐像素原来约 10700ms）", dtFill + dtBig))

    engine:Exit()
end
