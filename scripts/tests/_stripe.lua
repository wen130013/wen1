function Start()
    local ok, err = pcall(function()
        local RWP = require("systems.RuntimeWorldPack")
        local world = RWP.generate(20261030, { w = 600, h = 300, provinceCount = 200 })
        if world and world.terrainImg then
            world.terrainImg:SavePNG("/workspace/_aztest/stripe_after.png")
            print("[S] 已存 _aztest/stripe_after.png")
        end
    end)
    if not ok then print("[S] ERROR " .. tostring(err)) end
    engine:Exit()
end
