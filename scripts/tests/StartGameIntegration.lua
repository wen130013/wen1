-- 真实main开局集成；沿用MonthPerfBenchmark/MonthBarrierProbe/ConversationIntegration模板。
-- 独立进程 SHOT_MODE=1；默认必须走生产异步StartGame，逐真实Update泵到完整就绪。
-- INTEGRATION_START_SYNC=1：仅显式同步正确性对照，绝不是生产开局/手机性能数据。
-- INTEGRATION_START_ORDER=1：仅测试固定pairs控制跨进程顺序；数组不排序，不作性能依据。
-- STATE分别输出完整saved(只去saved_at)、messages(只去现实time)、random及独立phaseUI。
-- 不调用玩家槽/网络API，不更改地图、生产模块或存档格式；断言失败交给外部验证器。
-- INTEGRATION_START_SELECT=1 + SHOT_SELECT=0：真实随机角色/开始按钮回调，非真触摸。
-- 先等待真实预热terminal；记录选页Start到ready全流程，不把搬动等待冒称优化。
local synchronous = os.getenv("INTEGRATION_START_SYNC") == "1"
local selectMode = os.getenv("INTEGRATION_START_SELECT") == "1"
local ordered = os.getenv("INTEGRATION_START_ORDER") == "1"
local seed = math.floor(tonumber(os.getenv("INTEGRATION_START_SEED") or "20261101") or 20261101)
local maxFrames = tonumber(os.getenv("INTEGRATION_START_MAX_FRAMES") or "1800") or 1800
local rawPairs, rawRandom = pairs, math.random
---@type function[]
local undo = {}
local function replace(owner, key, value)
    local old = owner[key]
    undo[#undo + 1] = function() owner[key] = old end
    owner[key] = value
end
local function restore()
    for i = #undo, 1, -1 do undo[i]() end
    undo = {}
end
if ordered then
    replace(_G, "pairs", function(t)
        local mt = getmetatable(t)
        if mt and mt.__pairs then return rawPairs(t) end
        local keys = {}
        for k in rawPairs(t) do
            if type(k) ~= "number" and type(k) ~= "string" then return rawPairs(t) end
            keys[#keys + 1] = k
        end
        table.sort(keys, function(a, b)
            if type(a) ~= type(b) then return type(a) < type(b) end
            return a < b
        end)
        local i = 0
        return function()
            i = i + 1
            local key = keys[i]
            if key ~= nil then return key, t[key] end
        end
    end)
end
local randomTrace = {}
replace(math, "random", function(...)
    -- 恰好转发一次；不抽探针random、不为每帧重新seed，也不把返回值替换为假随机。
    local result = table.pack(rawRandom(...))
    randomTrace[#randomTrace + 1] = { n = select("#", ...), args = { ... },
        returns = { table.unpack(result, 1, result.n) }, count = result.n }
    return table.unpack(result, 1, result.n)
end)
math.randomseed(seed)
require("main")
local gameStart, gameStop, gameUpdate = Start, Stop, HandleUpdate
local productionStartGame = StartGame
local UI = require("urhox-libs/UI")
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Work = require("core.MonthWork")
local Preparation = require("core.StartPreparation")
local Bootstrap = require("systems.GameBootstrap")
local Character = require("systems.CharacterSystem")
local Context = require("core.PlayerContext")
local Save = require("save.SaveManager")
local GameUI = require("ui.GameUI")
local Host = require("ui.UIPanelHost")
local Monthly = require("systems.MonthlyTick")
local Military = require("systems.MilitarySystem")
local Preload = require("core.StartPreload")
local StaggeredAI = require("systems.StaggeredAI")
local mode = synchronous and "explicit-sync-comparison-NOT-production-performance" or "production-async"
local expectedFactionId = 2
---@type number, number
local flowCpuStart, flowWallStart = 0, 0
local flowMarks = {}
local preloadTerminal = {}
local flowTiming = {}
local selectedRandomCalls = 0
---@type Widget|nil
local selectRoot = nil
local function markFlow(label)
    if not selectMode then return end
    flowMarks[label] = { cpuMs = (os.clock() - flowCpuStart) * 1000,
        wallMs = Preparation.wallClock() - flowWallStart, frame = time:GetFrameNumber() }
end
local frames, checks, busyChecks, stableFrames = 0, 0, 0, 0
local stage, failed, done = "not-started", false, false
local shotZoomLogged = false
local initialDueFrames, boundaryDueFrames = 0, 0
local pendingMonthBoundary = false
local counts = { startRequests = 0, worldInit = 0, buildSteps = 0, uiCreate = 0,
    overlays = 0, characterInit = 0, ensureCalls = 0, monthlyRequests = 0,
    monthlyCompleted = 0, economy = 0, forbiddenIO = 0, forbiddenConsumer = 0, uiAction = 0,
    gameRootCommits = 0, deferredRootChecks = 0, mddChecks = 0 }
local steps, stepOrder = {}, {}
local rawUISetRoot = UI.SetRoot
local overlaysCompleted = false
---@type Widget|nil
local preparationRoot = nil
local preparationRootCaptured = false
---@type table<string, any>
local readyDate, readyCounts, readySaved, resultSummary = {}, {}, {}, {}
local readyRandomCount, readyCharacterNextId = 0, 0
local monthBoundary, monthAfter = {}, {}
local oldProbeAction = Host.actions.start_integration_probe
local probeInstalled = false
local function encode(value) return cjson.encode(value) end
local function copy(value) return cjson.decode(encode(value)) end
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function expect(ok, why)
    checks = checks + 1
    assert(ok, "[StartGameIntegration] " .. tostring(why))
end
local function firstDiff(a, b, path)
    path = path or "$"
    if type(a) ~= type(b) then return path .. " type=" .. type(a) .. "/" .. type(b) end
    if type(a) ~= "table" then
        if a ~= b then return path .. " value=" .. tostring(a) .. "/" .. tostring(b) end
        return nil
    end
    for k, v in pairs(a) do
        local found = firstDiff(v, b[k], path .. "." .. tostring(k))
        if found then return found end
    end
    for k in pairs(b) do if a[k] == nil then return path .. " extra=" .. tostring(k) end end
    return nil
end
local function equal(a, b, why)
    local difference = firstDiff(a, b)
    expect(difference == nil, why .. (difference and ("；首差异 " .. difference) or ""))
end
local function date()
    local y, m, d, h = Time.getTime()
    return { year = y, month = m, day = d, hour = h }
end
local function phaseUI()
    local root = UI.GetRoot()
    local panel = GameUI.refs.rootPanel
    local attached = false
    ---@type Widget|nil
    local cursor = panel
    while cursor do
        if cursor == root then attached = true; break end
        cursor = cursor.parent
    end
    return { main = _G.__getPhase(), world = GS.phase, rootId = root and root.props.id,
        gameRoot = root ~= nil and root.props.id == "gameRoot", panelAttached = attached,
        input = UI.IsAutoEventsInputEnabled(), update = UI.IsAutoEventsUpdateEnabled(),
        render = UI.IsAutoEventsRenderEnabled(), host = Host.current(),
        playerCharacterId = GS.playerCharacterId, playerFactionId = GS.playerFactionId }
end
local function saved()
    local data = copy(Save.collect(GS, Time.getState()))
    data.saved_at = nil -- 唯一存档豁免：现实保存时间；不删任何业务/流水字段。
    return data
end
local function emitState(label)
    local messages = copy(GS.messages)
    for _, message in ipairs(messages) do message.time = nil end
    print("[StartGameIntegration] STATE " .. encode({ point = label, mode = mode,
        seed = seed, ordered = ordered, saved = saved(), messages = messages,
        random = randomTrace, phaseUI = phaseUI() }))
end
local function traceback(err) return debug.traceback(tostring(err), 2) end
local function checked(fn)
    if failed then return end
    local ok, err = xpcall(fn, traceback)
    if not ok then
        failed = true
        print("[StartGameIntegration] RESULT " .. encode({ ok = false, mode = mode,
            stage = stage, frames = frames, checks = checks, busyChecks = busyChecks,
            counts = counts, preparation = Preparation.getStatus(), error = tostring(err) }))
        error(err, 0)
    end
end
local function wrap(owner, key, before, after)
    local raw = assert(owner[key], "缺少真实接口 " .. key) --[[@as function]]
    replace(owner, key, function(...)
        local token = before and before(...)
        local result = table.pack(raw(...))
        if after then after(token) end
        return table.unpack(result, 1, result.n)
    end)
end
local function assertDeferredRoot(where)
    if not Preparation.isBusy() or not overlaysCompleted then return end
    counts.deferredRootChecks = counts.deferredRootChecks + 1
    local newRoot = _G.__getUiRoot()
    expect(newRoot ~= nil and newRoot.props.id == "gameRoot", where .. "：新游戏树必须已构建")
    expect(UI.GetRoot() ~= newRoot, where .. "：六步未完成时新游戏树不能被Render观察")
    if preparationRootCaptured then
        expect(UI.GetRoot() == preparationRoot, where .. "：准备期间保持旧安全树")
    end
end
local function installObservers()
    -- 只观察真实实现，不替换建局、月结、人物、UI或军事业务。
    replace(UI, "SetRoot", function(root)
        if root and root.props.id == "gameRoot" then
            expect(Preparation.isBusy() and Preparation.isOwner(), "新游戏根只能在持锁owner提交")
            equal(stepOrder, { 1, 2, 3, 4, 5, 6 }, "新根提交前六步必须完整结束")
            expect(_G.__getPhase() == "preparing" and GS.phase == "preparing", "SetRoot提交前还不可playing")
            counts.gameRootCommits = counts.gameRootCommits + 1
            expect(counts.gameRootCommits == 1, "新游戏根只能发布一次")
        end
        return rawUISetRoot(root)
    end)
    wrap(GS, "init", function() counts.worldInit = counts.worldInit + 1 end)
    wrap(GameUI, "create", function() counts.uiCreate = counts.uiCreate + 1 end)
    wrap(_G, "BuildGameOverlays", function() counts.overlays = counts.overlays + 1 end, function()
        overlaysCompleted = true
        assertDeferredRoot("step5构建覆盖层完成")
    end)
    wrap(Character, "ensureInit", function(g)
        counts.ensureCalls = counts.ensureCalls + 1
        return g._charactersReady ~= true
    end, function(wasUnready)
        if wasUnready then counts.characterInit = counts.characterInit + 1 end
    end)
    local buildSteps = Bootstrap.buildSteps
    replace(Bootstrap, "buildSteps", function(...)
        counts.buildSteps = counts.buildSteps + 1
        local list = buildSteps(...)
        expect(#list == 6, "真实Bootstrap必须有六步")
        for i, entry in ipairs(list) do
            local index, fn = i, entry.fn
            entry.fn = function(...)
                steps[index] = (steps[index] or 0) + 1
                expect(steps[index] == 1, "建局步骤被重复执行 " .. index)
                if index == 6 then assertDeferredRoot("step6进入前") end
                local result = table.pack(fn(...))
                if index >= 5 then assertDeferredRoot("step" .. index .. "完成但尚未提交") end
                stepOrder[#stepOrder + 1] = index
                return table.unpack(result, 1, result.n)
            end
        end
        return list
    end)
    for _, item in ipairs({ { Context, "sync" }, { GameUI, "update" },
        { Military, "updateArmies" }, { Military, "processBattles" } }) do
        wrap(item[1], item[2], function()
            if Preparation.isBusy() and not Preparation.isOwner() then
                counts.forbiddenConsumer = counts.forbiddenConsumer + 1
                error("准备中的非owner消费者穿透：" .. item[2], 0)
            end
        end)
    end
    -- install()把request当时的函数值挂到OnNewMonth；观察真实全局监听入口，不能只patch导出漏计。
    wrap(_G, "OnNewMonth", function() counts.monthlyRequests = counts.monthlyRequests + 1 end)
    wrap(Monthly, "onNewMonth", nil, function() counts.monthlyCompleted = counts.monthlyCompleted + 1 end)
    wrap(require("systems.EconomySystem"), "processMonth", function() counts.economy = counts.economy + 1 end)
    -- 防御测试误配：任何玩家槽API都在碰File/最近槽/迁移标记之前立即失败。
    -- 本专项不以调用saveToSlot来测拒绝；busy只调用纯内存collect和ContinueGame({})。
    for _, key in ipairs({ "save", "saveToSlot", "load", "loadSlot", "deleteSlot", "setLastSlot" }) do
        replace(Save, key, function()
            counts.forbiddenIO = counts.forbiddenIO + 1
            error("StartGameIntegration禁止玩家槽API：" .. key, 0)
        end)
    end
    Host.actions.start_integration_probe = function() counts.uiAction = counts.uiAction + 1 end
    probeInstalled = true
    replace(_G, "StartGame", function(...)
        counts.startRequests = counts.startRequests + 1
        if selectMode then
            expectedFactionId = select(1, ...)
            expect(type(expectedFactionId) == "number", "真实选择按钮必须提交有效国家ID")
        end
        return productionStartGame(...)
    end)
end
local function assertSingleInit()
    expect(counts.worldInit == 1 and counts.buildSteps == 1, "世界/步骤列表必须只初始化一次")
    expect(counts.uiCreate == 1 and counts.overlays == 1, "真实UI只能创建一次")
    expect(counts.gameRootCommits == 1 and counts.deferredRootChecks >= 4,
        "新游戏根应在六步后一次提交，且实际检查step5/step6未提前挂根")
    expect(counts.characterInit == 1, "人物ready早退不能被误报为第二次完整造人")
    equal(stepOrder, { 1, 2, 3, 4, 5, 6 }, "六步完成原序且一次")
    for i = 1, 6 do expect(steps[i] == 1, "第" .. i .. "步完成次数") end
    expect(counts.forbiddenConsumer == 0 and counts.forbiddenIO == 0, "消费者/玩家槽不能穿透")
end
local function busyGuards()
    busyChecks = busyChecks + 1
    expect(Preparation.isBusy() and not Preparation.isOwner() and not Preparation.canMutate(),
        "busy调用者必须是无权限外部而非owner")
    expect(_G.__getPhase() == "preparing" and GS.phase ~= "playing", "半世界不得提前playing")
    assertDeferredRoot("真实busy帧")
    expect(not UI.IsAutoEventsInputEnabled() and not UI.IsAutoEventsUpdateEnabled()
        and UI.IsAutoEventsRenderEnabled(), "准备锁只停输入/Update，Render保留")
    local beforeDate, beforePhase, beforeRoot = Time.getState(), _G.__getPhase(), UI.GetRoot()
    local beforeId, beforeFaction, beforeView = GS.playerCharacterId, GS.playerFactionId, GS.viewFactionId
    local beforeEpoch = Context.getBindingEpoch(GS)
    local beforeRandom, beforeInit, beforeCharacter = #randomTrace, counts.worldInit, counts.characterInit
    local beforeHost = Host.current()
    expect(productionStartGame(2) == false, "busy重复StartGame应拒绝")
    expect(ShowMainMenu() == false, "busy回主菜单应拒绝")
    expect(ContinueGame({}) == false, "busy内存读档应在读槽/初始化前拒绝")
    expect(Time.update(99999) == false, "busy直接Time.update应拒绝且不积攒dt")
    expect(not pcall(Save.collect, GS, Time.getState()), "busy纯内存collect不能输出半档")
    expect(Context.bind(GS, nil) == false, "busy切旁观应拒绝，不靠不存在的人物假阳性")
    Host.dispatch("start_integration_probe", nil, "integration_busy")
    expect(Host.open("realm_overview") == false, "busy声明式UI打开应拒绝")
    expect(counts.uiAction == 0, "busyUI动作不得触发真实动作回调")
    equal(Time.getState(), beforeDate, "拒绝操作不得改变日期/暂停/速度")
    expect(_G.__getPhase() == beforePhase and UI.GetRoot() == beforeRoot and Host.current() == beforeHost,
        "拒绝操作不得换phase/UI根/面板")
    expect(GS.playerCharacterId == beforeId and GS.playerFactionId == beforeFaction
        and GS.viewFactionId == beforeView and Context.getBindingEpoch(GS) == beforeEpoch,
        "拒绝换人不能修改身份或epoch")
    expect(#randomTrace == beforeRandom and counts.worldInit == beforeInit
        and counts.characterInit == beforeCharacter, "拒绝入口不得消费随机或二次初始化")
end
local function enterReady()
    expect(not Preparation.isBusy() and not Preparation.isFailed(), "必须完整解锁才就绪")
    expect(Preparation.getLastStatus().status == "finished", "开局必须有真实finished记录")
    expect(not StaggeredAI.hasDueBacklog(GS) and not StaggeredAI.isFailed(GS),
        "真实初月当日AI及refresh完整完成后才采ready")
    local p = phaseUI()
    expect(p.main == "playing" and p.world == "playing" and p.gameRoot and p.panelAttached,
        "就绪需真实playing、gameRoot与根层GameUI，不能只看人物ID")
    -- 无人物模式（模组 100007 关闭）：没有主角是**正确行为**，
    --   此时只要求"玩家国家 = 按钮提交的国家"。
    local peopleOn = true
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function" then
            peopleOn = Features.on("people")
        end
    end
    if peopleOn then
        expect(Context.getPerson(GS) ~= nil and GS.playerCharacterId ~= nil and GS.playerFactionId == expectedFactionId,
            "真实开局必须有当前主角与实际按钮提交的所选势力")
    else
        -- 无人物模式（模组 100007 关闭）：没有主角是正确行为。
        --   此时"玩家控制的国家"由 playerFactionIdDirect 承载。
        expect(GS.playerCharacterId == nil and GS.playerFactionIdDirect == expectedFactionId,
            "无人物开局：不应有主角，玩家国家 = 按钮提交的那个")
    end
    expect(p.input == true and p.update == true and p.render == true, "开局完成必须恢复输入/Update/Render")
    assertSingleInit()
    local profileCounts = {}
    for _, entry in ipairs(Bootstrap.getLastProfile()) do
        expect(entry.ok == true, "Bootstrap计时中存在失败步骤")
        local index = entry.label:match("^step%.(%d+) ")
        if index then profileCounts[index] = (profileCounts[index] or 0) + 1 end
    end
    for i = 1, 6 do expect(profileCounts[tostring(i)] == 1, "六步真实profile缺失/重复 " .. i) end
    -- 截图工具用：就绪后按环境变量设置地图缩放（不影响生产逻辑）。
    do
        local zim = os.getenv and tonumber(os.getenv("SHOT_MAP_ZOOM") or "")
        if zim then
            local getter = _G.__getMapWidget
            local w = getter and getter()
            if w then
                w.zoom, w.targetZoom = zim, zim
                print(string.format("[MapShot] zoom 设为 %.2f", zim))
            end
        end
    end
    Host.dispatch("start_integration_probe", nil, "integration_ready")
    expect(counts.uiAction == 1, "就绪后同一UI动作必须恢复，排除未接线导致的拒绝假阳性")
    markFlow("ready")
    if selectMode then
        local finished = Preparation.getLastStatus()
        flowTiming = { marks = flowMarks, preload = preloadTerminal,
            selectedFactionId = expectedFactionId, selectionRandomCalls = selectedRandomCalls,
            fullFlowCpuMs = flowMarks.ready.cpuMs, fullFlowWallMs = flowMarks.ready.wallMs,
            selectPageBuildCpuMs = flowMarks.selectReturned.cpuMs,
            selectPageBuildWallMs = flowMarks.selectReturned.wallMs,
            pageToClickCpuMs = flowMarks.clickBefore.cpuMs - flowMarks.selectReturned.cpuMs,
            pageToClickWallMs = flowMarks.clickBefore.wallMs - flowMarks.selectReturned.wallMs,
            preloadWaitCpuMs = flowMarks.preloadTerminal.cpuMs - flowMarks.selectionReturned.cpuMs,
            preloadWaitWallMs = flowMarks.preloadTerminal.wallMs - flowMarks.selectionReturned.wallMs,
            clickReturnCpuMs = flowMarks.clickReturned.cpuMs - flowMarks.clickBefore.cpuMs,
            clickReturnWallMs = flowMarks.clickReturned.wallMs - flowMarks.clickBefore.wallMs,
            clickToPreparedCpuMs = flowMarks.prepared.cpuMs - flowMarks.clickBefore.cpuMs,
            clickToPreparedWallMs = flowMarks.prepared.wallMs - flowMarks.clickBefore.wallMs,
            preparationOwnerCpuMs = finished.cpuMs, preparationWallMs = finished.wallMs,
            buttonCallbacksNotPhysicalTouch = true, gpuReadyClaim = false, performanceClaim = false }
        print("[StartGameIntegration] TIMING " .. encode(flowTiming))
    end
    readyDate, readyCounts, readySaved = date(), copy(counts), saved()
    readyRandomCount, readyCharacterNextId = #randomTrace, Character._nextId
    emitState("ready")
    stage = "stable-ready"
end
local function missingDepsCallbacks()
    -- 只替换公开MDD检查/显示及只读GetRoot视图；不弹下载、不换地图、不调用有效onProceed。
    -- generation/root/pack/consumed判断均仍执行真实main闭包；所有临时守卫finally恢复。
    local MDD = require("ui.MissingDepsDialog")
    local Pack = require("data.MapPack")
    local realRoot, realPack = UI.GetRoot(), Pack.activeId
    local otherRoot = UI.Panel { id = "startIntegrationStaleRoot", pointerEvents = "none" }
    local viewedRoot = realRoot
    local rawCollect, rawShow, rawGetRoot, rawMenu = MDD.collect, MDD.show, UI.GetRoot, _G.ShowMainMenu
    local before, randomCount, nextId = saved(), #randomTrace, Character._nextId
    local calls, menuCalls, captured = 0, 0, {}
    local ok, err = xpcall(function()
        MDD.collect = function()
            calls = calls + 1
            return { isEmpty = false, maps = {}, mods = {} }
        end
        MDD.show = function(opts) captured[#captured + 1] = opts end
        UI.GetRoot = function() return viewedRoot end
        -- 唯一有效消费选择onExit；局部替身只计数，不切主菜单/世界/真正UI树。
        rawset(_G, "ShowMainMenu", function() menuCalls = menuCalls + 1; return true end)
        local function capture()
            local count = #captured
            productionStartGame(2)
            expect(#captured == count + 1, "每次新begin必须重新检查缺依赖，不能泄漏guard")
            local opts = assert(captured[#captured], "MDD.show未捕获配置") --[[@as table<string, any>]]
            expect(opts.root == viewedRoot, "MDD必须捕获实际UI.GetRoot而非main过期根")
            expect(not Preparation.isBusy(), "仅缺依赖检查不得排队或消耗新世界")
            return opts
        end
        local function reject(opts, why)
            expect(opts.onProceed() == false, why .. "：旧proceed必须拒绝")
            expect(opts.onExit() == false, why .. "：旧exit必须拒绝")
            counts.mddChecks = counts.mddChecks + 1
        end
        local staleRoot = capture()
        viewedRoot = otherRoot
        reject(staleRoot, "UI根已换")
        viewedRoot = realRoot
        local stalePack = capture()
        -- 仅临时身份值模拟claim的包不匹配；不调用switchTo，不触及地图数据/文件/渲染器。
        Pack.activeId = "__start_integration_stale_pack__"
        reject(stalePack, "包身份已换")
        Pack.activeId = realPack
        local a = capture()
        viewedRoot = otherRoot
        local b = capture()
        viewedRoot = realRoot
        local a2 = capture()
        reject(a, "A→B→A旧A代次")
        reject(b, "A→B→A旧B根与代次")
        local a3 = capture()
        reject(a2, "同根A后新begin使旧请求作废")
        a3.onExit() -- 只消费请求，不调用有效proceed，也不真的切世界/UI。
        expect(menuCalls == 1, "有效exit消费一次请求，局部菜单替身应被调用一次")
        reject(a3, "消费后重复确认/退出")
        expect(menuCalls == 1 and calls == #captured, "旧回调不得重检查、重退出或重入建局")
    end, traceback)
    MDD.collect, MDD.show, UI.GetRoot = rawCollect, rawShow, rawGetRoot
    rawset(_G, "ShowMainMenu", rawMenu)
    Pack.activeId = realPack
    if not ok then error(err, 0) end
    equal(saved(), before, "MDD旧回调专项不得改变完整世界存档")
    expect(UI.GetRoot() == realRoot and #randomTrace == randomCount and Character._nextId == nextId,
        "MDD专项必须恢复真实根且不消耗随机/人物ID")
    assertSingleInit()
end
local function completeMonth()
    expect(counts.monthlyRequests == 1 and counts.monthlyCompleted == 1 and counts.economy == 1,
        "首自然月必须走真实request、完整月结与一次经济，不得空推进或重复结算")
    expect(not Work.isBusy() and not Work.isFailed() and not Time.hasContinuation(),
        "月结必须完整释放工作锁和历法续点")
    expect(not StaggeredAI.hasDueBacklog(GS) and not StaggeredAI.isFailed(GS),
        "月界当日到期AI及refresh必须完整执行，不能遗漏后采样")
    expect((rawget(GS, "_financeBatchDepth") or 0) == 0, "月末财政batch未配对关闭")
    expect(monthBoundary.year * 12 + monthBoundary.month == readyDate.year * 12 + readyDate.month + 1,
        "必须是紧邻的下一个自然月，不能直接调用月结或跳月")
    equal(monthAfter, monthBoundary, "真实month剩余监听没有从原日期续接")
    local actual = date()
    expect(actual.year == monthBoundary.year and actual.month == monthBoundary.month
        and actual.day == 1 and actual.hour == readyDate.hour, "等待切片dt不得偷偷补入新月份")
    local simulatedHours = (((actual.year - readyDate.year) * 12 + actual.month - readyDate.month) * 30
        + actual.day - readyDate.day) * 24 + actual.hour - readyDate.hour
    expect(simulatedHours == 720, "首自然月必须恰好720模拟小时，不含清due帧额外时间")
    local profile = Monthly.getLastProfile()
    expect(profile.year == actual.year and profile.month == actual.month and #profile.segments > 0,
        "完整生产月结profile应属于刚完成的自然月")
    assertSingleInit()
    emitState("month-1")
    Time.pause(); GS.paused = true
    done, stage = true, "finished"
    resultSummary = { ok = true, mode = mode, seed = seed, ordered = ordered,
        frames = frames, checks = checks, busyChecks = busyChecks, counts = copy(counts),
        readyDate = readyDate, monthDate = actual, stepOrder = stepOrder,
        simulatedHours = simulatedHours, initialDueFrames = initialDueFrames, boundaryDueFrames = boundaryDueFrames,
        randomCalls = #randomTrace, preparation = Preparation.getLastStatus(),
        monthWork = Work.getLastStatus(), monthProfile = profile,
        selectMode = selectMode, selectionTiming = selectMode and flowTiming or nil,
        noPlayerSlots = true, performanceClaim = false }
    print("[StartGameIntegration] RESULT " .. encode(resultSummary))
end
local function fixedEvent(dt) return { TimeStep = { GetFloat = function() return dt end } } end
---@param root Widget
---@param id string
local function clickSelectButton(root, id)
    local button = assert(root:FindById(id), "真实选国页按钮缺失：" .. id) --[[@as Button]]
    expect(button:IsVisible() and not button.props.disabled, "真实选国按钮必须可用：" .. id)
    button:OnClick(nil) -- 原控件OnClick/props回调，不冒称真实触摸命中。
end
local function acceptSelectedStart()
    expect(Preparation.isBusy() and Preparation.getStatus().status == "queued",
        "真实开始按钮返回只能排队，不得在同帧同步建局")
    expect(counts.startRequests == 1 and counts.worldInit == 0 and counts.buildSteps == 0
        and counts.uiCreate == 0, "开始按钮只提交一次，返回时世界/UI仍未初始化")
    preparationRoot, preparationRootCaptured = UI.GetRoot(), true
    expect(preparationRoot == selectRoot, "选国页安全树应保留到完整提交")
    busyGuards()
    stage = "preparing"
end
local function selectPreloadFrame(eventType, eventData)
    local beforeDate, beforeRandom = date(), #randomTrace
    gameUpdate(eventType, eventData) -- 预热由其独立引擎Update scope推进，不自行pump/下载/调用网络API。
    expect(_G.__getPhase() == "select" and not Preparation.isBusy() and UI.GetRoot() == selectRoot,
        "预热等待必须仍在真实选国页，不得提前准备世界")
    equal(date(), beforeDate, "选国页等待不推进历法")
    expect(#randomTrace == beforeRandom and counts.worldInit == 0, "预热等待不得生成世界或消费随机")
    local status = Preload.getStatus()
    local terminal = { ready = true, cached = true, partial = true, failed = true, timed_out = true }
    if terminal[status.status] then
        preloadTerminal = copy(status)
        markFlow("preloadTerminal")
        local root = assert(selectRoot, "真实选国页根丢失")
        markFlow("clickBefore")
        clickSelectButton(root, "csStartBtn")
        markFlow("clickReturned")
        acceptSelectedStart()
        return
    end
    expect(status.status == "queued" or status.status == "downloading" or status.status == "loading",
        "预热未正常启动或被提前停止：" .. tostring(status.status))
    local waited = Preparation.wallClock() - flowWallStart - flowMarks.selectionReturned.wallMs
    expect(waited < 20000, "真实预热20秒仍非terminal，明确timeout而非无限等待/伪ready")
end

function Start()
    checked(function()
        expect(os.getenv("SHOT_MODE") == "1", "必须SHOT_MODE=1通过真实Start入口选game/势力2")
        -- 保持两进程同一场景，禁止夹带读槽、世界编辑、假月驱动或额外业务开关。
        if selectMode then
            expect(os.getenv("SHOT_SELECT") == "0", "SELECT模式必须SHOT_SELECT=0进页但不自动选国家")
            expect(not synchronous, "SELECT当前只测生产async，不得偷偷改真实开始按钮为sync")
            for _, name in ipairs({ "SHOT_PAGE_SELECT", "SHOT_CLICK", "SHOT_MAPCLICK" }) do
                expect(os.getenv(name) == nil, "SELECT模式不允许额外自动选择/点击钩子 " .. name)
            end
        else
            expect(os.getenv("SHOT_SELECT") == nil, "默认直开局路径不允许选国页入口")
        end
        for _, name in ipairs({ "SHOT_EDITOR", "SHOT_LOAD", "SHOT_SAVELOAD", "SHOT_MODSLOT",
            "SHOT_SAVEPAGE", "SHOT_LOADCONFIRM", "SHOT_SLOT_CLICK", "SHOT_MONTHDRIVE", "SHOT_NOECON",
            "SHOT_NEWGAME", "SHOT_PLAYSET", "SHOT_EVENT", "SHOT_UIACTION", "SHOT_SPEED", "ETOPO_AUTO" }) do
            expect(os.getenv(name) == nil, "独立集成不允许其他入口/写槽/驱动环境 " .. name)
        end
        installObservers()
        stage = "start"
        if selectMode then
            flowCpuStart, flowWallStart = os.clock(), Preparation.wallClock()
            markFlow("startBefore")
            gameStart()
            markFlow("selectReturned")
            selectRoot = UI.GetRoot()
            expect(_G.__getPhase() == "select" and not Preparation.isBusy()
                and counts.startRequests == 0 and counts.worldInit == 0, "真实Start应停在选国页，不初始化世界")
            local root = assert(selectRoot, "真实选国页没有UI根")
            local startButton = assert(root:FindById("csStartBtn")) --[[@as Button]]
            expect(startButton.props.disabled == true, "尚未选国时真实开始按钮应禁用")
            local randomBefore = #randomTrace
            markFlow("selectionBefore")
            clickSelectButton(root, "csRandomBtn")
            markFlow("selectionReturned")
            selectedRandomCalls = #randomTrace - randomBefore
            expect(selectedRandomCalls == 1 and startButton.props.disabled ~= true,
                "真实随机角色按钮只消费原来一次随机，且解锁真实开始按钮")
            stage = "select-preload"
            return
        end
        if synchronous then
            local sync = assert(_G.StartGameSync, "缺显式StartGameSync")
            local wrapped = _G.StartGame
            _G.StartGame = function(...)
                counts.startRequests = counts.startRequests + 1
                return sync(...)
            end
            local ok, err = xpcall(gameStart, traceback)
            _G.StartGame = wrapped -- 只Start分发显式同步；不把之后生产调用偷偷替换为sync。
            if not ok then error(err, 0) end
            expect(not Preparation.isBusy() and _G.__getPhase() == "playing", "显式sync必须完整完成")
        else
            gameStart()
            preparationRoot, preparationRootCaptured = UI.GetRoot(), true
            expect(Preparation.isBusy(), "生产Start返回必须仍busy，SHOT_MODE不得暗改同步")
            expect(Preparation.getStatus().status == "queued", "Start只排队，不得在当前帧偷跑")
            expect(counts.worldInit == 0 and counts.buildSteps == 0 and counts.uiCreate == 0,
                "Start返回时还不能是已初始化完整世界/UI")
            busyGuards()
        end
        expect(counts.startRequests == 1, "真实Start只发起一次势力2开局")
        stage = "preparing"
    end)
end

function HandleUpdate(eventType, eventData)
    checked(function()
        if done then return end
        frames = frames + 1
        expect(frames <= maxFrames, "超过独立集成帧数上限，未假装通过")
        expect(not Preparation.isFailed(), "真实开局作业失败：" .. tostring(Preparation.getStatus().error))
        expect(not Work.isFailed(), "真实自然月作业失败")
        if stage == "select-preload" then
            selectPreloadFrame(eventType, eventData)
            return
        end
        if stage == "preparing" then
            if Preparation.isBusy() then
                busyGuards()
                local before = date()
                gameUpdate(eventType, eventData) -- 真正生产入口，一帧一次；不自行pump或强改frame号。
                equal(date(), before, "准备片和完成片不能消耗Update的游戏dt")
                if Preparation.isBusy() then busyGuards() else markFlow("prepared") end
                return
            end
            -- 真实FrameLoop允许零dt消费初月当日AI；必须跨真实帧清due/refresh后才冻结ready。
            -- 不关闭AI、不手pump、不把业务变动字段从完整saved/random断言中删掉。
            local before = date()
            initialDueFrames = initialDueFrames + 1
            gameUpdate(eventType, fixedEvent(0))
            equal(date(), before, "清初月当日AI不能偷偷推进历法")
            expect(not StaggeredAI.isFailed(GS), "初月真实AI失败")
            expect(counts.worldInit == 1 and counts.characterInit == 1 and counts.buildSteps == 1,
                "清初月due不得二次建局/造人")
            if StaggeredAI.hasDueBacklog(GS) then return end
            enterReady()
            return
        end
        if stage == "stable-ready" then
            gameUpdate(eventType, fixedEvent(0))
            stableFrames = stableFrames + 1
            assertSingleInit()
            equal(saved(), readySaved, "就绪零dt稳定帧不应二次建局/写业务状态")
            expect(#randomTrace == readyRandomCount and Character._nextId == readyCharacterNextId,
                "就绪重复Update不得额外消耗建局随机或人物ID")
            expect(counts.worldInit == readyCounts.worldInit and counts.characterInit == readyCounts.characterInit,
                "就绪后初始化计数不能增长")
            if stableFrames < 2 then return end
            missingDepsCallbacks()
            Time.on("month", function(t) monthBoundary = copy(t) end)
            Time.onNamed("month", "start.integration.after-production", function(t) monthAfter = copy(t) end)
            Time.setSpeed(3); Time.resume(); GS.paused = false
            stage = "natural-month"
            return
        end
        if stage == "natural-month" then
            -- 截图工具用：每帧强制设置缩放（开局/月结可能重置 zoom，只设一次会被覆盖）。
            do
                local zim = os.getenv and tonumber(os.getenv("SHOT_MAP_ZOOM") or "")
                if zim then
                    local getter = _G.__getMapWidget
                    local w = getter and getter()
                    if w then
                        w.zoom, w.targetZoom = zim, zim
                        if not shotZoomLogged then
                            shotZoomLogged = true
                            print(string.format("[MapShot] zoom 持续设为 %.2f", zim))
                        end
                    end
                end
            end
            -- 一次真实Update推进一游戏日；不Time.restore、不手调Monthly、不改战斗/经济/AI。
            -- 切片等待继续真实帧事件；FrameLoop负责忽略等待dt并只续原帧一次。
            local _, _, rate = Time.getSpeed()
            local before = pendingMonthBoundary and date() or nil
            local dt = pendingMonthBoundary and 0 or (Work.isBusy() and eventData["TimeStep"]:GetFloat() or 24 / rate)
            if pendingMonthBoundary then boundaryDueFrames = boundaryDueFrames + 1 end
            gameUpdate(eventType, fixedEvent(dt))
            expect(not Work.isFailed(), "自然月结在真实FrameLoop中失败")
            expect(not StaggeredAI.isFailed(GS), "自然月真实日AI失败")
            if before then equal(date(), before, "清月界当日AI不能偷偷推进历法") end
            if counts.monthlyCompleted == 1 and not Work.isBusy() and not Time.hasContinuation() then
                pendingMonthBoundary = true
                if not StaggeredAI.hasDueBacklog(GS) then completeMonth() end
            end
        end
    end)
end

function Stop()
    local ok, err = xpcall(function() if gameStop then gameStop() else UI.Shutdown() end end, traceback)
    if probeInstalled then Host.actions.start_integration_probe = oldProbeAction end
    restore()
    if not ok then error(err, 0) end
    if not done and not failed then
        print("[StartGameIntegration] RESULT " .. encode({ ok = false, mode = mode, stage = stage,
            frames = frames, checks = checks, busyChecks = busyChecks, counts = counts,
            error = "运行器在真实开局/一个自然月完成前停止" }))
        error("[StartGameIntegration] 未完成；不能把入口运行无崩溃冒称集成通过", 0)
    end
end
