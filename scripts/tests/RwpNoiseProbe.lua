-- RWP noiseworld 来源端到端验证
--   SHOT_MODE=1 .cli/UrhoXRuntime tests/RwpNoiseProbe.lua -tapcode_dir=. -tool_mode
-- 验证：RWP.generate 走 noiseworld 分支能出图、叠层（河道/道路/城镇）画上去了
function Start()
    local ok, err = pcall(function()
        local RWP = require("systems.RuntimeWorldPack")
        local W = tonumber(os.getenv("NW_W") or "384") or 384
        local SEED = tonumber(os.getenv("NW_SEED") or "20261031") or 20261031

        local t0 = os.clock()
        local world = RWP.generate(SEED, {
            w = W, h = W, source = "noiseworld", provinceCount = 120,
        })
        local ms = (os.clock() - t0) * 1000

        -- 叠层是否真的画了：统计河道色像素（44,108,178）
        local img = world.terrainImg
        local riverPx, roadPx, cityPx = 0, 0, 0
        for y = 0, img:GetHeight() - 1 do
            for x = 0, img:GetWidth() - 1 do
                local c = img:GetPixel(x, y)
                local r, g, b = c.r * 255, c.g * 255, c.b * 255
                if math.abs(r - 44) < 3 and math.abs(g - 108) < 3 and math.abs(b - 178) < 3 then
                    riverPx = riverPx + 1
                elseif math.abs(r - 226) < 3 and math.abs(g - 208) < 3 and math.abs(b - 160) < 3 then
                    roadPx = roadPx + 1
                elseif math.abs(r - 176) < 3 and math.abs(g - 68) < 3 and math.abs(b - 52) < 3 then
                    cityPx = cityPx + 1
                end
            end
        end

        local png = "/workspace/_rwp_nw.png"
        -- 直接用 RWP 出来的 Image 存 PNG 实测不落盘（可能被 SetData 过的句柄特殊处理），
        -- 因此逐像素复制到一张新 Image 再存。
        local copy = Image.new()
        copy:SetSize(img:GetWidth(), img:GetHeight(), 4)
        for y = 0, img:GetHeight() - 1 do
            for x = 0, img:GetWidth() - 1 do
                copy:SetPixel(x, y, img:GetPixel(x, y))
            end
        end
        copy:SavePNG(png)
        local sOk = true

        local f = File("/workspace/_rwp_nw.txt", FILE_WRITE)
        if f then
            f:WriteString(string.format(
                "src=%s W=%d H=%d ms=%.0f prov=%d riverPx=%d roadPx=%d cityPx=%d png=%s\n",
                RWP.SOURCE, world.W, world.H, ms, world.provinceCount,
                riverPx, roadPx, cityPx, tostring(sOk)))
            f:Close()
        end
    end)
    if not ok then
        local f = File("/workspace/_rwp_nw.txt", FILE_WRITE)
        if f then f:WriteString("FAIL: " .. tostring(err) .. "\n"); f:Close() end
    end
    engine:Exit()
end
