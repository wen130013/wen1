local RWP = require("systems.RuntimeWorldPack")
local function log(...) print("[Big]", ...) end
for _, sz in ipairs({{512,320},{768,480},{1024,640}}) do
    local t0 = os.clock()
    local ok, w = pcall(RWP.generate, 12345, { w = sz[1], h = sz[2], provinceCount = 400, source = "cartographer" })
    local ms = (os.clock()-t0)*1000
    if ok and w then
        log(string.format("%dx%d -> OK %.0f ms, %d 省", sz[1], sz[2], ms, w.provinceCount))
    else
        log(string.format("%dx%d -> FAIL %s", sz[1], sz[2], tostring(w)))
    end
end
