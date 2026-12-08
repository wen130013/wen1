-- A* 专项：跑一条路，统计弹堆次数
local NW = require("gen.noiseworld")

local LOGP = "/workspace/_nw_trace.txt"
local buf = {}
local function trace(msg)
    buf[#buf + 1] = msg
    local f = File(LOGP, FILE_WRITE)
    if f then
        f:WriteString(table.concat(buf, "\n") .. "\n")
        f:Close()
    end
end

function Start()
    trace("start")
    local W = tonumber(os.getenv("NW_W") or "128") or 128
    local t0 = os.clock()
    local ok, err = pcall(function()
        NW.generate({
            width = W, height = W, seed = 20261031, landRatio = 0.42,
        }, function(stage, frac)
            trace(string.format("%.2fs stage %s", os.clock() - t0, stage))
        end)
    end)
    trace(string.format("%.2fs ok=%s err=%s", os.clock() - t0, tostring(ok), tostring(err)))
    engine:Exit()
end
