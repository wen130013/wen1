local RWP = require("systems.RuntimeWorldPack")
local function log(...) print("[Clamp]", ...) end
-- 模拟玩家输入 2560x1600（就是崩溃那次）
local t0 = os.clock()
local ok, w = pcall(RWP.generate, 999, { w = 2560, h = 1600, provinceCount = 400, source = "cartographer" })
local ms = (os.clock()-t0)*1000
if ok and w then
    log(string.format("输入 2560x1600 -> 实际 %dx%d，%.0f ms，%d 省", w.W, w.H, ms, w.provinceCount))
else
    log("FAIL " .. tostring(w))
end
