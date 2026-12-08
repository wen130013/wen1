-- LutCompressProbe v2：用 GetPixelInt 直接读 uint32，绕开 Color 色彩空间
local M = {}

function Start()
    print("================ LutCompressProbe v2 ================")
    local LUT_W = 4096

    local img = Image()
    img:SetSize(LUT_W, 1, 4)
    local expect = {}
    for x = 0, LUT_W - 1 do
        local k = 0
        if x > 0 then
            if x < 20 then k = x
            elseif x < 40 then k = 250 + (x - 20)
            else k = (x * 7) % 65536 end
        end
        expect[x] = k
        local hi = (k >> 8) & 0xFF
        local lo = k & 0xFF
        -- SetPixelInt 字节序 0xAABBGGRR
        img:SetPixelInt(x, 0, 0xFF000000 | (lo << 8) | hi)
    end

    -- ① 先验证 Image 自己（还没进纹理）
    print("[PROBE] --- 阶段1：Image 自身 ---")
    local imgBad = 0
    for x = 0, 40 do
        local px = img:GetPixelInt(x, 0)
        local r = px & 0xFF                      -- 低 8 位 = R = hi
        local g = (px >> 8) & 0xFF               -- G = lo
        local got = r * 256 + g
        if got ~= expect[x] then
            imgBad = imgBad + 1
            if imgBad <= 5 then
                print(string.format("[PROBE]   Image x=%d 期望%d 实得%d (px=0x%08X)", x, expect[x], got, px))
            end
        end
    end
    print(string.format("[PROBE] Image 阶段：%d 个不一致", imgBad))

    -- ② 进纹理再读回
    for _, variant in ipairs({ "SetData", "SetSize+SetData" }) do
        print("[PROBE] --- 阶段2：" .. variant .. " ---")
        local tex = Texture2D:new()
        if variant == "SetSize+SetData" then
            pcall(function()
                tex:SetSize(LUT_W, 1, Graphics:GetRGBAFormat(), TEXTURE_STATIC)
            end)
            tex:SetData(img)
        else
            tex:SetData(img)
        end
        tex:SetNumLevels(1)
        tex.filterMode = FILTER_NEAREST

        local back = tex:GetImage()
        if not back then
            print("[PROBE]   GetImage nil")
        else
            local bad = 0
            for x = 0, 40 do
                local px = back:GetPixelInt(x, 0)
                local r = px & 0xFF
                local g = (px >> 8) & 0xFF
                local got = r * 256 + g
                if got ~= expect[x] then
                    bad = bad + 1
                    if bad <= 5 then
                        print(string.format("[PROBE]   x=%d 期望%d 实得%d (px=0x%08X)", x, expect[x], got, px))
                    end
                end
            end
            print(string.format("[PROBE]   不一致 %d / 41", bad))
        end
    end

    print("================ END ================")
    engine:Exit()
end

return M
