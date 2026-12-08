-- 月结栅栏专项：真实Work/Time/request/FrameLoop/入口guard；不加载main、不写玩家槽、不访问网络。
-- 沿用MonthOptimizationProbe的局部夹具/xpcall/finally模板及制作清单0.11已查证研究。
-- Monthly.onNewMonth仅替换为可控作业：这里不冒称完整经济/财政batch集成或手机性能通过。
-- MonthInput用公开UI API测试双；不改UI库、地图内容，不冒称真实设备触摸命中。
local Work = require("core.MonthWork")
local Time = require("core.TimeSystem")
local Monthly = require("systems.MonthlyTick")
local Context = require("core.PlayerContext")
local Save = require("save.SaveManager")
local Loader = require("save.GameLoader")
local Slots = require("save.SaveSlotUI")
local checks, groups, failures = 0, 0, 0
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message)
    assert(ok, message); checks = checks + 1
    print("[MonthBarrierProbe] ASSERT " .. checks .. " " .. message)
end
local function near(a, b, message) expect(math.abs(a - b) < 0.000001, message) end
local function equal(a, b, message) expect(a == b, message .. " actual=" .. tostring(a) .. " expected=" .. tostring(b)) end

-- 所有临时字段/require缓存逆序恢复，断言和注入故障也不能把stub留给其他测试。
local function patched(body)
    ---@type function[]
    local undo = {}
    local function replace(owner, key, value)
        local old = owner[key]
        undo[#undo + 1] = function() owner[key] = old end
        owner[key] = value
    end
    local ok, result = xpcall(function() return body(replace, function(fn) undo[#undo + 1] = fn end) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(result, 0) end
    return result
end
local function test(name, fn)
    groups = groups + 1
    print("[MonthBarrierProbe] CASE " .. name)
    Work.shutdown(); Time.init(); Work.configure(100000, 100000)
    local ok, err = xpcall(fn, trace)
    Work.shutdown(); Time.init() -- 丢弃测试世界/旧历法续点，不恢复半结算继续运行。
    if ok then print("[MonthBarrierProbe] PASS " .. name)
    else failures = failures + 1; print("[MonthBarrierProbe] FAIL " .. name .. " " .. tostring(err)) end
end
local function clock(year, month, day, hour)
    Time.init({ START_YEAR = year, START_MONTH = month, START_DAY = day, START_HOUR = hour, DEFAULT_SPEED = 1 })
    local _, _, rate = Time.getSpeed()
    assert(rate > 0, "真实速度配置无效")
    return rate
end
local function date(year, month, day, hour)
    local y, m, d, h = Time.getTime()
    equal(string.format("%d/%d/%d/%d", y, m, d, h),
        string.format("%d/%d/%d/%d", year, month, day, hour), "真实历法日期")
end
local function drain()
    for _ = 1, 100 do
        if not Work.isBusy() then return end
        Work.pump()
        assert(Work.getStatus().status ~= "failed", "drain遇到异常作业")
        if not Work.isPending() then
            local complete = Time.update(0)
            if complete and not Work.isPending() then Work.release(); return end
        end
    end
    error("续点未在100个切片内完成", 0)
end
local function fixture()
    return { playerCharacterId = 1, playerContextVersion = 1, viewFactionId = 10, playerFactionId = 10,
        getRecentMessages = function() return {} end,
        provinces = {}, factions = { [10] = { id = 10, alive = true, leaderId = 1, characters = {
            { id = 1, name = "甲", factionId = 10, age = 30, alive = true },
            { id = 2, name = "乙", factionId = 10, age = 28, alive = true },
        } } } }
end

local function run()
    test("真实监听year→month剩余普通/具名→day→hour与半小时累积", function()
        patched(function(replace)
            local rate = clock(-770, 12, 30, 23)
            local order, locks = {}, {}
            local function mark(s) order[#order + 1] = s end
            Work.setBarrier(function(locked) locks[#locks + 1] = tostring(locked) end)
            replace(Monthly, "onNewMonth", function(t)
                equal(t.year, -769, "request捕获跨年年份")
                equal(t.month, 1, "request捕获跨年月")
                expect(Work.isOwner() and Work.canMutate(), "月作业owner有写权限")
                mark("work1"); Work.checkpoint("测试第一原子步", true); mark("work2")
            end)
            Time.on("year", function() mark("year") end)
            Time.on("month", function() mark("month-before") end)
            Time.on("month", Monthly.request)
            Time.on("month", function()
                local units = Work.getStatus().units
                Work.checkpoint("历法监听不是作业checkpoint", true)
                equal(Work.getStatus().units, units, "clockThread不计作业单元或让出")
                expect(type(Work.clock()) == "number", "历法续点clock使用正常时钟")
                mark("month-after")
            end)
            Time.onNamed("month", "probe", function() mark("obsolete") end)
            Time.onNamed("month", "probe", function() mark("named") end)
            Time.on("day", function() mark("day") end)
            Time.on("hour", function() mark("hour") end)
            equal(Time.update(1.5 / rate), false, "原帧在真实month监听处挂起")
            expect(Work.isBusy() and Time.hasContinuation(), "busy与历法续点同时存在")
            equal(table.concat(order, ","), "year,month-before", "不越过未泵作业")
            expect(not Work.isOwner() and not Work.canMutate(), "外部调用者不是owner")
            expect(not pcall(Work.release), "运行中release拒绝")
            Work.pump()
            equal(table.concat(order, ","), "year,month-before,work1", "显式安全点让出")
            equal(Time.update(900), false, "busy update拒绝消费额外dt")
            equal(Time.init(), false, "外部init不能清续点")
            equal(Time.restore({ year = 100 }), false, "外部restore不能改日期")
            date(-769, 1, 1, 0)
            drain()
            equal(table.concat(order, ","), "year,month-before,work1,work2,month-after,named,day,hour", "监听续点原序且具名替换只一次")
            equal(table.concat(locks, ","), "true,false", "完整作业才成对解锁")
            expect(not Time.hasContinuation() and not Work.isBusy(), "结束清运行态")
            Time.update((0.5 + 0.00000001) / rate)
            date(-769, 1, 1, 1)
            equal(table.concat(order, ","), "year,month-before,work1,work2,month-after,named,day,hour,hour", "半小时保留且busy的900秒未累入")
        end)
    end)

    test("year监听内部开作业后仍续剩余year→month→day→hour", function()
        local rate = clock(-770, 12, 30, 23)
        local order = {}
        local function mark(value) order[#order + 1] = value end
        Time.on("year", function()
            mark("year1")
            Work.start("year-owner", function() mark("year-work"); Work.checkpoint("年监听作业", true) end)
        end)
        Time.on("year", function() mark("year2") end)
        Time.on("month", function() mark("month") end)
        Time.on("day", function() mark("day") end)
        Time.on("hour", function() mark("hour") end)
        equal(Time.update(1 / rate), false, "year监听也保留真实游标")
        equal(table.concat(order, ","), "year1", "year剩余监听不提前执行")
        drain()
        equal(table.concat(order, ","), "year1,year-work,year2,month,day,hour", "从year续点原序完成")
        date(-769, 1, 1, 0)
    end)

    test("负年份到零/单dt跨两个月/连续作业不重复开关/余数", function()
        patched(function(replace)
            local rate = clock(-1, 12, 30, 23)
            local counts = { year = 0, month = 0, day = 0, hour = 0, work = 0, lock = 0, unlock = 0 }
            Work.setBarrier(function(locked)
                local key = locked and "lock" or "unlock"; counts[key] = counts[key] + 1
            end)
            replace(Monthly, "onNewMonth", function()
                counts.work = counts.work + 1; Work.checkpoint("跨多月", true)
            end)
            Time.on("year", function() counts.year = counts.year + 1 end)
            Time.on("month", Monthly.request)
            Time.on("month", function() counts.month = counts.month + 1 end)
            Time.on("day", function() counts.day = counts.day + 1 end)
            Time.on("hour", function() counts.hour = counts.hour + 1 end)
            equal(Time.update(721.25 / rate), false, "大dt首次月界挂起")
            drain(); date(0, 2, 1, 0)
            for key, value in pairs({ year = 1, month = 2, day = 31, hour = 721, work = 2, lock = 1, unlock = 1 }) do
                equal(counts[key], value, "跨月精确次数 " .. key)
            end
            Time.update((0.75 + 0.00000001) / rate); date(0, 2, 1, 1)
            equal(counts.hour, 722, "跨两月余数只消费一次")
        end)
    end)

    test("真实FrameLoop挂起军队/战斗/Context/UI并只补原dt一次", function()
        patched(function(replace, defer)
            local rate = clock(-770, 1, 30, 23)
            local calls = { context = 0, army = 0, battle = 0, host = 0, ui = 0, events = 0, hooks = 0, music = 0 }
            local armyDt, battleDt = {}, {}
            local gs = fixture()
            replace(Context, "sync", function(g) assert(g == gs); calls.context = calls.context + 1 end)
            replace(require("ui.UIPanelHost"), "refresh", function() calls.host = calls.host + 1 end)
            replace(require("systems.EventSystem"), "getPendingList", function() calls.events = calls.events + 1; return {} end)
            local Frame = require("systems.FrameLoop") -- 引擎require不保证采用package.loaded替身，直接patch真实导出。
            local frameDeps, depsFound = {}, false
            for i = 1, 100 do
                local key, value = debug.getupvalue(Frame.setDeps, i)
                if key == "deps" then frameDeps = value; depsFound = true; break end
            end
            assert(depsFound, "未找到Frame真实deps，禁止留下测试依赖")
            for i = 1, 100 do
                local key, value = debug.getupvalue(Frame.handleUpdate, i)
                if key == "suspendedDt_" then
                    local index, original = i, value
                    defer(function() debug.setupvalue(Frame.handleUpdate, index, original) end)
                    break
                end
            end
            replace(Monthly, "onNewMonth", function() Work.checkpoint("Frame切片1", true); Work.checkpoint("Frame切片2", true) end)
            Time.on("month", Monthly.request)
            local injected = { GameState = gs, TimeSystem = Time,
                GameUI = { isActMode = function() return false end,
                    isEventAutoPopup = function() return false end, updatePendingEvent = function() end,
                    update = function() calls.ui = calls.ui + 1 end },
                MilitarySystem = { updateArmies = function(g, hours, dt)
                    assert(g == gs); calls.army = calls.army + 1; armyDt[#armyDt + 1] = dt; near(hours, dt * rate, "行军游戏小时换算")
                end, processBattles = function(g, hours)
                    assert(g == gs); calls.battle = calls.battle + 1; battleDt[#battleDt + 1] = hours
                end }, MusicManager = { update = function() calls.music = calls.music + 1 end },
                MainMenu = { update = function() end }, ScenarioEditor = {}, ExitActMode = function() end,
                OffscreenHarness = { run = function() calls.hooks = calls.hooks + 1 end },
                getPhase = function() return "playing" end, getGameUIPanel = function() return true end }
            for key, value in pairs(injected) do replace(frameDeps, key, value) end
            -- 真实FrameLoop现在一个引擎frameId只有一份deadline；本专项显式模拟多次Update。
            -- 不在生产绕过幂等，也不改变原dt/业务断言。
            local frameId, wall = 100, 10
            replace(_G, "time", { GetFrameNumber = function() return frameId end,
                GetElapsedTime = function() return wall end })
            local function frame(dt)
                frameId, wall = frameId + 1, wall + 1 / 60
                Frame.handleUpdate("Update", { TimeStep = { GetFloat = function() return dt end } })
            end
            local originalDt = 1.5 / rate
            frame(originalDt)
            expect(Work.isBusy(), "真实FrameLoop保存原帧")
            equal(calls.context, 1, "原帧时间推进前只有一次Context同步")
            calls.context = 0
            frame(8); frame(9)
            for _, key in ipairs({ "army", "battle", "context", "host", "ui", "events", "hooks" }) do
                equal(calls[key], 0, "busy零调用 " .. key)
            end
            equal(calls.music, 3, "busy仍驱动非游戏音乐")
            frame(10)
            expect(not Work.isBusy() and not Time.hasContinuation(), "完成帧解锁")
            for _, key in ipairs({ "army", "battle", "host", "ui", "events", "hooks" }) do
                equal(calls[key], 1, "完成后只补一次 " .. key)
            end
            equal(calls.context, 0, "完成续帧不重复原帧Context同步")
            near(armyDt[1], originalDt, "不是busy帧10秒而是原dt")
            near(battleDt[1], originalDt * rate, "战斗也只补原dt")
            date(-770, 2, 1, 0)
            frame(0.25 / rate)
            equal(calls.army, 2, "下一帧正常一次")
            equal(calls.context, 1, "下一正常帧才同步Context")
            near(armyDt[2], 0.25 / rate, "下一帧不重放原dt")
            date(-770, 2, 1, 0)
        end)
    end)

    test("真实存读档/选人入口拒绝，owner合法bind但仍不可存半档", function()
        patched(function(replace)
            local gs = fixture()
            local ioCalls = 0
            replace(_G, "File", function() ioCalls = ioCalls + 1; error("专项禁止触碰玩家文件") end)
            local epoch = Context.getBindingEpoch(gs)
            Time.setSpeed(2)
            Work.start("guard", function()
                expect(Work.isOwner() and Work.canMutate(), "owner合法业务可写")
                Time.pause(); expect(Time.isPaused(), "owner仍可pause")
                Time.resume(); expect(not Time.isPaused(), "owner仍可resume")
                expect(Context.bind(gs, 2), "月内owner允许合法bind")
                expect(not Context.bind(gs, 999), "owner仍验证人物合法性")
                expect(not pcall(Save.collect, gs, Time.getState()), "owner也不能收集半结算存档")
                Time.pause()
                Work.checkpoint("guard", true)
                Time.resume(); expect(not Time.isPaused(), "owner续片仍可resume")
            end)
            for _, method in ipairs({ "increaseSpeed", "decreaseSpeed", "setSpeed" }) do
                Time[method](3)
                equal(select(1, Time.getSpeed()), 2, "busy外部速度API拒绝 " .. method)
            end
            Time.pause(); expect(not Time.isPaused(), "busy外部pause拒绝")
            Time.togglePause(); expect(not Time.isPaused(), "busy外部togglePause拒绝")
            expect(not Context.bind(gs, 2), "外部换人拒绝")
            expect(not Context.bind(gs, nil), "外部旁观切换拒绝")
            equal(Context.getBindingEpoch(gs), epoch, "拒绝不刷新身份epoch")
            equal(gs.playerCharacterId, 1, "拒绝不改主角")
            expect(not Save.saveToSlot(1, gs, Time.getState()), "saveToSlot早退不写玩家槽")
            expect(not pcall(Save.collect, gs, Time.getState()), "collect拒绝半快照")
            expect(not Loader.continueGame({}), "真实读档入口在依赖调用前拒绝")
            expect(not Slots.show("load"), "真实存读档面板入口拒绝")
            Work.pump(); equal(gs.playerCharacterId, 2, "owner绑定真实局部人物")
            Time.resume(); expect(Time.isPaused(), "busy外部resume不能解除owner暂停")
            equal(Context.getBindingEpoch(gs), epoch + 1, "合法bind只增epoch一次")
            equal(ioCalls, 0, "未调用任何文件API")
            Work.pump(); Work.release()
            expect(Context.bind(gs, 1), "完整结束外部换人恢复")
        end)
    end)

    test("异常作业锁不可release/重复pump不重做/shutdown丢旧续点", function()
        local rate = clock(-770, 1, 30, 23)
        local attempts, after, unlocks = 0, 0, 0
        Work.setBarrier(function(locked) if not locked then unlocks = unlocks + 1 end end)
        Time.on("month", function()
            Work.start("expected-failure", function()
                attempts = attempts + 1; Work.checkpoint("失败前", true); error("MONTH_BARRIER_EXPECTED_FAULT")
            end)
        end)
        Time.on("month", function() after = after + 1 end)
        Time.update(1 / rate); Work.pump(); Work.pump()
        equal(Work.getStatus().status, "failed", "故障状态明确failed")
        expect(tostring(Work.getStatus().error):find("MONTH_BARRIER_EXPECTED_FAULT", 1, true), "保留真实异常")
        expect(Work.isBusy() and not Work.canMutate(), "异常保持锁")
        expect(not pcall(Work.release), "异常不能release")
        for _ = 1, 5 do Work.pump(); equal(Time.update(999), false, "失败后update仍阻断") end
        equal(attempts, 1, "重复pump不重做故障原子步")
        equal(after, 0, "异常不执行剩余监听")
        equal(unlocks, 0, "没有假完成解锁")
        Work.shutdown()
        equal(Work.getStatus().status, "idle", "Stop可丢弃整个作业")
        equal(after, 0, "shutdown本身不继续旧世界")
        Time.init(); expect(not Time.hasContinuation(), "新运行时init丢弃旧历法续点")
        equal(after, 0, "旧监听没有复活")
        local explicitAttempts = 0
        Work.start("explicit-fail-return", function()
            explicitAttempts = explicitAttempts + 1
            Work.fail("MONTH_BARRIER_EXPLICIT_FAIL") -- 正常return不能把failed覆盖为finished。
        end)
        Work.pump()
        equal(Work.getStatus().status, "failed", "显式fail后正常return仍failed")
        equal(Work.getStatus().error, "MONTH_BARRIER_EXPLICIT_FAIL", "显式失败原因保留")
        expect(Work.isBusy() and not Work.canMutate(), "显式fail仍持锁")
        expect(not pcall(Work.release), "显式fail不能release")
        for _ = 1, 3 do Work.pump() end
        equal(explicitAttempts, 1, "显式fail重复pump不重做")
        equal(Time.update(99), false, "显式fail正常return后历法仍阻断")
        Work.shutdown()
    end)

    test("MonthInput公开UI API停input/update留render/取消旧按压/精确恢复", function()
        for _, flags in ipairs({ { true, true }, { false, true }, { true, false }, { false, false } }) do
            patched(function(replace)
                local state = { input = flags[1], update = flags[2], render = true, renderCalls = 0,
                    down = true, clicks = 0, adapter = 0, gesture = 0, focus = 0, cancelled = {} }
                local pointers = { [4] = { pointerType = "touch" } }
                local ui = require("urhox-libs/UI")
                replace(ui.Input, "GetActivePointers", function() return pointers end)
                replace(ui.InputAdapter, "Reset", function() state.adapter = state.adapter + 1 end)
                replace(ui.Gesture, "Reset", function() state.gesture = state.gesture + 1 end)
                replace(ui, "ClearFocus", function() state.focus = state.focus + 1 end)
                replace(ui, "CancelPointer", function(id) state.cancelled[id] = true; pointers[id] = nil; state.down = false end)
                local methods = {
                    IsAutoEventsInputEnabled = function() return state.input end,
                    IsAutoEventsUpdateEnabled = function() return state.update end,
                    DisableAutoEventsInput = function() state.input = false end,
                    DisableAutoEventsUpdate = function() state.update = false end,
                    EnableAutoEventsInput = function() state.input = true end,
                    EnableAutoEventsUpdate = function() state.update = true end,
                    DisableAutoEventsRender = function() state.render = false; state.renderCalls = state.renderCalls + 1 end }
                for key, fn in pairs(methods) do replace(ui, key, fn) end
                local InputBarrier = require("core.MonthInput")
                local map = { pointerDown_ = true, isDragging_ = true, paintDown_ = true,
                    pinchActive_ = true, touchPoints_ = { [4] = {} }, flingVX_ = 9, flingVY_ = 8 }
                local ok, err = xpcall(function()
                    InputBarrier.install(function() return map end)
                    Work.start("input", function() Work.checkpoint("input", true) end)
                    expect(not state.input and not state.update, "锁住自动input与update")
                    expect(state.render and state.renderCalls == 0, "render保持启用")
                    expect(state.cancelled[4] and state.cancelled[0], "取消活跃触摸及鼠标旧按压")
                    expect(not state.down and state.adapter == 1 and state.gesture == 1 and state.focus == 1, "重置适配器手势焦点")
                    expect(not map.pointerDown_ and not map.isDragging_ and not map.paintDown_ and not map.pinchActive_, "当前地图实例仅清输入态")
                    expect(next(map.touchPoints_) == nil and map.flingVX_ == 0 and map.flingVY_ == 0, "旧触摸/惯性不恢复")
                    Work.pump(); Work.pump(); Work.release()
                    equal(state.input, flags[1], "恢复原input标记")
                    equal(state.update, flags[2], "恢复原update标记")
                    local function pointerUp() if state.input and state.down then state.clicks = state.clicks + 1 end; state.down = false end
                    pointerUp(); equal(state.clicks, 0, "恢复后的迟到抬起不能提交旧点击")
                    if state.input then state.down = true; pointerUp(); equal(state.clicks, 1, "新按压可正常点击") end
                    Work.start("input-stop", function() error("MONTH_INPUT_EXPECTED_FAULT") end); Work.pump()
                    expect(Work.isBusy(), "输入故障仍锁住")
                    InputBarrier.shutdown()
                    equal(state.input, flags[1], "Stop恢复原input")
                    equal(state.update, flags[2], "Stop恢复原update")
                    expect(not Work.isBusy() and state.render, "Stop丢作业且不关闭渲染")
                end, trace)
                InputBarrier.shutdown() -- finally：断言失败也恢复公开事件标记，绝不继续旧世界。
                if not ok then error(err, 0) end
            end)
        end
    end)
end

function Start()
    assert(not Work.isBusy(), "专项必须独立入口运行，不能挂在玩家正在月结的世界")
    local ok, err = xpcall(run, trace)
    Work.shutdown(); Time.init(); Work.configure(6, 32)
    if not ok then error(err, 0) end
    print(string.format("[MonthBarrierProbe] %d组 %d断言 %d失败", groups, checks, failures))
    assert(failures == 0, "MonthBarrierProbe失败，见各组日志；构建不等于运行通过")
    print("[MonthBarrierProbe] ALL PASS（逻辑专项，不是手机性能或实机触摸验收）")
end
