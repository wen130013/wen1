-- 端到端：走和游戏完全相同的入口 RuntimeWorldPack.generate(source="noiseworld")
function Start()
    local out = {}
    local ok, err = pcall(function()
        local RWP = require("systems.RuntimeWorldPack")
        local W = tonumber(os.getenv("NW_W") or "384") or 384
        local t0 = os.clock()
        local world = RWP.generate(20261031, {
            w = W, h = W, source = "noiseworld", provinceCount = 120,
        })
        local ms = (os.clock() - t0) * 1000
        out[#out + 1] = string.format(
            "src=%s  W=%d H=%d  ms=%.0f  prov=%d  fellBack=%s",
            RWP.SOURCE, world.W, world.H, ms, world.provinceCount,
            tostring(world.fellBack))
        -- 统计湖/河/城像素，确认叠层真的画上去了
        local img = world.terrainImg
        local riverPx, cityPx = 0, 0
        for y = 0, img:GetHeight() - 1, 2 do
            for x = 0, img:GetWidth() - 1, 2 do
                local c = img:GetPixel(x, y)
                local r, g, b = c.r * 255, c.g * 255, c.b * 255
                if math.abs(r - 44) < 4 and math.abs(g - 108) < 4 and math.abs(b - 178) < 4 then
                    riverPx = riverPx + 1
                elseif math.abs(r - 176) < 4 and math.abs(g - 68) < 4 and math.abs(b - 52) < 4 then
                    cityPx = cityPx + 1
                end
            end
        end
        out[#out + 1] = string.format("河像素≈%d  城像素≈%d", riverPx, cityPx)
    end)
    if not ok then out[#out + 1] = "FAIL: " .. tostring(err) end
    local f = File("/workspace/_e2e.txt", FILE_WRITE)
    if f then f:WriteString(table.concat(out, "\n") .. "\n"); f:Close() end
    engine:Exit()
end
