-- 统计：各阶段耗时占比 + 各群系面积占比
local NW = require("gen.noiseworld")

local LOGP = "/workspace/_nw_stats.txt"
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
    local W = tonumber(os.getenv("NW_W") or "1024") or 1024
    local t0 = os.clock()
    local prev = t0
    local stages = {}
    local ok, err = pcall(function()
        -- ⚠️ 归属修正：step() 是「先回报再干活」，所以在 stage X 的回调里测到的
        --    时间差属于上一个阶段。这里用 pending 标签，把时差记到真正的执行阶段上。
        local pending = "（启动）"
        local world = NW.generate({
            width = W, height = W, seed = 20261031, landRatio = 0.42,
        }, function(stage, frac)
            local now = os.clock()
            stages[#stages + 1] = { pending, (now - prev) * 1000, (now - t0) * 1000 }
            prev = now
            pending = stage
        end)
        local tEnd = os.clock()
        stages[#stages + 1] = { pending, (tEnd - prev) * 1000, (tEnd - t0) * 1000 }
        local total = (tEnd - t0) * 1000
        trace(string.format("总耗时 %.0f ms  (%dx%d)", total, W, W))
        trace("--- 阶段耗时 ---")
        for _, s in ipairs(stages) do
            trace(string.format("%-10s %7.0f ms  %5.1f%%", s[1], s[2], s[2] / total * 100))
        end
        -- 群系面积
        local NAMES = { [0] = "冰原", [1] = "苔原", [2] = "针叶林", [3] = "温带林",
                        [4] = "草原", [5] = "灌丛", [6] = "稀树", [7] = "沙漠",
                        [8] = "雨林", [9] = "裸岩", [10] = "雪峰" }
        local cnt, land = {}, 0
        for i = 0, W * W - 1 do
            if world.land[i] then
                land = land + 1
                local b = world.biome[i]
                cnt[b] = (cnt[b] or 0) + 1
            end
        end
        local n = W * W
        trace(string.format("--- 陆地 %d 格 (%.1f%% of map) ---", land, land / n * 100))
        local keys = {}
        for k in pairs(cnt) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return cnt[a] > cnt[b] end)
        for _, k in ipairs(keys) do
            trace(string.format("%-6s %8d 格  %5.1f%% of land  %5.1f%% of map",
                NAMES[k] or ("#" .. k), cnt[k], cnt[k] / land * 100, cnt[k] / n * 100))
        end
        trace(string.format("河 %d 条 / 城 %d 座 / 路 %d 条",
            #world.rivers, #world.cities, #world.roads))
    end)
    if not ok then trace("ERROR: " .. tostring(err)) end
    engine:Exit()
end
