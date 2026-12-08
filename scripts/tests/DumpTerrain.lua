function Start()
    local ok, err = pcall(function()
        local RWP = require("systems.RuntimeWorldPack")
        local w = RWP.generate(4563, { w = 384, h = 384, provinceCount = 0, source = "noiseworld" })
        local img = w.terrainImg
        img:SavePNG("/workspace/.tmp-headless/terrain_dump.png")
        print(string.format("[DT] 已导出 %dx%d", w.W, w.H))
        -- 统计地表颜色
        local W,H = w.W, w.H
        local function count(fn)
            local n=0
            for y=0,H-1 do for x=0,W-1 do
                local c = img:GetPixel(x,y)
                if fn(math.floor(c.r*255+0.5), math.floor(c.g*255+0.5), math.floor(c.b*255+0.5)) then n=n+1 end
            end end
            return n
        end
        print("[DT] 纯白(>=250)=", count(function(r,g,b) return r>=250 and g>=250 and b>=250 end))
        print("[DT] 接近206,204=", count(function(r,g,b) return math.abs(r-206)<6 and math.abs(g-204)<6 end))
        print("[DT] 海142,181=", count(function(r,g,b) return math.abs(r-142)<4 and math.abs(g-181)<4 end))
    end)
    if not ok then print("[DT] ERR "..tostring(err)) end
    engine:Exit()
end
