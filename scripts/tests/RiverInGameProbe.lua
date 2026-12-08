print("[RIG] 开始")
local RWP = require("systems.RuntimeWorldPack")
local function log(...) print("[RIG]", ...) end
local w = RWP.generate(20261031, {
    w = 128, h = 128, provinceCount = 80, source = "cartographer",
})
if not w then log("FAIL 生成返回 nil"); return end
log(string.format("省 %d, terrainTex=%s, idTex=%s", w.provinceCount or -1,
    tostring(w.terrainTex ~= nil), tostring(w.idTex ~= nil)))
local ok = pcall(function() w.terrainImg:SavePNG("/workspace/_ingame_river.png") end)
log("存图 = " .. tostring(ok))
