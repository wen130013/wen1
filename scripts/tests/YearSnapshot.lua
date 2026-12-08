-- 版图快照探针（只读）：跑 N 年，每年（可选每月）导出"省→归属"快照到 JSON。
-- 供 Python 画版图演变动画用。
--   SHOT_MODE=1 PROBE_YEARS=1 PROBE_MONTHLY=1 <runtime> tests/YearSnapshot.lua -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Mil = require("systems.MilitarySystem")
require("main")
local gameStart = Start

local YEARS = tonumber(os.getenv("PROBE_YEARS") or "") or 1
local MONTHLY = os.getenv("PROBE_MONTHLY") == "1"
local OUT = os.getenv("PROBE_OUT") or "year_snapshots.json"
local frames, started = 0, false
local battleSeen = 0   -- 推进过程中"存在过战斗"的步数（排查战斗是否发生）

-- 静音高频调试输出
do
    local rawPrint = print
    local MUTE = { "[PersonBudget]", "[PersonAI]", "[Month]", "[Tech]", "[WarDBG]", "[Supply]", "[War]", "[Military]" }
    _G.print = function(...)
        local first = tostring((...))
        for _, p in ipairs(MUTE) do
            if first:sub(1, #p) == p then return end
        end
        return rawPrint(...)
    end
end

--- 当前快照：归属 + 占领 + 战斗（一次遍历全省）
---   owner[pid]      = 正式归属国 id
---   occupied[pid]   = 占领方 id（被占省才有；画斜纹用）
---   battles[pid]    = {att=攻方id, def=守方id}（交战中才有；画双剑用）
local function snapshotState()
    local owner, occupied, battles = {}, {}, {}
    for pid, p in pairs(GS.provinces) do
        local key = tostring(pid)
        if p.ownerId then owner[key] = p.ownerId end
        if p.occupiedBy then occupied[key] = p.occupiedBy end
        local b = GS.battles and GS.battles[pid]
        if b then
            battles[key] = {
                att = b.att and b.att.factionId or nil,
                def = b.def and b.def.factionId or nil,
            }
        end
    end
    return owner, occupied, battles
end

--- 势力信息（id → {name, color}）
local function factions()
    local out = {}
    for fid, f in pairs(GS.factions) do
        out[tostring(fid)] = {
            name = f.name or tostring(fid),
            color = f.color or { 128, 128, 128, 255 },
            alive = f.alive ~= false,
        }
    end
    return out
end

---@param eventType string
---@param eventData UpdateEventData
function HandleYearSnapshot(eventType, eventData)
    if started then return end
    frames = frames + 1
    if frames < 5 then return end
    started = true

    local snaps = {}
    local t0 = os.clock()
    local months = YEARS * 12
    local ok, err = xpcall(function()
        for i = 1, months do
            local y, m = Time.getTime()
            Time.restore({ year = y, month = m, day = 1, hour = 0, speedIndex = 1, paused = false })
            _G.OnNewMonth(Time.getState())
            -- 行军/战斗**小步推进**（按天）：一步 720 小时会让战斗在采样前就打完了，
            --   采样时刻永远抓不到战斗对象 → 双剑数据恒为 0。改成每天一步，边推边看。
            --   战斗是短时的，月末那一刻可能刚好没有 → 累计**整月**打过仗的省，作为该月"交战地"。
            local monthBattles = {}
            for _ = 1, 30 do
                Mil.updateArmies(GS, 24, 1)
                Mil.processBattles(GS, 24)
                if GS.battles then
                    for bpid, b in pairs(GS.battles) do
                        monthBattles[tostring(bpid)] = {
                            att = b.att and b.att.factionId or nil,
                            def = b.def and b.def.factionId or nil,
                        }
                        battleSeen = battleSeen + 1
                    end
                end
            end
            if MONTHLY or i % 12 == 0 or i == 1 then
                local owner, occupied, battles = snapshotState()
                -- 合并"整月交战省"（采样时刻没有的，用整月累计补上）
                for k, v in pairs(monthBattles) do battles[k] = v end
                snaps[#snaps + 1] = {
                    year = y, month = m,
                    owner = owner, occupied = occupied, battles = battles,
                }
            end
            local ny, nm = y, m + 1
            if nm > 12 then ny, nm = ny + 1, 1 end
            Time.restore({ year = ny, month = nm, day = 1, hour = 0, speedIndex = 1, paused = false })
        end
    end, debug.traceback)

    local dt = os.clock() - t0
    if not ok then
        print("[YearSnap] FAIL " .. tostring(err))
    else
        -- 写出 JSON（cjson 引擎内置）。先探明可用路径。
        local payload = {
            years = YEARS, monthly = MONTHLY,
            factions = factions(),
            snapshots = snaps,
        }
        local encoded = cjson.encode(payload)
        local candidates = { OUT, "saves/snapshots.json", "year_snapshots.json", "snapshots.json" }
        local wrotePath = nil
        for _, path in ipairs(candidates) do
            local f = File(path, FILE_WRITE)
            if f and f:IsOpen() then
                f:WriteString(encoded)
                f:Close()
                f:Dispose()
                wrotePath = path
                break
            elseif f then
                f:Dispose()
            end
        end
        if wrotePath then
            print(string.format("[YearSnap] %d 年耗时 %.1f 秒 | 快照 %d 帧 | 写入=%s | 字节=%d | 推进中见过战斗的步数=%d",
                YEARS, dt, #snaps, wrotePath, #encoded, battleSeen))
        else
            print(string.format("[YearSnap] 所有路径都写失败 | 数据 %d 字节（试过 %d 个路径）",
                #encoded, #candidates))
        end
    end
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleYearSnapshot")
end
