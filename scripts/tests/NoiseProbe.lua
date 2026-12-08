-- Noise 逐位对比
local Carto = require("systems.CartoPort")

function Start()
    local rng = Carto.newRNG(12345)
    local n = Carto.newNoise(rng)
    local pts = { {0.1,0.2}, {0.5,0.5}, {0.37,0.62}, {0.9,0.05} }

    local s, f, r = {}, {}, {}
    for i, p in ipairs(pts) do
        s[i] = string.format("%.12f", n:simplex(p[1], p[2]))
        f[i] = string.format("%.12f", n:fbm(p[1], p[2], 4))
        r[i] = string.format("%.12f", n:ridged(p[1], p[2], 5))
    end
    print("[N] simplex: " .. table.concat(s, " "))
    print("[N] fbm4   : " .. table.concat(f, " "))
    print("[N] ridged5: " .. table.concat(r, " "))
    print("[N] 期望 simplex: 0.769084755468 0.609016188840 0.591526649276 -0.374370934060")
    print("[N] 期望 fbm4   : 0.547870906027 0.323287915375 -0.276942979910 -0.319077133364")
    print("[N] 期望 ridged5: 0.095311327681 0.367069079850 0.631037193300 0.153683333431")
    engine:Exit()
end
