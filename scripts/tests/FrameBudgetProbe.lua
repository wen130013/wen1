-- 可控wall时钟专项：真实Budget/Time/Work/Preparation/FrameLoop，不睡眠、不依赖设备性能。
-- 独立入口；不加载main，不写玩家槽；每次合成Update明确推进frameId。
local Budget = require("core.FrameBudget")
local Time = require("core.TimeSystem")
local Work = require("core.MonthWork")
local Preparation = require("core.StartPreparation")
local Frame = require("systems.FrameLoop")
local Config = require("config.GameConfig")
local checks, groups = 0, 0
local c = { wall = 0.0, frame = 100, cpu = 0.0 }
local function trace(e) return debug.traceback(tostring(e), 2) end
local function expect(ok, message)
    checks = checks + 1
    assert(ok, "[FrameBudgetProbe] #" .. checks .. " " .. message)
end
local function near(a, b, message) expect(math.abs(a - b) < 0.0000001, message .. " " .. tostring(a) .. "/" .. tostring(b)) end
local function same(a, b, message)
    if type(a) ~= type(b) then expect(false, message .. " type"); return end
    if type(a) ~= "table" then expect(a == b, message .. " " .. tostring(a) .. "/" .. tostring(b)); return end
    for k, v in pairs(a) do same(v, b[k], message .. "." .. tostring(k)) end
    for k in pairs(b) do expect(a[k] ~= nil, message .. " extra " .. tostring(k)) end
end
local function patch(body)
    local undo = {}
    local function field(owner, key, value)
        local old = owner[key]
        undo[#undo + 1] = function() owner[key] = old end
        owner[key] = value
    end
    local ok, err = xpcall(function() body(field) end, trace)
    for i = #undo, 1, -1 do undo[i]() end
    if not ok then error(err, 0) end
end
local function configure(options)
    Budget.endFrame()
    local settings = { initialMs = 6, minMs = 1, maxMs = 24, targetMs = 1000 / 60,
        reserveMs = 4, growAfter = 16, growMs = 0.25, dropFactor = 0.65, maxHours = 512,
        clock = function() return c.wall end }
    for k, v in pairs(options or {}) do settings[k] = v end
    Budget.configure(settings)
    c.lastStart = nil
end
local function nextFrame(dt)
    Budget.endFrame(); c.frame = c.frame + 1
    c.wall = c.lastStart and math.max(c.wall, c.lastStart + (dt or 1 / 60) * 1000)
        or c.wall + (dt or 1 / 60) * 1000
    c.lastStart = c.wall
    Budget.beginFrame(dt or 1 / 60, c.frame)
end
local function init(speed, year, month, day, hour)
    Budget.endFrame(); Work.shutdown(); Preparation.stop()
    Time.setBackpressure(function() return false end); Time.setHourAdvance(nil)
    Time.init({ DEFAULT_SPEED = speed or 3, START_YEAR = year or -770, START_MONTH = month or 1,
        START_DAY = day or 1, START_HOUR = hour or 0 })
end
local function case(name, fn)
    groups = groups + 1; print("[FrameBudgetProbe] CASE " .. name)
    init(); configure(); Work.configure(6, 256)
    fn()
    expect(not Work.isBusy() and not Preparation.isBusy(), "本组无作业残留")
    Budget.endFrame(); Time.setHourAdvance(nil); Time.setBackpressure(function() return false end)
    print("[FrameBudgetProbe] PASS " .. name)
end

local function budgetCases()
    case("同一现实Update不续杯/软限/慢升快降", function()
        nextFrame()
        local deadline = Budget.getStatus().deadlineMs
        c.wall = c.wall + 4
        near(Budget.timeLeft(), 2, "同一deadline剩余2ms")
        expect(not Budget.beginFrame(99, c.frame), "同frame begin幂等")
        same(Budget.getStatus().deadlineMs, deadline, "未重置deadline")
        c.wall = c.wall + 3
        expect(Budget.checkpoint("long.atomic"), "完整长单元只能事后发现超限")
        expect(not Budget.canStart(), "超限不再准入新事务")
        Budget.endFrame(); expect(not Budget.isActive(), "结束不泄漏active")
        Budget.beginFrame(0, c.frame); expect(not Budget.canStart(), "同帧重新打开仍旧deadline")
        nextFrame()
        near(Budget.getStatus().budgetMs, 6, "单次超时不快速连降预算")
        configure(); nextFrame()
        for _ = 1, 14 do nextFrame() end
        near(Budget.getStatus().budgetMs, 6, "不足连续16帧不升")
        nextFrame(); expect(Budget.getStatus().budgetMs > 6, "持续余量后才小步升")
        local before = Budget.getStatus().budgetMs
        nextFrame(3)
        near(Budget.getStatus().budgetMs, before, "后台孤立长间隔不惩罚或积债")
    end)
    case("可达16/22/33ms稳态/孤立冷峰/持续任务压力降与恢复", function()
        local function work(ms)
            c.wall = c.wall + ms
            Budget.checkpoint("synthetic.work")
        end
        for _, interval in ipairs({ 1000 / 60, 22, 1000 / 30 }) do
            configure(); nextFrame(interval / 1000)
            for _ = 1, 96 do
                work(Budget.getStatus().budgetMs)
                nextFrame(interval / 1000)
                local s = Budget.getStatus()
                expect(s.budgetMs >= 6, "稳定可达间隔不坠1ms " .. interval)
                expect(s.budgetMs <= math.min(24, interval * 0.40) + 0.000001, "预留显示窗口与24ms上限")
            end
            near(Budget.getStatus().cadenceMs, interval, "参考学习真实可达cadence")
            local before = Budget.getStatus().budgetMs
            work(1000); nextFrame(3)
            near(Budget.getStatus().budgetMs, before, "孤立冷峰/后台不连降")
            for _ = 1, 20 do work(Budget.getStatus().budgetMs); nextFrame(interval / 1000) end
            expect(Budget.getStatus().budgetMs >= before, "孤立峰后稳态不留永久惩罚")
        end
        configure(); nextFrame()
        for _ = 1, 12 do work(6); nextFrame() end
        local before = Budget.getStatus().budgetMs
        for _ = 1, 2 do work(Budget.getStatus().budgetMs); nextFrame(0.026) end
        near(Budget.getStatus().budgetMs, before, "前两压力样本不降")
        work(Budget.getStatus().budgetMs); nextFrame(0.026)
        local dropped = Budget.getStatus().budgetMs
        expect(dropped < before and dropped >= 1, "第三连续相对压力快降")
        for _ = 1, 7 do work(Budget.getStatus().budgetMs); nextFrame(0.026) end
        near(Budget.getStatus().budgetMs, dropped, "冷却不每帧连乘")
        for _ = 1, 160 do work(Budget.getStatus().budgetMs); nextFrame() end
        expect(Budget.getStatus().budgetMs > dropped and Budget.getStatus().budgetMs >= 6, "持续余量能慢升回基线预算")
        configure(); nextFrame()
        for _ = 1, 12 do work(6); nextFrame() end
        before = Budget.getStatus().budgetMs
        for _ = 1, 6 do
            work(20) -- 一个不可切的长原子，调低预算不能把它变短。
            nextFrame(0.040)
        end
        near(Budget.getStatus().budgetMs, before, "原子overrun不形成越小越罚螺旋")
        configure(); nextFrame()
        for _ = 1, 12 do work(6); nextFrame() end
        before = Budget.getStatus().budgetMs
        for _ = 1, 8 do
            work(2); c.wall = c.wall + 20 -- 非协作尾UI只在end记spent。
            nextFrame(0.040)
        end
        near(Budget.getStatus().budgetMs, before, "尾UI压力不单独惩罚任务预算")
    end)
    case("前六档目标/原dt/连续fractional不被wall预算夹掉", function()
        local rates = { 6, 12, 24, 48, 120, 240 }
        for index, rate in ipairs(rates) do
            init(index); configure(); nextFrame()
            c.wall = c.wall + 100
            local hours = 0
            Time.on("hour", function() hours = hours + 1 end)
            for _, dt in ipairs({ 0.001, 0.017, 0.25, 2.375, 9.0 }) do
                local complete, actual, real = Time.update(dt)
                expect(complete, "低档不因deadline挂起 " .. index)
                near(actual, dt * rate, "低档原需求小时 " .. index)
                near(real, dt, "低档原现实秒 " .. index)
            end
            local total = (0.001 + 0.017 + 0.25 + 2.375 + 9) * rate
            same(hours, math.floor(total + 0.0000001), "整点数量原值 " .. index)
            local i, _, observed = Time.getSpeed()
            same(i, index, "getSpeed序号不改"); same(observed, rate, "低档getSpeed原速率")
            same(Config.Time.SPEEDS[index].hoursPerSec, rate, "配置原值")
        end
    end)
    case("fresh零dt不推进/最高hook失败锁存/不重试/完整恢复清故障", function()
        init(7); configure(); nextFrame()
        local hooks = 0
        Time.setHourAdvance(function() hooks = hooks + 1 end)
        for _, dt in ipairs({ 0, -1 }) do
            local complete, hours, real = Time.update(dt)
            expect(complete, "fresh非正dt完整空操作")
            near(hours, 0, "fresh非正dt小时0"); near(real, 0, "fresh非正dt真实秒0")
        end
        same(hooks, 0, "空泵不能调用军事")
        same(Time.getState().hour, 0, "空泵不改日期")
        Budget.endFrame(); Time.update(0)
        same(Time.getState().hour, 0, "无活跃预算同步空泵也不改日期")
        nextFrame()
        Time.setHourAdvance(function() hooks = hooks + 1; error("BUDGET_EXPECTED_MILITARY_FAULT") end)
        local ok, err = pcall(Time.update, 0.1)
        expect(not ok and tostring(err):find("BUDGET_EXPECTED_MILITARY_FAULT", 1, true), "军事异常原样传播")
        expect(Time.isFailed() and Time.hasContinuation(), "异常保留故障与续点，不能保存半状态")
        expect(not pcall(require("save.SaveManager").collect, { _frameBudgetProbe = true }, Time.getState()),
            "故障后Save仍拒绝")
        local hour = Time.getState().hour
        Time.pause(); Time.resume(); Time.setSpeed(1)
        for _ = 1, 3 do
            local complete, hours, real = Time.update(99)
            expect(not complete, "故障不能通过新update自愈")
            near(hours, 0, "故障不再交军事"); near(real, 0, "故障不交real")
        end
        same(hooks, 1, "故障hook不重试")
        same(Time.getState().hour, hour, "故障日期不继续")
        Time.restore({ year = -770, month = 1, day = 1, hour = 0, speedIndex = 1, paused = false })
        expect(not Time.isFailed() and not Time.hasContinuation(), "完整restore清旧故障")
        Time.on("hour", function() error("BUDGET_EXPECTED_LISTENER_FAULT") end)
        ok, err = pcall(Time.update, 1 / 6)
        expect(not ok and tostring(err):find("BUDGET_EXPECTED_LISTENER_FAULT", 1, true), "普通小时监听故障也传播")
        expect(Time.isFailed() and Time.hasContinuation(), "普通监听异常同样不清半状态")
        Time.init(); expect(not Time.isFailed() and not Time.hasContinuation(), "新局init清旧故障与监听")
    end)
    case("最高可快可慢/同帧重复无债/一天24小时/同帧多日", function()
        init(7); configure()
        local cost, hours, days = 0.25, 0, 0
        Time.on("hour", function() hours = hours + 1; c.wall = c.wall + cost end)
        Time.on("day", function() days = days + 1 end)
        nextFrame()
        local done, fast = Time.update(1 / 60)
        expect(done and fast >= 20, "轻事务最高高于旧8小时每帧")
        local _, _, rate = Time.getSpeed(); expect(rate > 480, "动态number可快于480")
        local count = hours; Time.update(10000); same(hours, count, "同现实帧不再最高推进")
        cost = 5; nextFrame(); local _, slow = Time.update(1 / 60)
        expect(slow <= 2 and slow < fast, "重事务最高可明显慢于旧目标")
        cost = 0; nextFrame(30); local _, capped = Time.update(30)
        expect(capped <= Budget.maxHours(), "后台恢复无无限追债")
        expect(days >= 2, "一个真实帧可完整多天")
        local _, _, day, hour = Time.getTime()
        same((day - 1) * 24 + hour, hours, "24小时一天无丢时")
        nextFrame(); local _, next = Time.update(1 / 60)
        expect(next <= Budget.maxHours(), "下一帧没有30秒留下的债")
    end)
    case("pause/speed change/最高不足余量/旧存档六字段", function()
        init(7); configure(); nextFrame(); c.wall = c.wall + 9
        local complete, hours, real = Time.update(999)
        expect(complete, "无余量不留最高续点"); near(hours, 0, "无推进小时0"); near(real, 0, "无推进real0")
        Time.pause(); nextFrame(); local _, paused = Time.update(1); near(paused, 0, "暂停不跑")
        Time.setSpeed(6); Time.resume(); local _, lower = Time.update(0.0125); near(lower, 3, "切回第6仍240目标")
        local saved = Time.getState()
        local count = 0; for _ in pairs(saved) do count = count + 1 end
        same(count, 6, "存档字段仍6个不写budget/续点/observed")
        init(1); Time.update(0.5 / 6); Time.setSpeed(7); configure({ maxHours = 1 }); nextFrame()
        local _, switchHours = Time.update(0.1)
        near(switchHours, 0.5, "低档切最高只补半小时，不重交上帧fraction")
        same(Time.getState().hour, 1, "切最高仍准确整点")
        Time.restore({ year = -1, month = 12, day = 30, hour = 23, speedIndex = 7, paused = true })
        same(Time.getState(), { year = -1, month = 12, day = 30, hour = 23, speedIndex = 7, paused = true }, "旧索引7档可读")
        expect(type(select(3, Time.getSpeed())) == "number", "刚restore最高getSpeed仍number")
    end)
end

local function continuationCases()
    case("year/month/day/hour监听续点/税一次/最高月结后结束", function()
        init(7, -1, 12, 30, 23); configure(); nextFrame()
        local order, taxes = {}, 0
        local function mark(s) order[#order + 1] = s end
        Time.on("year", function() mark("year") end)
        Time.on("month", function()
            mark("month.before")
            Work.start("budget.month", function()
                taxes = taxes + 1; Work.checkpoint("tax.complete", true)
            end)
        end)
        Time.on("month", function() mark("month.after") end)
        Time.on("day", function() mark("day") end)
        Time.on("hour", function() mark("hour") end)
        local military = 0
        Time.setHourAdvance(function(hours) military = military + hours end)
        expect(not Time.update(0.1), "月界保存监听续点")
        same(table.concat(order, ","), "year,month.before", "未越过月结")
        nextFrame(); Work.pump(); expect(Work.isPending(), "第一税事务让出仍busy")
        same(taxes, 1, "税只扣一次")
        Time.update(1000); same(taxes, 1, "busy dt不消费不重税")
        nextFrame(); Work.pump(); expect(not Work.isPending(), "完整月结完成")
        expect(Time.update(0), "恢复month剩余监听")
        same(table.concat(order, ","), "year,month.before,month.after,day,hour", "跨年原序")
        same(military, 1, "最高月结hour只军事一次")
        same(Time.getState().year, 0, "负年到0兼容")
        same(Time.getState().hour, 0, "月界hour完成后最高停止")
        Work.release(); same(taxes, 1, "解锁没有重复税")
    end)
    case("低档日界背压保原需求/暂停切速/等待dt不补/多月原锁", function()
        init(1, -770, 1, 1, 23); configure(); nextFrame()
        local blocked, days = false, 0
        Time.setBackpressure(function() return blocked end)
        Time.on("day", function() days = days + 1; blocked = true end)
        expect(not Time.update(2 / 6), "日界到期待办挂原协程")
        same(Time.getState().hour, 0, "仅停日界不越到1点")
        expect(not pcall(require("save.SaveManager").collect, { _frameBudgetProbe = true }, Time.getState()),
            "有历法剩余需求时拒绝保存，不能丢续点写半档")
        Time.pause(); expect(not Time.update(50), "暂停不继续原剩余")
        Time.setSpeed(6); blocked = false; Time.resume()
        local complete, hours, real = Time.update(999)
        expect(complete, "背压清后续原需求")
        near(hours, 2, "仍原6速率的2小时而非新240×999")
        near(real, 2 / 6, "仍原现实秒而非等待999")
        same(Time.getState().hour, 1, "原dt完整后恰1点")
        same(days, 1, "日回调不重发")
        init(1, -1, 12, 30, 23); configure(); nextFrame()
        local months, tax = 0, 0
        Time.on("month", function()
            months = months + 1; Work.start("longdt.month", function() tax = tax + 1; Work.checkpoint("tax", true) end)
        end)
        local complete2, h, r = Time.update(721.25 / 6)
        expect(not complete2, "长dt首月挂起")
        for _ = 1, 20 do
            if complete2 then break end
            nextFrame(); Work.pump()
            if not Work.isPending() then complete2, h, r = Time.update(0) end
        end
        expect(complete2, "锁内跨多月保完整原dt最终完成")
        near(h, 721.25, "长dt不夹"); near(r, 721.25 / 6, "长real不夹")
        same(months, 2, "两次真实月回调"); same(tax, 2, "每月税一次")
        Work.release()
        local _, fractional = Time.update(0.75 / 6 + 0.0000001)
        near(fractional, 0.7500006, "剩余fractional不重放")
        same(Time.getState().hour, 1, "跨月小时余数保留")
    end)
    case("低档fractional日界分份/跨2日/暂停恢复/无双推进", function()
        init(1, -770, 1, 1, 23); configure(); nextFrame()
        local _, previous = Time.update(0.5 / 6)
        near(previous, 0.5, "前帧fractional已提交")
        local calls, blocked = {}, false
        Time.setHourAdvance(function(hours, real) calls[#calls + 1] = { hours = hours, real = real } end)
        Time.setBackpressure(function() return blocked end)
        Time.on("day", function() blocked = true end)
        expect(not Time.update(25.25 / 6), "当前dt跨第一日需背压")
        same(#calls, 1, "yield前同步到日界一次")
        near(calls[1].hours, 0.5, "不重交上帧0.5fraction")
        near(calls[1].real, 0.5 / 6, "首份real按原rate")
        Time.pause(); local _, paused = Time.update(100)
        near(paused, 0, "暂停不交剩余")
        same(#calls, 1, "暂停无新军时")
        blocked = false; Time.resume(); nextFrame()
        expect(not Time.update(999), "续原dt又到第二日，只排一次新due")
        same(#calls, 2, "第二日军事同步后才对外")
        near(calls[2].hours, 24, "两日之间恰24小时")
        blocked = false; nextFrame()
        local done, tail, real = Time.update(888)
        expect(done, "第二次背压后原dt完整结束")
        near(tail, 0.75, "最后fractional只交剩余")
        near(calls[1].hours + calls[2].hours + tail, 25.25, "累计军时等原dt需求")
        near(calls[1].real + calls[2].real + real, 25.25 / 6, "累计real等原dt")
        same(Time.getState().day, 3, "两天不重放日监听")
        same(Time.getState().hour, 0, "最后fractional不到整点")
    end)
    case("月结与开局泵共享deadline/不可同帧重复/同步接口保留", function()
        nextFrame(); c.wall = c.wall + 4
        local units = 0
        Work.start("shared", function()
            for _ = 1, 4 do units = units + 1; c.wall = c.wall + 1; Work.checkpoint("shared.unit") end
        end)
        Work.pump(); same(units, 2, "先前4ms也计同deadline")
        Work.pump(); same(units, 2, "同帧重复泵不能续杯")
        nextFrame(); Work.pump(); expect(not Work.isPending(), "下一帧完整完成")
        Work.release()
        local start = 0
        Preparation.start("shared.start", function()
            for _ = 1, 4 do start = start + 1; c.wall = c.wall + 1; Preparation.checkpoint("shared.start.unit") end
        end)
        nextFrame(); c.wall = c.wall + 5
        Preparation.pump(); same(start, 1, "开局也只剩1ms不另发6ms")
        Preparation.pump(); same(start, 1, "开局同帧不重泵")
        nextFrame(); Preparation.pump(); expect(not Preparation.isBusy(), "开局完整后才解锁")
        Budget.endFrame()
        Work.checkpoint("sync", true); Preparation.checkpoint("sync", true)
        expect(not Work.isBusy() and not Preparation.isBusy(), "无作业同步checkpoint零副作用")
    end)
end

local function frameCases()
    case("真实FrameLoop低档fractional/最高军时与现实秒/背压/失败finally", function()
        patch(function(field)
            local deps = {}
            for i = 1, 100 do
                local name, value = debug.getupvalue(Frame.setDeps, i)
                if name == "deps" then deps = value; break end
            end
            expect(type(deps) == "table", "获取真实装配依赖")
            local army, battles, aiCalls = {}, {}, 0
            local blocked = false
            local gs = { playerFactionId = 1, getRecentMessages = function() return {} end }
            local injected = {
                GameState = gs, TimeSystem = Time, GameUI = { isActMode = function() return false end,
                    isPeaceDialogVisible = function() return false end, isEventAutoPopup = function() return false end,
                    updatePendingEvent = function() end, update = function() end },
                MilitarySystem = { updateArmies = function(_, h, r) army[#army + 1] = { hours = h, real = r }; c.wall = c.wall + 0.2 end,
                    processBattles = function(_, h) battles[#battles + 1] = h; c.wall = c.wall + 0.2 end },
                StaggeredAI = { isFailed = function() return false end, hasDueBacklog = function() return blocked end,
                    pump = function() aiCalls = aiCalls + 1 end },
                MusicManager = { update = function() end }, MainMenu = { update = function() end },
                ScenarioEditor = {}, ExitActMode = function() end, OffscreenHarness = { run = function() end },
                getPhase = function() return "playing" end, getGameUIPanel = function() return false end,
            }
            for k, v in pairs(injected) do field(deps, k, v) end
            field(require("core.PlayerContext"), "sync", function() end)
            field(require("ui.UIPanelHost"), "refresh", function() end)
            field(require("systems.EventSystem"), "getPendingList", function() return {} end)
            local function wire() Frame.setDeps({}) end
            local function frame(dt)
                Budget.endFrame(); c.frame = c.frame + 1; c.wall = c.wall + 1000 / 60
                Frame.handleUpdate("Update", { TimeStep = { GetFloat = function() return dt end } })
            end
            init(1); configure(); wire(); frame(0.01)
            same(#army, 1, "低档每帧一次军事"); near(army[1].hours, 0.06, "低档fractional仍平滑"); near(army[1].real, 0.01, "原real")
            init(7); configure(); wire(); army, battles = {}, {}
            frame(0.1)
            expect(#army > 1, "最高同帧多个hour军事")
            local h, r = 0, 0
            for i, call in ipairs(army) do
                near(call.hours, 1, "每次恰一游戏hour"); h, r = h + call.hours, r + call.real
                near(call.real, i == 1 and 0.1 or 0, "仅首hour给real")
            end
            near(r, 0.1, "最高本帧累计real不重复"); same(#battles, #army, "战斗逐hour同步")
            same(Time.getState().hour, h % 24, "历法与军时完全一致")
            blocked = true; local old = #army; frame(100); same(#army, old, "无推进不注入realSeconds")
            blocked = false
            local original = deps.MainMenu
            field(deps, "MainMenu", { update = function() error("BUDGET_EXPECTED_FRAME_FAULT") end })
            local ok, err = pcall(function() frame(1 / 60) end)
            expect(not ok and tostring(err):find("BUDGET_EXPECTED_FRAME_FAULT", 1, true), "异常不假成功")
            expect(not Budget.isActive(), "FrameLoop异常finally关闭active")
            deps.MainMenu = original
            expect(aiCalls >= 3, "AI在历法前非busy pump")
        end)
    end)
    case("真实Military续路最低现实秒门槛不重复整帧dt", function()
        patch(function(field)
            local Military = require("systems.MilitarySystem")
            field(Military, "canPassThrough", function() return true end)
            local limit = Config.Military.MIN_MARCH_REAL_SEC
            expect(type(limit) == "number" and limit > 0, "读取真实最低现实秒配置")
            local army = { factionId = 1, from = 1, to = 2, totalHours = 1, progress = 0,
                realElapsed = 0, size = 10, routePath = { 2, 3, 4 } }
            local gs = { armies = { army }, factions = { [1] = { id = 1 } }, provinces = {
                [1] = { id = 1, ownerId = 1 }, [2] = { id = 2, ownerId = 1 },
                [3] = { id = 3, ownerId = 1 }, [4] = { id = 4, ownerId = 1 } } }
            Military.updateArmies(gs, 1, limit)
            same(army.to, 3, "首段真实到达并续路")
            near(army.realElapsed, 0, "续路重置真实秒")
            for _ = 1, 512 do Military.updateArmies(gs, 1, 0) end
            same(army.to, 3, "同帧后续hour不给real，不能多跳瞬移")
            near(army.realElapsed, 0, "不会每hour吃一次原dt")
        end)
    end)
end

function Start()
    assert(not Work.isBusy() and not Preparation.isBusy(), "必须独立入口，拒绝玩家半世界")
    local ok, err = xpcall(function()
        patch(function(field)
            field(_G, "time", { GetFrameNumber = function() return c.frame end, GetElapsedTime = function() return c.wall / 1000 end })
            field(os, "clock", function() return c.cpu / 1000 end)
            field(_G, "File", function() error("FrameBudgetProbe禁止玩家文件IO") end)
            budgetCases(); continuationCases(); frameCases()
        end)
    end, trace)
    Budget.endFrame(); Work.shutdown(); Preparation.stop()
    Time.setBackpressure(function() return false end); Time.setHourAdvance(nil); Time.init()
    Work.configure(6, 256); Budget.configure()
    if not ok then error(err, 0) end
    print(string.format("[FrameBudgetProbe] ALL PASS %d组 %d断言（合成时钟逻辑；非硬件性能/实机验收）", groups, checks))
end
