-- StartPreload局部fake专项：无真实下载、无建局/随机消耗、不写玩家槽。
-- CountrySelect用真实源码+独立require/UI/map测试双，覆盖实际闭包，不将其当触摸/渲染验收。
-- 生产资源成功事件不是GPU/NanoVG就绪；cached也不是ready。
local Preload = require("core.StartPreload")
local checks, groups = 0, 0
local function expect(ok, message)
    checks = checks + 1
    assert(ok, "[StartPreloadProbe] #" .. checks .. " " .. message)
end
local function equal(a, b, message) expect(a == b, message .. " actual=" .. tostring(a) .. " expected=" .. tostring(b)) end
local function test(name, fn)
    groups = groups + 1
    fn()
    print("[StartPreloadProbe] PASS " .. name)
end
local function snapshot(id)
    return { packId = id or "eu4", mapW = 5640, mapH = 3840, bitmapW = 5640, bitmapH = 3840,
        provinceIdPath = "image/test/id.png", terrainShadePath = "image/test/shade.jpg",
        mods = { { id = "z", version = "2" }, { id = "a", version = "1" } } }
end
local function list()
    return { { type = "Image", name = "image/test/id.png" },
        { type = "Texture2D", name = "image/test/icon.png", optional = true } }
end

local function fake(options)
    options = options or {}
    local env = { now = 0, frame = 0, scopes = {}, requests = {}, backgrounds = {}, existing = {}, logs = {},
        snapshots = 0, cancelCalls = 0, disposals = 0, failBackground = options.failBackground }
    local cacheFake = {}
    local function event(name, success, kind)
        return {
            ResourceName = { GetString = function() return name end },
            Success = { GetBool = function() return success end },
            Resource = kind and { GetPtr = function() return { GetTypeName = function() return kind end } end } or nil,
        }
    end
    function env.emit(name, success, kind)
        local scopes = { table.unpack(env.scopes) }
        for _, scope in ipairs(scopes) do
            local fn = scope.callbacks.ResourceBackgroundLoaded
            if fn then fn(scope, "ResourceBackgroundLoaded", event(name, success, kind)) end
        end
    end
    function cacheFake:DownloadResources(names, callback)
        local request = { names = names, callback = callback }
        env.requests[#env.requests + 1] = request
        if options.syncDownload then callback(true, 0) end
        return #env.requests
    end
    function cacheFake:GetExistingResource(kind, name) return env.existing[kind .. "|" .. name] end
    function cacheFake:BackgroundLoadResource(kind, name, failureEvent)
        expect(failureEvent == true, "真实三参签名显式请求失败事件")
        env.backgrounds[#env.backgrounds + 1] = { type = kind, name = name }
        if options.syncResource then env.emit(name, true, kind) end
        if env.failBackground then return false end
        return true
    end
    function cacheFake:CancelDownloadGroup() env.cancelCalls = env.cancelCalls + 1 end
    function cacheFake:ReleaseAllResources() error("不得释放全局cache") end
    local runtime = {
        cache = cacheFake,
        clock = function() return env.now end,
        frame = function() return env.frame end,
        snapshot = function() env.snapshots = env.snapshots + 1; return options.snapshot or snapshot() end,
        log = function(message) env.logs[#env.logs + 1] = message end,
        createScope = function()
            local scope = { callbacks = {} }
            function scope:SubscribeToEvent(name, callback) self.callbacks[name] = callback end
            function scope:UnsubscribeFromAllEvents() self.callbacks = {}; self.unsubscribed = true end
            local node = { Dispose = function() env.disposals = env.disposals + 1; scope.disposed = true end }
            env.scopes[#env.scopes + 1] = scope
            return node, scope
        end,
    }
    env.api = Preload.create(runtime)
    function env.updateSameFrame()
        local scopes = { table.unpack(env.scopes) }
        for _, scope in ipairs(scopes) do
            local fn = scope.callbacks.Update
            if fn then fn(scope, "Update", {}) end
        end
    end
    function env.tick(ms)
        env.now, env.frame = env.now + (ms or 16), env.frame + 1
        env.updateSameFrame()
    end
    function env.complete(success, failed) env.requests[#env.requests].callback(success ~= false, failed or 0) end
    function env.resourceEvent(name, success, kind) return event(name, success, kind) end
    return env
end

-- 读取当前已构建真实CountrySelect全文；仅替换其局部require环境，不碰package.loaded/全局UI。
local function countryFixture()
    local sourceFile = cache:GetFile("ui/CountrySelect.lua")
    assert(sourceFile and sourceFile:IsOpen(), "需要本批官方build后的CountrySelect")
    local source = sourceFile:ReadString()
    sourceFile:Dispose()
    local f = { id = 1, name = "测试", provinces = { 1 }, color = { 1, 2, 3, 255 } }
    local env = { busy = false, starts = 0, stops = 0, switches = 0, maps = {}, settings = {} }
    local function widget(props)
        local w = { props = props or {}, children = {}, visible = true }
        function w:AddChild(child) self.children[#self.children + 1] = child end
        function w:ClearChildren() self.children = {} end
        function w:GetChildren() return self.children end
        function w:RemoveChild(target)
            for i, child in ipairs(self.children) do if child == target then table.remove(self.children, i); return end end
        end
        function w:SetText(text) self.props.text = text end
        function w:Show() self.visible = true end
        function w:Hide() self.visible = false end
        function w:IsVisible() return self.visible end
        function w:SetDisabled(value) self.props.disabled = value end
        function w:SetOpacity(value) self.props.opacity = value end
        function w:FindById(id)
            if self.props.id == id then return self end
            for _, child in ipairs(self.children) do
                local found = child:FindById(id)
                if found then return found end
            end
        end
        for _, child in ipairs(w.props.children or {}) do w:AddChild(child) end
        return w
    end
    local ui = { Panel = widget, Button = widget, Label = widget, ScrollView = widget }
    ui.SetRoot = function(root) env.root = root end
    ui.GetRoot = function() return env.root end
    local pack = { activeId = "a", registry = { a = { name = "甲" }, b = { name = "乙" } } }
    pack.switchTo = function(id)
        env.switches = env.switches + 1
        if not env.blockSwitch then pack.activeId = id end
        return true
    end
    local factions = { data = { f }, getById = function(id) return id == 1 and f or nil end,
        getFactionByProvince = function(id) return id == 1 and 1 or nil end }
    local map = { create = function()
        local w = widget({})
        w.camX, w.camY, w.zoom = 1, 2, 3
        function w:setSelectedProvince() end
        function w:focusProvince() end
        env.maps[#env.maps + 1] = w
        return w
    end }
    local preload = {
        start = function() env.starts = env.starts + 1 end,
        stop = function() env.stops = env.stops + 1 end,
    }
    local layer = { makePoliticalFns = function() end, ensure = function() return { failed = true } end,
        destroy = function() end }
    local modules = { ["urhox-libs/UI"] = ui, ["data.Factions"] = factions, ["data.MapPack"] = pack,
        ["map.MapRenderer"] = map, ["map.MapLayer"] = layer, ["ui.Emblem"] = { MakeCloth = function() return widget({}) end },
        ["core.StartPreload"] = preload, ["core.StartPreparation"] = { isBusy = function() return env.busy end } }
    local localEnv = setmetatable({ _G = { CS_SETTINGS = env.settings }, os = {},
        print = function() end, require = function(name) return assert(modules[name], "未声明测试依赖 " .. name) end }, { __index = _G })
    local chunk, err = load(source, "@StartPreloadProbe/CountrySelect", "t", localEnv)
    assert(chunk, err)
    env.country = assert(chunk)()
    function env.click(id, root)
        local w = assert((root or env.root):FindById(id), "缺按钮 " .. id)
        assert(w.props.onClick, "缺真实onClick " .. id)
        w.props.onClick(w)
        return w
    end
    function env.choose() env.maps[#env.maps].onProvinceClick(1) end
    function env.currentSettings() return localEnv._G.CS_SETTINGS end
    return env
end

local function run()
    test("start只排队，下一Update下载且下载不等于ready，每帧最多一个后台提交", function()
        local e = fake()
        e.api.start(nil, list())
        equal(e.api.getStatus().status, "queued", "queued明确不是ready")
        equal(e.snapshots, 0, "show/start不读取配置")
        equal(#e.requests, 0, "start不下载")
        e.updateSameFrame(); equal(#e.requests, 0, "同帧Update不执行")
        e.tick(); equal(e.snapshots, 1, "下帧读取配置一次")
        equal(#e.requests, 1, "定向一组下载")
        equal(#e.requests[1].names, 2, "仅指定资源")
        equal(e.api.getStatus().status, "downloading", "下载等待有独立状态")
        e.tick(); equal(#e.backgrounds, 0, "下载回调前不后台提交")
        e.complete(); equal(e.api.getStatus().ready, 0, "下载成功不是资源ready")
        e.tick(); equal(#e.backgrounds, 1, "每帧一个请求")
        equal(e.backgrounds[1].type, "Image", "判省Image优先")
        e.updateSameFrame(); equal(#e.backgrounds, 1, "同帧重复Update去重")
        equal(e.api.getStatus().ready, 0, "BackgroundLoadResource true只是入队")
        e.emit("unrelated.png", true, "Image")
        e.emit("image/test/id.png", true, "Texture2D")
        equal(e.api.getStatus().ready, 0, "其他资源与同路径错误type不接收")
        e.emit("image/test/id.png", true, "Image")
        e.emit("image/test/id.png", true, "Image")
        equal(e.api.getStatus().ready, 1, "成功与重复事件只记一次")
        e.tick(); equal(#e.backgrounds, 2, "下一帧才提交图标")
        e.emit("image/test/icon.png", true, "Texture2D")
        e.tick(); equal(e.api.getStatus().status, "ready", "完整成功事件后ready")
        equal(e.api.getStatus().gpuReady, false, "ready不等GPU/NVG")
        equal(e.disposals, 1, "完成只销毁本scope Node")
        equal(e.cancelCalls, 0, "不取消全局/共享下载")
    end)
    test("同步下载回调/同步完成事件先登记token，没有丢失或同帧重入整清单", function()
        local e = fake({ syncDownload = true, syncResource = true })
        e.api.start(snapshot(), list()); e.tick()
        equal(e.api.getStatus().status, "loading", "同步下载回调不被覆盖回downloading")
        equal(#e.backgrounds, 0, "下载完成回调不递归发资源")
        equal(e.api.getStatus().downloadGroup, 1, "同步回调后组ID正确登记")
        e.tick(); equal(#e.backgrounds, 1, "同步事件仍每帧一项")
        equal(e.api.getStatus().ready, 1, "同步资源事件未丢")
        e.tick(); equal(e.api.getStatus().status, "ready", "同步回调链安全完成")
    end)
    test("取消/重复start/换包及迟到回调隔离", function()
        local e = fake()
        local first = e.api.start(snapshot("old"), list()); e.tick()
        local oldDownload = e.requests[1].callback
        local oldUpdate = e.scopes[1].callbacks.Update
        local oldResource = e.scopes[1].callbacks.ResourceBackgroundLoaded
        e.api.stop(); equal(e.api.getStatus().status, "stopped", "显式停止")
        expect(e.scopes[1].unsubscribed and e.scopes[1].disposed, "取消仅撤监听和本scope")
        local second = e.api.start(snapshot("new"), list())
        expect(second > first, "运行时代次单调更新")
        oldDownload(true, 0); oldUpdate(nil, nil, {})
        oldResource(nil, nil, e.resourceEvent("image/test/id.png", true, "Image"))
        equal(e.api.getStatus().status, "queued", "旧回调不能推进新session")
        equal(e.api.getStatus().ready, 0, "旧事件不能记到新session")
        e.tick(); expect(e.api.getStatus().fingerprint:find("new", 1, true) ~= nil, "配置签名跟随换包")
        equal(e.cancelCalls, 0, "取消不触碰共享下载组")
        e.api.start(snapshot("third"), list())
        equal(e.disposals, 2, "重复start清理前session")
        e.api.stop(); e.api.stop(); equal(e.disposals, 3, "stop幂等")
    end)
    test("后台失败/下载失败/异常与超时安全结束，不永等缓存事件", function()
        local e = fake({ syncDownload = true, failBackground = true })
        e.api.start(snapshot(), list()); e.tick(); e.tick(); e.tick()
        equal(e.api.getStatus().status, "failed", "后台返回false不是完成/ready")
        local f = fake(); f.api.start(snapshot(), list()); f.tick(); f.complete(false, 1)
        f.tick(); f.emit("image/test/id.png", true, "Image"); f.tick()
        f.emit("image/test/icon.png", false); f.tick()
        equal(f.api.getStatus().status, "partial", "部分失败best effort保留可用项")
        equal(f.api.getStatus().downloadSuccess, false, "保留真实下载失败记录")
        local t = fake(); t.api.start(snapshot(), list()); t.tick(); t.tick(15000)
        equal(t.api.getStatus().status, "timed_out", "下载不回调也安全超时")
        equal(t.disposals, 1, "超时停止scope")
        local l = fake({ syncDownload = true }); l.api.start(snapshot(), list()); l.tick(); l.tick(); l.tick(15000)
        equal(l.api.getStatus().status, "timed_out", "缺资源事件有有限等待")
        local c = fake({ syncDownload = true })
        c.existing["Image|image/test/id.png"], c.existing["Texture2D|image/test/icon.png"] = {}, {}
        c.api.start(snapshot(), list()); c.tick(); c.tick(); c.tick()
        equal(c.api.getStatus().status, "cached", "缓存命中单列cached，不冒称ready")
        equal(c.api.getStatus().ready, 0, "DWP占位指针不计ready")
        equal(#c.backgrounds, 0, "缓存命中不重复后台等待")
        local x = fake(); x.api.start(snapshot(), { { type = "Image", name = "same.png" }, { type = "Texture2D", name = "same.png" } }); x.tick()
        equal(x.api.getStatus().status, "failed", "同路径多type拒绝，事件无type不能混淆")
        equal(#x.requests, 0, "非法清单不发下载")
    end)
    test("默认最小清单/纯值配置签名/副本/同路径去重", function()
        local e = fake({ syncDownload = true })
        e.api.start(); e.tick()
        local status = e.api.getStatus()
        equal(status.total, 7, "默认仅Image/shade/5个HUD小图标")
        equal(status.items[1].type, "Image", "不加载全LOD/full底图/肖像")
        equal(status.items[1].name, "image/test/id.png", "当前包判省路径")
        local signature = status.fingerprint
        status.items[1].state, status.items[1].name = "ready", "polluted"
        equal(e.api.getStatus().items[1].state, "queued", "返回副本不污染session")
        local s = snapshot(); s.mods[1], s.mods[2] = s.mods[2], s.mods[1]
        e.api.start(s, list()); e.tick(); equal(e.api.getStatus().fingerprint, signature, "模组排序不影响签名")
        s = snapshot(); s.mods[1].version = "3"
        e.api.start(s, list()); e.tick(); expect(e.api.getStatus().fingerprint ~= signature, "真实模组版本改变签名")
        s = snapshot(); s.bitmapW = 100
        e.api.start(s, list()); e.tick(); expect(e.api.getStatus().fingerprint ~= signature, "尺寸改变签名")
        s = snapshot(); s.provinceIdPath = "another.png"
        e.api.start(s, list()); e.tick(); expect(e.api.getStatus().fingerprint ~= signature, "路径改变签名")
        s = snapshot(); s.terrainShadePath = nil
        e.api.start(s); e.tick(); equal(e.api.getStatus().total, 6, "无可选shade不加载前包路径")
        e.api.start(snapshot(), { { type = "Image", name = "./same.png" }, { type = "Image", name = "same.png" } })
        e.tick(); equal(e.api.getStatus().total, 1, "同路径同type去重")
        e.api.stop()
    end)
    test("真实CountrySelect start/switch/退出/换包/旧点击/busy不触发建局", function()
        local e = countryFixture()
        local accepted = { start = 0, back = 0, spectate = 0, wanderer = 0 }
        function e.accept(key)
            accepted[key] = accepted[key] + 1
            e.acceptedRoot = e.root
            e.root = {} -- 真实main成功会进入准备或换根；不把无操作callback冒充接受。
        end
        local function options(mode)
            return { mode = mode, _skipShotHooks = true, onStart = function() e.accept("start") end,
                onBack = function() e.accept("back") end,
                onSpectate = function() e.accept("spectate") end,
                onWanderer = function() e.accept("wanderer") end }
        end
        e.country.show(options("start")); equal(e.starts, 1, "show(start)只请求预热")
        equal(accepted.start, 0, "show不建局")
        local root1 = e.root
        e.country.show(options("switch")); equal(e.starts, 1, "switch绝不预热")
        expect(e.stops >= 2, "新show显式stop旧session")
        e.choose(); e.click("csStartBtn", root1); equal(accepted.start, 0, "旧根开始不能提交")
        local stops = e.stops; e.click("csBackBtn", root1); equal(e.stops, stops, "旧返回不能stop新session")
        e.click("csStartBtn"); equal(accepted.start, 1, "switch仍正常调用切换回调")
        e.click("csStartBtn", e.acceptedRoot); equal(accepted.start, 1, "连点只提交一次")
        e.country.show(options("start")); e.choose(); e.busy = true
        stops = e.stops
        e.click("csStartBtn"); e.click("csBackBtn"); e.click("csSpectateBtn"); e.click("csWandererBtn"); e.click("csMap_b")
        equal(accepted.start, 1, "busy开始guard")
        equal(accepted.back + accepted.spectate + accepted.wanderer, 0, "busy退出/旁观/侠客guard")
        equal(e.switches, 0, "busy换包guard")
        equal(e.stops, stops, "busy旧点击不得取消其他准备")
        local before = e.starts; e.country.show(options("start")); equal(e.starts, before, "busy拒绝重开show")
        e.busy = false
        e.click("csMap_b"); equal(e.switches, 1, "当前换包执行一次")
        equal(e.starts, before + 1, "换包后新页重新排队")
        local sameRoot = e.root
        e.blockSwitch = true
        e.click("csMap_a")
        equal(e.root, sameRoot, "switchTo true但activeId未变不能重建目标页")
        e.blockSwitch = false
        e.click("csBackBtn"); equal(accepted.back, 1, "返回仍执行原回调")
        e.country.show(options("start")); e.click("csSpectateBtn"); e.click("csSpectateBtn", e.acceptedRoot)
        equal(accepted.spectate, 1, "旁观stop且防连点")
        e.country.show(options("start")); e.click("csWandererBtn"); e.click("csWandererBtn", e.acceptedRoot)
        equal(accepted.wanderer, 1, "侠客stop且防连点")
        e.country.show(options("start")); e.choose()
        local arrows = {}
        local function findArrows(w)
            if w.props.text == ">>" then arrows[#arrows + 1] = w end
            for _, child in ipairs(w.children) do findArrows(child) end
        end
        findArrows(e.root)
        expect(#arrows > 0, "取得真实设置箭头闭包")
        e.country.show(options("start"))
        local fresh = e.currentSettings()
        arrows[1].props.onClick(arrows[1])
        equal(e.currentSettings(), fresh, "旧设置不覆盖当前全局settings")
        e.root = {} -- 模拟main换成不经CountrySelect.show的另一个根。
        local starts = accepted.start
        e.click("csStartBtn", root1); equal(accepted.start, starts, "失去UI根后旧点击拒绝")
    end)
    test("缺依赖确认取消恢复、待确认连点阻止及不接受回调可重试", function()
        local e = countryFixture()
        local calls = 0
        local opts = { _skipShotHooks = true, onStart = function()
            calls = calls + 1
            -- 模拟MDD在当前根添加modal，再切二次确认；不调用网络或真实MDD补资源。
            e.dialog = { FindById = function() end }
            e.root:AddChild(e.dialog)
        end }
        e.country.show(opts); e.choose()
        local root = e.root
        e.click("csStartBtn"); equal(calls, 1, "待确认未接受开局")
        expect(root:FindById("csStartBtn").props.disabled, "待确认开始按钮禁用")
        e.click("csStartBtn"); equal(calls, 1, "直接调用旧onClick也不能二次提交")
        root:RemoveChild(e.dialog)
        e.dialog = { FindById = function() end }
        root:AddChild(e.dialog); root:Update(0.016)
        e.click("csStartBtn"); equal(calls, 1, "切到二次确认仍保持提交锁")
        root:RemoveChild(e.dialog); root:Update(0.016)
        expect(not root:FindById("csStartBtn").props.disabled, "取消后恢复当前选中国家的开始按钮")
        e.click("csStartBtn"); equal(calls, 2, "取消后可重新请求")
        root:RemoveChild(e.dialog); e.busy = true; root:Update(0.016)
        e.busy = false; e.click("csStartBtn"); equal(calls, 2, "确认进入准备后不能恢复旧页")
        local rejected = 0
        e.country.show({ _skipShotHooks = true, onStart = function() rejected = rejected + 1; return false end })
        e.choose(); e.click("csStartBtn"); e.click("csStartBtn")
        equal(rejected, 2, "没有接受没有弹框时可重试，不永久作废")
    end)
    print(string.format("[StartPreloadProbe] ALL PASS groups=%d assertions=%d；fake无网络/槽，非手机性能或GPU验收", groups, checks))
end

function Start()
    run()
end
return { run = run }
