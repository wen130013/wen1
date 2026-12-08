-- RNG 逐位对比：Lua 版 vs TS 版的 sfc32
local Carto = require("systems.CartoPort")

function Start()
    local hash = Carto.hashString('aurelia')
    print(string.format("[RNG] hash = %d", hash))

    local rng = Carto.newRNG(hash)
    local vals = {}
    for i = 1, 5 do
        vals[i] = string.format("%.12f", rng:next())
    end
    print("[RNG] next x5 = " .. table.concat(vals, " "))

    local f = rng:fork()
    local fv = {}
    for i = 1, 5 do
        fv[i] = string.format("%.12f", f:next())
    end
    print("[RNG] fork x5 = " .. table.concat(fv, " "))

    print("[RNG] 期望 hash = 1405664561")
    print("[RNG] 期望 next = 0.621863234090 0.228039877955 0.955645250855 0.566011438612 0.705843809992")
    print("[RNG] 期望 fork = 0.348008155823 0.373164364602 0.691207620781 0.978707422270 0.333234549500")
    engine:Exit()
end
