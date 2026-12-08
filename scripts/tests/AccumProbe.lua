local H = require("gen.cartographer.hydrology")
local function log(...) print("[Accum]", ...) end
local W, HH = 32, 32
local N = W*HH
-- 单向斜坡：所有水流向右
local elev = {}
for i = 0, N-1 do
    local x = i % W
    elev[i] = 1.0 - x * 0.02
end
local runoff = {}
for i = 0, N-1 do runoff[i] = (elev[i] > 0) and 1.0 or 0 end
local evap = {}
for i = 0, N-1 do evap[i] = 0 end

local hydro = H.hydrology(elev, runoff, evap, W, HH)
-- 右边最后一列应该累加了一整行
local sum = 0
for y = 0, HH-1 do sum = sum + hydro.flow[y*W + (W-1)] end
log(string.format("最右列 flow 合计 = %.2f（应为 %d，每行累加 %d 格）", sum, HH*W, W))
local mx = -math.huge
for i = 0, N-1 do if hydro.flow[i] > mx then mx = hydro.flow[i] end end
log(string.format("flow 最大 = %.2f（斜坡全连，应为 %.0f）", mx, W))
log((mx > W*0.9) and "PASS" or "FAIL 累加不足")
