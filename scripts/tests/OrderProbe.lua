local H = require("gen.cartographer.hydrology")
local function log(...) print("[Order]", ...) end
local W, HH, N = 64, 64, 64*64
-- 造一个简单地形：中间高四面低
local elev = {}
for i = 0, N-1 do
    local x, y = i % W, (i - i % W) // W
    local dx, dy = (x - 32) / 32, (y - 32) / 32
    elev[i] = 1 - math.sqrt(dx*dx + dy*dy)
end
local f = H.priorityFlood(elev, W, HH, 1e-5)
log(string.format("N=%d, orderN=%s, #order=%d", N, tostring(f.orderN), #f.order))
log("orderN 应等于 N = " .. N)
log((f.orderN == N) and "PASS" or "FAIL orderN 不等于 N")
