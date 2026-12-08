-- 开局准备独立专项：只在独立入口运行；不写玩家槽、不访问网络、不宣称手机性能。
-- 沿用MonthBarrierProbe的公开接口/局部patch/finally模板与制作清单0.11研究。
local Work = require("core.StartPreparation")
local Bootstrap = require("systems.GameBootstrap")
local State = require("core.GameState")
local checks, groups = 0, 0
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message)
    assert(ok, message); checks = checks + 1
end
local function equal(a, b, message) expect(a == b, message .. " actual=" .. tostring(a) .. " expected=" .. tostring(b)) end
local function patched(body)
    local undo = {}
    local function field(t, k, v)
        local old = t[k]; undo[#undo + 1] = function() t[k] = old end; t[k] = v
    end
    local ok, result = xpcall(function() return body(field) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function copy(t)
    if type(t) ~= "table" then return t end
    local out = {}; for k, v in pairs(t) do if type(v) ~= "function" then out[k] = copy(v) end end
    return out
end
local function compare(a, b, path)
    expect(type(a) == type(b), "类型不同 " .. path)
    if type(a) ~= "table" then equal(a, b, path); return end
    for k, v in pairs(a) do compare(v, b[k], path .. "." .. tostring(k)) end
    for k in pairs(b) do expect(a[k] ~= nil, "多字段 " .. path .. "." .. tostring(k)) end
end
local function test(name, fn)
    groups = groups + 1; Work.stop(); Work.configure(6)
    print("[StartPreparationProbe] CASE " .. name)
    local ok, err = xpcall(fn, trace)
    Work.stop(); Work.configure(6)
    if not ok then error(err, 0) end
    print("[StartPreparationProbe] PASS " .. name)
end
local function fakeClock(field, body)
    local c = { frame = 100, wall = 10, cpu = 0 }
    field(_G, "time", { GetFrameNumber = function() return c.frame end, GetElapsedTime = function() return c.wall end })
    field(os, "clock", function() return c.cpu end)
    body(c)
end

local function run()
    test("下一帧首次执行/共享6ms/单帧单泵/完成回调仍owner/无重做", function()
        patched(function(field)
            fakeClock(field, function(c)
                local order, locks = {}, {}
                Work.setBarrier(function(on) locks[#locks + 1] = tostring(on) end)
                expect(Work.start("deferred", function()
                    expect(Work.isOwner() and Work.canMutate(), "owner可执行初始化")
                    for i = 1, 3 do
                        order[#order + 1] = i
                        c.cpu = c.cpu + 0.004
                        Work.checkpoint("unit." .. i)
                    end
                end, { onComplete = function()
                    expect(Work.isBusy() and Work.isOwner(), "提交回调保持owner和busy")
                    expect(not Work.start("reentrant", function() error("不能重入") end), "完成回调拒绝重入start")
                    order[#order + 1] = "complete"
                end }), "首次start接受")
                equal(#order, 0, "start不执行任何初始化")
                expect(not Work.pump(), "发起同帧pump不能抢跑")
                equal(#order, 0, "同帧仍未初始化")
                expect(not Work.canMutate() and not Work.isOwner(), "外部不能改半世界")
                expect(not Work.start("duplicate", function() end), "重复start拒绝")
                c.frame = c.frame + 1; Work.pump()
                equal(#order, 2, "两个4ms单元共享6ms预算而非每单元重置")
                expect(not Work.pump(), "同帧第二次pump不重置预算")
                equal(#order, 2, "同帧没有多做工作")
                c.cpu = c.cpu + 7 -- 模拟两片间外部CPU，不应计入owner clock。
                c.wall = c.wall + 2
                c.frame = c.frame + 1; Work.pump()
                equal(table.concat(order, ","), "1,2,3,complete", "恢复同一调用栈且提交一次")
                expect(not Work.isBusy(), "全部完成自动释放保护")
                equal(table.concat(locks, ","), "true,false", "锁成对恢复一次")
                local done = Work.getLastStatus()
                expect(math.abs(done.cpuMs - 12) < 0.0001, "CPU排除两片间7秒外部CPU")
                expect(done.wallMs >= 2000 and done.slices == 2, "墙钟包含真实等待/两片")
                for _ = 1, 4 do c.frame = c.frame + 1; Work.pump() end
                equal(#order, 4, "完成后的重复pump绝不重做")
                done.cpuMs = -1
                expect(Work.getLastStatus().cpuMs >= 0, "状态副本不能污染内部profile")
            end)
        end)
    end)

    test("安全点后异常停止/后续步骤不执行/错误提交保持锁/Stop不续半局", function()
        patched(function(field)
            fakeClock(field, function(c)
                local attempts, commits, errors, unlocks = 0, 0, 0, 0
                Work.setBarrier(function(on) if not on then unlocks = unlocks + 1 end end)
                Work.start("expected-fault", function()
                    attempts = attempts + 1
                    Work.checkpoint("before-error", true)
                    error("START_PREPARATION_EXPECTED_FAULT")
                end, { onComplete = function() commits = commits + 1 end, onError = function() errors = errors + 1 end })
                c.frame = c.frame + 1; Work.pump()
                equal(attempts, 1, "首个完整单元只执行一次")
                c.frame = c.frame + 1; Work.pump()
                equal(Work.getStatus().status, "failed", "真实异常标记failed")
                expect(Work.isBusy() and not Work.canMutate(), "失败仍保护半建世界")
                expect(Work.getStatus().error:find("START_PREPARATION_EXPECTED_FAULT", 1, true), "保留异常原因")
                for _ = 1, 3 do c.frame = c.frame + 1; Work.pump() end
                equal(attempts, 1, "故障后pump不重做")
                equal(commits, 0, "故障不提交playing")
                equal(errors, 1, "失败通知仅一次")
                equal(unlocks, 0, "故障不假解锁")
                expect(not Work.start("after-failure", function() end), "失败态仍拒绝开始")
                Work.stop()
                expect(not Work.isBusy() and Work.canMutate(), "卸载丢弃作业")
                equal(unlocks, 1, "卸载恢复事件标记")
                Work.setBarrier(function() end)
                Work.start("commit-fault", function() end, { onComplete = function() error("EXPECTED_COMMIT_FAULT") end })
                c.frame = c.frame + 1; Work.pump()
                expect(Work.isFailed() and Work.isBusy(), "onComplete故障也保持保护")
                Work.stop()
            end)
        end)
    end)

    test("六步首错停止/成对CPU墙钟/显式同步不掩盖正式默认", function()
        patched(function(field)
            fakeClock(field, function(c)
                local completed = {}
                field(Bootstrap, "buildSteps", function()
                    local steps = {}
                    for i = 1, 6 do steps[i] = { label = "probe" .. i, fn = function()
                        completed[#completed + 1] = i
                        c.cpu = c.cpu + 0.001
                        if i == 3 then error("EXPECTED_STEP_THREE") end
                    end } end
                    return steps
                end)
                Work.start("six-steps", function() Bootstrap.run(2) end, { synchronous = true })
                Work.pump()
                equal(table.concat(completed, ","), "1,2,3", "第3步失败不能继续4/5/6")
                expect(Work.isFailed(), "失败不会伪报六步完成")
                local profile = Bootstrap.getLastProfile()
                equal(#profile, 3, "每个尝试的步骤成对日志一次")
                expect(profile[1].ok and profile[2].ok and not profile[3].ok, "失败的步骤也记录失败耗时")
                for _, entry in ipairs(profile) do expect(entry.cpuMs >= 0 and entry.wallMs >= 0, "成对时钟非负") end
                profile[1].ok = false
                expect(Bootstrap.getLastProfile()[1].ok, "profile深副本隔离")
            end)
        end)
    end)

    test("真实FrameLoop准备时阻断Context/历法/军事/UI与完成片dt", function()
        patched(function(field)
            fakeClock(field, function(c)
                local Frame = require("systems.FrameLoop")
                local frameDeps = {}
                for i = 1, 100 do
                    local key, value = debug.getupvalue(Frame.setDeps, i)
                    if key == "deps" then frameDeps = value; break end
                end
                local calls, phase = { music = 0, other = 0 }, "preparing"
                local function forbidden() calls.other = calls.other + 1; error("准备时不能触碰玩法") end
                field(frameDeps, "getPhase", function() return phase end)
                field(frameDeps, "MusicManager", { update = function() calls.music = calls.music + 1 end })
                field(frameDeps, "GameUI", { isActMode = forbidden, update = forbidden })
                field(frameDeps, "MainMenu", { update = forbidden })
                field(frameDeps, "TimeSystem", { update = forbidden })
                field(require("core.PlayerContext"), "sync", forbidden)
                local ran = 0
                Work.start("frame", function() ran = ran + 1; Work.checkpoint("frame-safe", true) end,
                    { onComplete = function() phase = "playing" end })
                local function frame() Frame.handleUpdate("Update", { TimeStep = { GetFloat = function() return 99 end } }) end
                frame(); equal(ran, 0, "真实FrameLoop发起同帧不能初始化")
                c.frame = c.frame + 1; frame(); equal(ran, 1, "后续Update才执行第一片")
                c.frame = c.frame + 1; frame()
                equal(phase, "playing", "完成提交playing")
                equal(calls.other, 0, "完成片也不续Context/历法/军事/UI")
                equal(calls.music, 3, "准备期间音乐仍驱动")
                expect(not Work.isBusy(), "真实FrameLoop已释放准备锁")
            end)
        end)
    end)

    test("真实GameState同seed同步/逐安全片完整世界及随机原序比较", function()
        patched(function(field)
            local original = copy(State)
            local rawPairs, rawRandom = pairs, math.random
            local function restoreWorld()
                local keys = {}; for k, v in rawPairs(State) do if type(v) ~= "function" then keys[#keys + 1] = k end end
                for _, k in ipairs(keys) do State[k] = nil end
                for k, v in rawPairs(original) do State[k] = copy(v) end
            end
            -- pairs只在正确性夹具里固定键序；数组原序保持，不把不同流水排序凑相等。
            field(_G, "pairs", function(t)
                local mt = getmetatable(t)
                if type(mt) == "table" and mt.__pairs then return rawPairs(t) end
                local keys = {}; for k in rawPairs(t) do keys[#keys + 1] = k end
                table.sort(keys, function(a, b) if type(a) ~= type(b) then return type(a) < type(b) end; return a < b end)
                local i = 0
                return function() i = i + 1; local k = keys[i]; if k ~= nil then return k, t[k] end end
            end)
            field(_G, "File", function() error("StartPreparationProbe禁止触碰玩家文件") end)
            local randomTrace = {}
            field(math, "random", function(...)
                local args, value = table.pack(...), rawRandom(...)
                randomTrace[#randomTrace + 1] = { args = args, value = value }
                return value
            end)
            local function initialize()
                restoreWorld(); math.randomseed(20261101); randomTrace = {}
            end
            local ok, err = xpcall(function()
                initialize()
                local cpu = os.clock(); State.init(2)
                local syncCpu, syncState, syncRandom = (os.clock() - cpu) * 1000, copy(State), copy(randomTrace)
                initialize()
                -- fake time只推进帧门禁；CPU仍用真实os.clock，墙钟并非引擎运行性能。
                local tick = 0
                field(_G, "time", { GetFrameNumber = function() return tick end, GetElapsedTime = function() return tick / 60 end })
                Work.configure(0.000001)
                local commits = 0
                Work.start("real-state", function() State.init(2) end, { onComplete = function()
                    commits = commits + 1; State.phase = "playing"
                end })
                for _ = 1, 300000 do
                    if not Work.isBusy() then break end
                    tick = tick + 1; Work.pump()
                    assert(not Work.isFailed(), tostring(Work.getStatus().error))
                end
                expect(not Work.isBusy(), "真实GameState所有安全片在上限内完成")
                equal(commits, 1, "完整世界只提交一次")
                compare(syncState, copy(State), "完整GameState")
                compare(syncRandom, randomTrace, "random参数与返回原序")
                local sliced = Work.getLastStatus()
                expect(sliced.units > 0 and sliced.slices > 1, "真实省份/关系/几何安全点确实让出")
                local count = #randomTrace
                tick = tick + 1; Work.pump()
                equal(#randomTrace, count, "完成后pump不重新随机/造世界")
                -- 验证嵌套可变几何完全独立，不仅仅顶层province不是同表。
                local static = require("data.Provinces")
                local nested = 0
                local function noAlias(src, dst)
                    if type(src) ~= "table" then return end
                    expect(src ~= dst, "源表与运行时表不可共享")
                    for k, v in pairs(src) do if type(v) == "table" and dst[k] then nested = nested + 1; noAlias(v, dst[k]) end end
                end
                for _, p in ipairs(static.data) do noAlias(p, State.provinces[p.id]) end
                expect(nested > 0, "实际检查嵌套几何而非仅省份壳")
                print(string.format("[StartPreparationProbe] correctness-only ordered-pairs syncCPU=%.2fms sliceCPU=%.2fms slices=%d units=%d maxSlice=%.2fms maxUnit=%.2fms；非生产性能对照",
                    syncCpu, sliced.cpuMs, sliced.slices, sliced.units, sliced.maxSliceMs, sliced.maxUnitMs))
            end, trace)
            Work.stop(); restoreWorld()
            if not ok then error(err, 0) end
        end)
    end)
end

function Start()
    assert(not Work.isBusy(), "专项必须独立入口，不能挂进玩家半建世界")
    local ok, err = xpcall(run, trace)
    Work.stop(); Work.configure(6)
    if not ok then error(err, 0) end
    print(string.format("[StartPreparationProbe] ALL PASS %d组 %d断言（不写玩家槽，非手机性能验收）", groups, checks))
end
