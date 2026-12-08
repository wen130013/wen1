-- ============================================================================
-- 逐鹿九州 - Main Entry
-- 群雄逐鹿的架空历史策略战争游戏
-- ============================================================================

local UI = require("urhox-libs/UI")

-- Core systems
local GameConfig      = require("config.GameConfig")
local GameState       = require("core.GameState")
local TimeSystem      = require("core.TimeSystem")
local MonthWork       = require("core.MonthWork")
local MonthInput      = require("core.MonthInput")
local StartPreparation = require("core.StartPreparation")
local StartPreload    = require("core.StartPreload")
local Factions        = require("data.Factions")
local MapPack         = require("data.MapPack")

-- Game logic systems
local EconomySystem   = require("systems.EconomySystem")
local MilitarySystem  = require("systems.MilitarySystem")
local DiplomacySystem = require("systems.DiplomacySystem")
local WarSystem       = require("systems.WarSystem")
local LeaderSystem    = require("systems.LeaderSystem")
local PolicySystem    = require("systems.PolicySystem")

-- AI
local AIManager       = require("ai.AIManager")
local SaveManager     = require("save.SaveManager")

-- UI modules
local MainMenu = require("ui.MainMenu")
local CountrySelect = require("ui.CountrySelect")
local ScenarioEditor = require("ui.ScenarioEditor")
local SaveSlotsPanel = require("ui.SaveSlotsPanel")
local GameUI   = require("ui.GameUI")
local MapRenderer = require("map.MapRenderer")
local Profile     = require("core.Profile")
local ActMode     = require("ui.ActMode")   -- 国交行动模式（2026-10-10 从本文件拆出）

-- Audio
local MusicManager = require("audio.MusicManager")


-- 国交行动模式（2026-10-10 从本文件拆到 ui/ActMode.lua）
--   ⚠️ 初始化放文件顶部：BuildMapWidget 的闭包会按全局名调用
--   IsActModeTarget／RunInteractionOnProvince，先 install 才不会拿到 nil。
--   getMapWidget 经 _G.__getMapWidget 间接取（mapWidget_ 是下面的 local）。
ActMode.setDeps({
    GameState = GameState, GameUI = GameUI,
    DiplomacySystem = DiplomacySystem, WarSystem = WarSystem,
    getMapWidget = function() return _G.__getMapWidget and _G.__getMapWidget() end,
})
ActMode.install()

-- 离屏验证钩子（2026-10-10 从本文件拆到 dev/OffscreenHarness.lua，43 个 SHOT_* 钩子）
local OffscreenHarness = require("dev.OffscreenHarness")
OffscreenHarness.setDeps({
    GameState = GameState, GameUI = GameUI, TimeSystem = TimeSystem,
    PolicySystem = PolicySystem, MapRenderer = MapRenderer, UI = UI,
    MapPack = MapPack, MainMenu = MainMenu, SaveManager = SaveManager,
    SaveSlotsPanel = SaveSlotsPanel, WarSystem = WarSystem,
    getMapWidget = function() return _G.__getMapWidget and _G.__getMapWidget() end,
    getPhase = function() return _G.__getPhase and _G.__getPhase() end,
    worldFingerprint = function() return _G.__worldFingerprint and _G.__worldFingerprint() end,
    Start = function(...) return Start(...) end,
    OnProvinceClicked = function(...) return OnProvinceClicked(...) end,
    ShowSwitchFaction = function(...) return ShowSwitchFaction(...) end,
    SwitchViewFaction = function(...) return SwitchViewFaction(...) end,
})

-- ============================================================================
-- Global state
-- ============================================================================
---@type Widget
local uiRoot_ = nil
-- 供 SaveSlotUI 的 setDeps 间接取（文件顶部 setDeps 早于此处定义）
function _G.__getUiRoot() return uiRoot_ end
---@type any
local mapWidget_ = nil
-- 供文件顶部 ActMode/OffscreenHarness 的 setDeps 间接取（避免前向引用 local）
function _G.__getMapWidget() return mapWidget_ end
---@type any
local gameUIPanel_ = nil
-- 供 FrameLoop.setDeps 间接取
function _G.__getGameUIPanel() return gameUIPanel_ end
---@type string
local currentPhase_ = "select"  -- "select" | "preparing" | "playing" | "gameover"
local deferredHarnessStart_ = false
-- 供文件顶部 OffscreenHarness 的 setDeps 间接取（currentPhase_ 是 local）
function _G.__getPhase() return currentPhase_ end
-- 离屏倒计时状态（measurePlaysetCountdown_ 等）已随钩子搬到 dev/OffscreenHarness.lua

--- 世界指纹：省属 + 存活势力 + 时间 + 全势力钱粮总和。
--- 用途：换视角前后各打一次，**证明"同一局换国家"没有把世界重置**。
---
--- 为什么必须带「钱粮总和」：省属和时间在开局后很久都不变，
--- 光看它们，"世界没变"和"世界被重置回初始态"就是同一个值 —— 证明力是假的。
--- 钱粮是月度结算的产物，最敏感，它没回退才说明世界真的是同一个。
---
--- ⚠️ 必须定义在这里（文件顶部）：`Start()` 和 `SwitchViewFaction` 都要用它，
---    而 `local function` 只对**后面**的代码可见 —— 放后面会被编译成全局引用，
---    运行时直接 nil 崩溃。
---@return string
local function worldFingerprint_()
    local owned, total, gold, food, alive = 0, 0, 0, 0, 0
    for _, p in pairs(GameState.provinces or {}) do
        total = total + 1
        if p.ownerId then owned = owned + 1 end
    end
    for _, f in pairs(GameState.factions) do
        if f.alive then alive = alive + 1 end
        gold = gold + (f.gold or 0)
        food = food + (f.food or 0)
    end
    -- ⚠️ getTime() 返回的是多个数字（year, month, day, hour），不是表；getState() 才返回表
    local ts = TimeSystem.getState and TimeSystem.getState() or {}
    return string.format("省属 %d/%d · 存活势力 %d · 时间 %s年%s月 · 钱粮总和 %d/%d",
        owned, total, alive,
        tostring(ts.year or "?"), tostring(ts.month or "?"),
        math.floor(gold), math.floor(food))
end
-- 供文件顶部 OffscreenHarness 的 setDeps 间接取（worldFingerprint_ 是 local）
function _G.__worldFingerprint() return worldFingerprint_() end

-- ============================================================================
-- Lifecycle
-- ============================================================================

function Start()
    Profile.mark("启动 Start()")
    graphics.windowTitle = GameConfig.Title

    -- 桌面端隐藏系统鼠标手掌指针；Web 预览保持默认（隐藏会触发
    -- 沙箱 iframe 的 Pointer Lock 拒绝：WrongDocumentError）
    local PlatformUtils = require("urhox-libs.Platform.PlatformUtils")
    if not PlatformUtils.IsWebPlatform() then
        input.mouseMode = MM_FREE
        input.mouseVisible = false
    end

    -- 入口（离屏测试钩子：SHOT_MODE=游戏内 / SHOT_EDITOR=编辑器 / SHOT_SELECT=选国页）
    local entry = "menu"
    if os.getenv and os.getenv("SHOT_EDITOR") then
        entry = "editor"
    elseif os.getenv and os.getenv("SHOT_SELECT") then
        entry = "select"
    elseif os.getenv and os.getenv("SHOT_MODE") then
        entry = "game"
    elseif os.getenv and os.getenv("SHOT_LOAD") then
        entry = "load"          -- 直接读最近存档进游戏（离屏验证"读档恢复"用）
    end

    -- SHOT_RES=1 → 注册一个演示资源「积分」（每过一天 +1、上限 999）
    --   用来离屏验证资源注册表这条链路：注册 → 每日结算 → 顶栏显示 → 存档/读档。
    --   将来模组就是用同样的方式注册自己的资源（清单 A6「资源注册表」）
    --   放在入口分发**之前**：这样 SHOT_RES 和 SHOT_MODE / SHOT_LOAD 都能叠加用
    if os.getenv and os.getenv("SHOT_RES") then
        require("data.Resources").register{
            id = "jifen", name = "积分", color = { 240, 170, 90 },
            order = 15, show = true, init = 0, cap = 999,
            incomeDay = 1,
            -- incomeMonth：演示"每月结算"这条路（洞 3 要验的就是它 —— 以前挂在经济系统里）
            incomeMonth = 10,
            -- 效果挂钩（修正器管道）：每 100 积分 → 金收入 +5%、征兵额度 +10%
            effects = {
                { key = "goldIncome", per = 100, mul = 0.05 },
                { key = "recruit",    per = 100, mul = 0.10 },
            },
            desc = "演示资源：每过一天 +1；每 100 点：金收入+5%、征兵+10%",
        }
        print("[Main] SHOT_RES：已注册演示资源「积分」（每天+1、每月+10、上限999、每100点金收入+5%/征兵+10%）")
    end

    -- SHOT_EVENTADD=1 → 用新增的 `Events.add` 注册一条"模组式"事件（验证注册口通了）
    --   配合 `SHOT_EVENT=100237_mengzhimeng`：能弹出来就说明"追加"式注册真的生效
    --   （weight=0 → 不参与随机抽取，只靠 SHOT_EVENT 强推，这样截图稳定）
    --   ⚠️ 2026-12-03：官方事件数据已搬进「历史事件」模组（mods/100012/events.lua），
    --      所以这里的 before 数量只反映"模组已注册多少条"（模组关掉时是 0）。
    if os.getenv and os.getenv("SHOT_EVENTADD") then
        local Events = require("data.Events")
        local before = #Events.defs
        local ok, err = Events.add{
            id = "100237_mengzhimeng", title = "弭兵之盟",
            text = "诸侯会于宋，欲息兵戈。是盟也，可使天下稍安乎？",
            weight = 0,
            choices = {
                { text = "歃血为盟（名声 +10）",
                  effects = { { res = "prestige", add = 10 }, { msg = "弭兵之盟成，天下稍安。" } } },
                { text = "拒绝与会（名声 −5）",
                  effects = { { res = "prestige", add = -5 }, { msg = "诸侯失望而归。" } } },
            },
        }
        print(string.format("[Main] SHOT_EVENTADD：Events.add → ok=%s %s｜事件数 %d → %d（追加，不是替换）",
            tostring(ok), tostring(err or ""), before, #Events.defs))

        -- 再试一条"非法"的：没有 choices → 应该被挡下（证明校验有效）
        local ok2, err2 = Events.add{ id = "bad_no_choices", title = "缺选项的事件" }
        print(string.format("[Main] SHOT_EVENTADD：故意缺 choices → ok=%s %s",
            tostring(ok2), tostring(err2)))
    end

    -- SHOT_SLOT=1 → 往顶栏空位挂一个面板入口（验证"洞 5：模组能把面板挂上界面"）
    --   必须**在界面建好之前**注册 —— 空位是"建界面时读一次"的
    if os.getenv and os.getenv("SHOT_SLOT") then
        local ok, err = require("ui.UISlots").add("topbar.extra", {
            id = "realm_overview", label = "国势", panel = "realm_overview", order = 10,
        })
        print("[Main] SHOT_SLOT：往 topbar.extra 挂了「国势」入口 → "
            .. tostring(ok) .. " " .. tostring(err or ""))
    end

    -- SHOT_MONTHDBG=1 → 每月打印一次玩家势力的注册型资源
    --   一次验两条链路：① `month` 钩子真的会 fire ② "每月 +N"的结算真的跑了（洞 3）
    if os.getenv and os.getenv("SHOT_MONTHDBG") then
        require("systems.Hooks").on("month", function(p)
            local gs = p.gameState
            local f = gs and gs.getPlayerFaction and gs:getPlayerFaction()
            if not f then return end
            local Resources = require("data.Resources")
            local parts = {}
            for _, d in ipairs(Resources.list()) do
                if not Resources.isBinding(d) and d.computed == nil then
                    parts[#parts + 1] = string.format("%s=%d", tostring(d.name), math.floor(Resources.get(f, d.id) or 0))
                end
            end
            print(string.format("[MonthDBG] %s | %s", TimeSystem.formatDate(), table.concat(parts, " ")))
        end)
        print("[Main] SHOT_MONTHDBG：已挂「每月打印资源」的钩子")
    end

    -- SHOT_HOOKDBG=1 → 给几个脚本钩子挂上打印（离屏验证"时机真的会触发"）
    if os.getenv and os.getenv("SHOT_HOOKDBG") then
        local Hooks = require("systems.Hooks")
        Hooks.on("war_declared", function(p)
            print(string.format("[HookDBG] war_declared：%s → %s",
                tostring(p.attackerId), tostring(p.defenderId)))
        end)
        Hooks.on("battle_end", function(p)
            print(string.format("[HookDBG] battle_end：省%s 胜%s 负%s 全歼=%s 溃退=%s",
                tostring(p.provinceId), tostring(p.winnerId), tostring(p.loserId),
                tostring(p.wiped), tostring(p.routed)))
        end)
        Hooks.on("province_conquered", function(p)
            print(string.format("[HookDBG] province_conquered：省%s 归%s（原 %s）",
                tostring(p.provinceId), tostring(p.factionId), tostring(p.fromFactionId)))
        end)
        Hooks.on("month", function(p)
            print(string.format("[HookDBG] month：%s年%s月",
                tostring(p.time and p.time.year), tostring(p.time and p.time.month)))
        end)
        -- 声明式 UI 的"模组兜底动作"：没注册过的 action 会落到这里
        Hooks.on("ui_action", function(p)
            print(string.format("[HookDBG] ui_action：action=%s arg=%s（来自面板 %s）",
                tostring(p.action), tostring(p.arg), tostring(p.panelId)))
        end)
        print("[Main] SHOT_HOOKDBG：已挂 5 个演示钩子（war_declared/battle_end/province_conquered/month/ui_action）")
    end

    -- 平台自带载入提示；不恢复全屏进度画面。Lua建局由独立准备作业安全切片。

    -- 深靛 + 金 配色主题（2026-09-13 UI 改版）
    --   之前没设主题 → Theme.Color 全部落回灰色 (128,128,128)：内置控件（Dropdown /
    --   TextField / Toggle / Slider）的文字与描边都是灰的，在深色底上发闷。
    --   ⚠️ 这里**只给 colors，不给 components / componentDefaults**：
    --     内置控件拿到我们的色，而按钮不会被主题套上阴影/高度（工程里按钮都是显式配色），
    --     避免一改主题把全工程按钮外观一起带偏。
    local themeColors = {
        primary         = { 226, 192, 120, 255 },   -- 金（选中/主操作）
        primaryHover    = { 240, 210, 150, 255 },
        primaryPressed  = { 198, 164,  96, 255 },
        primaryDeep     = { 150, 120,  70, 255 },
        primarySoft     = { 176, 150, 100, 255 },
        primaryShadow   = { 120,  96,  54, 255 },
        secondary       = {  69,  80, 104, 255 },
        secondaryHover  = {  86,  99, 126, 255 },
        secondaryPressed= {  54,  63,  82, 255 },
        background      = {  18,  22,  34, 255 },
        surface         = {  30,  36,  50, 255 },
        surfaceAlt      = {  40,  48,  66, 255 },
        surfaceRaised   = {  52,  60,  78, 255 },
        text            = { 232, 226, 210, 255 },   -- 骨白正文
        textSecondary   = { 190, 186, 172, 255 },
        textMuted       = { 152, 152, 156, 255 },
        textPlaceholder = { 150, 156, 170, 255 },
        textInverse     = {  34,  26,  14, 255 },   -- 金底上的墨字
        border          = { 120, 100,  66, 255 },   -- 金棕描边
        borderStrong    = { 150, 120,  70, 255 },
        borderFocus     = { 226, 192, 120, 255 },
        divider         = {  92,  82,  62, 220 },
        disabled        = {  46,  52,  66, 255 },
        disabledBorder  = {  96,  90,  76, 200 },
        disabledText    = { 138, 138, 142, 255 },
        success         = {  96, 178, 118, 255 },
        successHover    = { 118, 200, 140, 255 },
        successPressed  = {  74, 148,  96, 255 },
        warning         = { 232, 180,  92, 255 },
        warningPressed  = { 190, 140,  60, 255 },
        error           = { 210,  86,  70, 255 },
        errorHover      = { 230, 108,  90, 255 },
        errorPressed    = { 170,  62,  50, 255 },
        danger          = { 210,  86,  70, 255 },
        dangerHover     = { 230, 108,  90, 255 },
        dangerPressed   = { 170,  62,  50, 255 },
        overlay         = {   0,   0,   0, 170 },
        surfaceTooltip  = {  34,  40,  56, 255 },
        borderTooltip   = { 120, 100,  66, 255 },
    }

    UI.Init({
        fonts = {
            { family = "sans", weights = { normal = "Fonts/ChunQiuMain.ttf" } },
            { family = "gufeng", weights = {
                normal = "Fonts/LXGWWenKai-Regular.ttf",
                bold = "Fonts/LXGWWenKai-Regular.ttf",
            } },
        },
        theme = { colors = themeColors },
        scale = UI.Scale.DEFAULT,
    })
    MonthInput.install(function() return mapWidget_ end)
    StartPreparation.setBarrier(function(locked) MonthInput.setLocked(locked) end)
    Profile.mark("UI.Init（字体）")

    MusicManager.init()
    Profile.mark("MusicManager.init")

    -- SHOT_MAPPACK=<包id> → 强制激活某个地图包（离屏验证「旧大陆 / 新世界」两张图）
    --   ⚠️ **必须放在入口分发之前**：地图包决定 MAP_W/MAP_H、省份数据、底图路径，
    --      而这些在 GameState.init / Provinces 索引建立时就定死了 —— 晚一步就来不及。
    if os.getenv and os.getenv("SHOT_MAPPACK") then
        local id = os.getenv("SHOT_MAPPACK")
        -- ⚠️ 用 switchTo（不是 setActive）：省份数据在 require Provinces 时就按默认包装好了
        --    （先于这里），只 setActive 不 reload 的话，验证跑的是"旧包省份数据 + 新包底图"
        --    的混合态（2026-09-15 修，原因见 MAP_HANDOFF.md）
        local ok = MapPack.switchTo(id)
        print(string.format("[Main] SHOT_MAPPACK=%s → %s（当前 %dx%d）",
            id, tostring(ok), MapPack.MAP_W or -1, MapPack.MAP_H or -1))
    end

    if entry == "editor" then
        ShowScenarioEditor()
    elseif entry == "select" then
        ShowFactionSelect()
    elseif entry == "load" then
        ContinueGame()
    elseif entry == "game" then
        StartGame(2)
    else
        ShowMainMenu()
    end
    Profile.mark("首屏构建(" .. tostring(currentPhase_) .. ")")
    print("[Main] 首屏就绪")

    -- 旧钩子会读/改真实世界；异步开局必须等完整世界，不能在Start返回时读半局。
    if StartPreparation.isBusy() then deferredHarnessStart_ = true
    else OffscreenHarness.start() end

    -- Subscribe to core events
    SubscribeToEvent("Update", "HandleUpdate")
    SubscribeToEvent("KeyDown", "HandleKeyDown")
    SubscribeToEvent("NanoVGRender", "HandleStartPreparationRender")

    print("=== 逐鹿九州 v" .. GameConfig.Version .. " 启动 ===")
end

function Stop()
    StartPreload.stop()
    StartPreparation.stop()
    require("systems.StaggeredAI").reset(GameState)
    deferredHarnessStart_ = false
    MonthInput.shutdown()
    UI.Shutdown()
end

function HandleStartPreparationRender()
    if currentPhase_ == "playing" then StartPreparation.noteFirstRender() end
end

-- ============================================================================
-- Phase: Main Menu (进入页面)
-- ============================================================================

function ShowMainMenu()
    if not MonthWork.canMutate() or not StartPreparation.canMutate()
        or (TimeSystem.hasContinuation() and not TimeSystem.isFailed()
            and not require("systems.StaggeredAI").isFailed(GameState))
        or require("systems.StaggeredAI").getStatus(GameState).running then return false end
    StartPreload.stop()
    GameUI.hideConversation()
    currentPhase_ = "menu"

    -- 主菜单播放主题曲《问鼎中原》
    MusicManager.play("qdzq")

    local menuRoot = MainMenu.create({
        onStart = function(playsetName)
            -- 游玩集（= 文件夹）：模组的启用组合；地图单独选（清单 A15 ⑤/⑦）
            print("[Main] 选择势力（游玩集=" .. tostring(playsetName) .. "）")
            ShowFactionSelect()
        end,
        -- 编辑器入口（2026-11-11 用户要求改成模组）：
        --   和「地形预览」同样的做法 —— 入口是否出现由模组开关决定。
        --   模组 id 100003「剧本编辑器」，关掉后主菜单就没有这个按钮。
        onEditor = (function()
            local ok, ModManager = pcall(require, "mods.ModManager")
            if not ok or not ModManager then return nil end
            if not ModManager.isEnabled("100003") then return nil end
            return function()
                print("[Main] 打开编辑器")
                ShowScenarioEditor()
            end
        end)(),
        -- 继续游戏（有存档时显示）
        onContinue = SaveManager.hasSave() and function()
            print("[Main] 继续游戏")
            ContinueGame()
        end or nil,
        -- 读取存档（独立入口）
        onLoadSave = function()
            print("[Main] 打开读取存档面板")
            ShowSaveSlots("load")
        end,
        -- 🗑 2026-09-15 删掉两个回调（用户拍板"一并删掉"）：
        --   onSelectMapPack   —— 全工程没人调用（模组面板早就不放地图下拉了）
        --   onApplyMapOptions —— 配套的「世界生成」面板也没有任何入口能打开
        --   地图现在只在**选国页**上选（上边那排=地图模组 / 左边那列=地图名）
    })

    uiRoot_ = menuRoot
    UI.SetRoot(uiRoot_)

    -- 启动主菜单交错入场动画
    MainMenu.beginIntro()
end

-- ============================================================================
-- Phase: Faction Select（选择势力）
-- ============================================================================

--- 显示"选择势力"界面：列出所有有领地的势力，点击进入游戏
function ShowFactionSelect()
    if not MonthWork.canMutate() or not StartPreparation.canMutate()
        or (TimeSystem.hasContinuation() and not TimeSystem.isFailed()
            and not require("systems.StaggeredAI").isFailed(GameState))
        or require("systems.StaggeredAI").getStatus(GameState).running then return false end
    Profile.mark("进入选国页前")
    currentPhase_ = "select"

    -- 新版选国界面：列表 + 地图 + 信息卡（古风卷轴风）
    CountrySelect.show({
        onStart = function(factionId, settings, camState)
            -- camState：选国页当前镜头视角，进入游戏后继承
            -- settings：选国页的各项开关（难度/模式/侵略度/迷雾/人物生死）
            StartGame(factionId, camState, settings)
        end,
        -- 「观察」= 不选国家，直接用**看海模式**开局（2026-09-15）
        --   StartGame(nil) 即可：GameState.init(nil) 会写 playerFactionId = nil，
        --   而"无势力不判定胜负"的逻辑本来就有（CheckGameOver 第一行早退）。
        onSpectate = function(camState)
            print("[Main] 看海开局（不选国家）")
            StartGame(nil, camState)
        end,
        -- 「布衣入世」= 侠客开局（2026-10-24）：不选国家，扮演一个无国籍人物。
        --   与看海的区别：看海完全不扮演人；侠客有个人状态和行动。
        --   用 settings.wanderer 标记传给 GameBootstrap 去造人物。
        onWanderer = function(camState)
            print("[Main] 侠客开局（布衣入世）")
            StartGame(nil, camState, { wanderer = true })
        end,
        onBack = function()
            ShowMainMenu()
        end,
    })
end

-- ============================================================================
-- Phase: Scenario Editor（编辑器）
-- ============================================================================

--- 用编辑器剧本开局：直接传给读档管线（不占用存档位）
function StartScenario(scenarioData)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    if type(scenarioData) ~= "table" then
        print("[Main] 剧本开局失败：数据无效")
        return
    end
    print("[Main] 剧本开局（不占用存档位）")
    ContinueGame(scenarioData)
end

--- 打开编辑器
function ShowScenarioEditor()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    StartPreload.stop()
    Profile.mark("进入编辑器前")
    currentPhase_ = "editor"
    ScenarioEditor.show({
        onStart = function(data)
            StartScenario(data)
        end,
        onBack = function()
            ShowMainMenu()
        end,
        -- 2026-10-29：以前没传 rebuild → 载入世界/切换地图包后界面不刷新。
        --   编辑器是纯编辑态、没有局内世界，整页重建最省事也最不会漏。
        rebuild = function()
            ShowScenarioEditor()
        end,
    })
end

-- 存档位界面（2026-10-11 拆到 save/SaveSlotUI.lua，30 行）
--   ⚠️ 全局名 ShowSaveSlots 保留（GameCallbacks 的 onSave/onLoadGame 调它）。
local SaveSlotUI = require("save.SaveSlotUI")
SaveSlotUI.setDeps({
    GameState = GameState, TimeSystem = TimeSystem, SaveManager = SaveManager,
    SaveSlotsPanel = SaveSlotsPanel, MainMenu = MainMenu,
    ContinueGame = function(...) return ContinueGame(...) end,
    getUiRoot = function() return _G.__getUiRoot and _G.__getUiRoot() end,
})
function ShowSaveSlots(mode) return SaveSlotUI.show(mode) end

-- ============================================================================
-- Phase: Continue Game（读档）
-- ============================================================================

-- 读档恢复（2026-10-10 拆到 save/GameLoader.lua，173 行）
--   ⚠️ 全局函数名 ContinueGame 保留（多处调用），内部转发到模块。
local GameLoader = require("save.GameLoader")
GameLoader.setDeps({
    GameState = GameState, TimeSystem = TimeSystem, UI = UI, Factions = Factions,
    LeaderSystem = LeaderSystem, MusicManager = MusicManager, SaveManager = SaveManager,
    BuildGameUI = function(...) return BuildGameUI(...) end,
    ShowMainMenu = function(...) return ShowMainMenu(...) end,
    OnNewDay = function(...) return OnNewDay(...) end,
    setPhase = function(v) currentPhase_ = v end,
})
function ContinueGame(savedData)
    if not StartPreparation.canMutate()
        or (TimeSystem.hasContinuation() and not TimeSystem.isFailed()
            and not require("systems.StaggeredAI").isFailed(GameState))
        or require("systems.StaggeredAI").getStatus(GameState).running then return false end
    StartPreload.stop()
    return GameLoader.continueGame(savedData)
end

-- ============================================================================
-- 切换视角（换国家 / 看海）—— **同一局，不重置世界**（2026-09-15）
-- ============================================================================

--- 把"我是谁"换成另一个势力（或 nil = 看海）
---
--- 🔴 **绝对不要**在这里碰 `GameState.init()` / 读档那条线 —— 那会把世界重置掉。
---   这个函数只做三件事：① 换 id（`GameState.setViewFaction`）② 关掉那些还指着旧势力的面板
---   ③ 打日志。顶栏和地图**每帧现读** playerFactionId，会自己跟上，不用管。
---
---   月度 AI 也不用管：它判断的是 `faction.id ~= playerFactionId`
---   → 旧国自动交给电脑、新国自动不再走电脑。
---@param factionId number|nil 目标势力 id；nil = 看海（观战）
---@return boolean ok
---@return string|nil reason
function SwitchViewFaction(factionId)
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false, "世界准备/结算进行中，暂不能切换视角" end
    if currentPhase_ ~= "playing" then
        return false, "还没进游戏，不能切换视角"
    end

    local fpBefore = worldFingerprint_()   -- 换之前的世界指纹（和换之后比对，见函数末尾）

    -- 先关掉"可能在显示旧势力数据"的面板（它们的绑定还是老的）
    GameUI.hideConversation()
    if GameUI.hideProvincePanel then GameUI.hideProvincePanel() end
    if GameUI.hideSelfPanel    then GameUI.hideSelfPanel()    end
    if GameUI.hideCourtPanel   then GameUI.hideCourtPanel()   end
    if GameUI.hideDiplomacy    then GameUI.hideDiplomacy()    end
    if GameUI.hideRanking      then GameUI.hideRanking()      end
    if GameUI.hidePeaceDialog  then GameUI.hidePeaceDialog()  end
    if mapWidget_ and mapWidget_.setSelectedProvince then
        mapWidget_:setSelectedProvince(nil)
    end

    local ok, reason = GameState.setViewFaction(factionId)
    if not ok then
        print("[Main] ⚠️ 切换视角失败：" .. tostring(reason))
        return false, reason
    end
    print(string.format("[Main] 切换视角 → %s（同一局，世界状态未动）",
        factionId and tostring(factionId) or "观战（看海）"))
    -- 前后各打一次世界指纹：换视角是本作唯一"该动 id、不该动世界"的操作，
    -- 日志里留一对一模一样的指纹，将来出问题一眼能定位是不是这里把世界重置了。
    print("[Main]   世界换之前：" .. fpBefore)
    print("[Main]   世界换之后：" .. worldFingerprint_())
    return true, nil
end

--- 从选国页回到对局：还原阶段 + 把 UI 根换回游戏那棵。
---
--- 为什么不重建界面：`mapWidget_` / `gameUIPanel_` 都是**一次建好一直留着**的
--- （BuildGameUI）。重建会丢掉相机位置、地图缓存和已建控件；
--- `UI.SetRoot(uiRoot_)` 只是把原来那棵重新挂回去 —— 相机、选中省、面板状态全在。
function ReturnToGame()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    StartPreload.stop()
    currentPhase_ = "playing"
    if uiRoot_ then UI.SetRoot(uiRoot_) end
    -- 3D 层是全局单例，选国页进页时会 destroy 重建（贴图可能属于上一次世界）；
    --   游戏地图 widget 记的是**旧** shaderRenderer，返回后仍拿废弃对象画 → 3D 底图
    --   停在选国页那一帧，只剩每帧重画的文字层跟着缩放变（用户："放大缩小都变成这些字"）。
    --   这里按 GameState 重算取色并接回新层。2D 路线（本来就没有 shaderRenderer）不动。
    if mapWidget_ and mapWidget_.shaderRenderer then
        local okL, MapLayer = pcall(require, "map.MapLayer")
        if okL and MapLayer then
            local colorFn, keyFn, occFn, occColorFn = MapLayer.makePoliticalFns(GameState)
            local okE, sr = pcall(MapLayer.ensure, colorFn, keyFn, occFn, occColorFn)
            if okE and sr and not sr.failed then
                mapWidget_.shaderRenderer = sr
                MapLayer.enable()
                -- 2026-12-06：与首次进游戏一致 —— 关像素省界，交给矢量层
                if sr.forceProvinceBorder then sr:forceProvinceBorder(false) end
            else
                print("[Main] ⚠️ 返回对局时重建 3D 地图层失败 → 地图改走 2D 矢量")
                mapWidget_.shaderRenderer = nil
            end
        end
    end
end

--- 打开「切换角色」页：复用选国页，但走 **switch 模式** —— 只换视角，**绝不走开局流程**。
---
--- 为什么 phase 要设成 "select"：`HandleUpdate` 里有一句
--- `if currentPhase_ ~= "playing" then return end`，会顺带把时间推进 / AI / 经济全停住。
--- 选人时世界不该继续走（CK3 打开角色切换也是暂停的）。
function ShowSwitchFaction()
    if not MonthWork.canMutate() or not StartPreparation.canMutate() then return false end
    GameUI.hideConversation()
    currentPhase_ = "select"
    print("[Main] 打开切换角色页（世界暂停，选完只换视角）")

    CountrySelect.show{
        mode      = "switch",
        gameState = GameState,          -- 地图要画**当前这一局**的现归属，不是开局疆域
        onStart   = function(factionId)
            ReturnToGame()
            SwitchViewFaction(factionId)
        end,
        onSpectate = function()
            ReturnToGame()
            SwitchViewFaction(nil)      -- 「观察」= 看海
        end,
        onBack = function()
            ReturnToGame()              -- 直接返回：什么都没换
        end,
    }
end

-- ============================================================================
-- Phase: Start Game
-- ============================================================================

--- 缺前置提示是否正在显示（防止递归进入 StartGame）
local startGameGuard_ = false
local startRequestGeneration_ = 0

--- 开始游戏（玩家选择势力后进入）
---@param factionId number|nil 玩家势力（nil = 看海）
---@param camState table|nil 选国页继承的镜头 {camX, camY, zoom}
---@param settings table|nil 选国页设置 { difficulty, mode, aggression, fog, mortality }
local function beginStartGame(factionId, camState, settings, synchronous)
    if MonthWork.isBusy() or StartPreparation.isBusy()
        or (TimeSystem.hasContinuation() and not TimeSystem.isFailed()
            and not require("systems.StaggeredAI").isFailed(GameState))
        or require("systems.StaggeredAI").getStatus(GameState).running then return false end
    if not startGameGuard_ then startRequestGeneration_ = startRequestGeneration_ + 1 end
    -- 2026-10-29：开局前检查缺前置（地图被删 / 模组缺依赖）。
    --   弹三按钮：下载补齐 / 强行进入 / 退出。
    --   ⚠️ 用 guard 防止递归：强行进入时不再检查。
    if not startGameGuard_ then
        local okD, MDD = pcall(require, "ui.MissingDepsDialog")
        if okD and MDD then
            local missing = MDD.collect()
            if not missing.isEmpty then
                -- 无首屏根的直接入口也绑定明确树；不让nil请求取得任意后续页面权限。
                if not UI.GetRoot() then
                    uiRoot_ = UI.Panel { width = "100%", height = "100%", pointerEvents = "none" }
                    UI.SetRoot(uiRoot_)
                end
                local requestRoot = UI.GetRoot()
                local requestPack, generation = MapPack.activeId, startRequestGeneration_
                local consumed = false
                local function claimRequest()
                    if consumed or generation ~= startRequestGeneration_
                        or requestRoot ~= UI.GetRoot() or requestPack ~= MapPack.activeId
                        or MonthWork.isBusy() or StartPreparation.isBusy() then return false end
                    consumed = true
                    return true
                end
                MDD.show({
                    root = requestRoot,
                    missing = missing,
                    onProceed = function()
                        if not claimRequest() then return false end
                        -- guard仅覆盖这次递归确认；忙时拒绝或异常都不能漏到下一次开始。
                        startGameGuard_ = true
                        local ok, result = pcall(function()
                            if synchronous then return StartGameSync(factionId, camState, settings) end
                            return StartGame(factionId, camState, settings)
                        end)
                        startGameGuard_ = false
                        if not ok then error(result, 0) end
                        return result
                    end,
                    onExit = function()
                        if not claimRequest() then return false end
                        startGameGuard_ = false
                        ShowMainMenu()
                    end,
                })
                return
            end
        end
    end
    startGameGuard_ = false
    StartPreload.stop()
    GameUI.hideConversation()
    -- 参数与选国UI分离；外部迟到回调不能在yield间改本次设置/镜头。
    if settings then
        local copy = {}; for k, v in pairs(settings) do copy[k] = v end
        settings = copy
    end
    if camState then
        local copy = {}; for k, v in pairs(camState) do copy[k] = v end
        camState = copy
    end
    local isolatePreviousGame = gameUIPanel_ ~= nil and currentPhase_ ~= "select"
    currentPhase_, GameState.phase = "preparing", "preparing"
    local accepted = StartPreparation.start("新局 " .. tostring(factionId or "旁观/布衣"), function()

    -- 人物生死开关（2026-09-28）：选国页选的"人物生死"存进 GameState，
    --   供 CharacterSystem 的年度推进判断"官员/后宫要不要也老死"。
    --   默认**开启**（有生老病死更真实）；看海/剧本开局没有 settings → 也用默认。
    do
        local mort = settings and settings.mortality
        -- 2 = 开启，1 = 关闭（选国页的 FOG_OPTS 同款两档口径）
        GameState.mortalityEnabled = (mort == nil) or (mort == 2)
        print(string.format("[Character] 人物生死：%s",
            GameState.mortalityEnabled and "开启（官员/后宫会老死）" or "关闭（只有君主会死）"))
    end

    -- 难度与AI侵略度（2026-10-24，照 AoH3）：选国页的值存进 GameState，
    --   由 EconomySystem.incomeMultiplier / AIManager.aggressionMultiplier 消费。
    --   看海/剧本开局没有 settings → 落「普通」，不因缺省值突变玩法。
    do
        GameState.difficulty = (settings and tonumber(settings.difficulty)) or 2
        GameState.aggression = (settings and tonumber(settings.aggression)) or 2
        print(string.format("[Settings] 难度=%d AI侵略度=%d", GameState.difficulty, GameState.aggression))
    end

    -- 沙盒模式（2026-10-24，照 AoH3）：选国页「模式=沙盒」时开启，
    --   顶栏出现沙盒入口；事件系统同时停摆（沙盒就是随便改，不弹事件打扰）。
    --   离屏验证开关 SHOT_SANDBOX=1 也能直接开（截图用，不影响正常开局）。
    do
        local mode = settings and settings.mode
        GameState.sandboxMode = (mode == 2)
            or (os.getenv and os.getenv("SHOT_SANDBOX") ~= nil)
        print(string.format("[Sandbox] 沙盒模式：%s", GameState.sandboxMode and "开启" or "关闭"))
    end

    -- 底图加载：单帧同步尝试一次（成功则直接进游戏；没下完就交给渲染侧——
    -- MapRenderer 每 0.5s 重试 + 自动发起 DWP 下载，图到了自己出现）
    local function tryLoadMapImage()
        if mapWidget_ and not mapWidget_:IsMapImageReady() then
            print("[Main] 底图未就绪：已发起下载，进入游戏后自动出现")
        end
    end

    --- 开局步骤已拆到 systems/GameBootstrap.lua（2026-10-10，246 行）
    ---   ⚠️ 原 buildSteps 闭包捕获了 StartGame 的 factionId/camState/tryLoadMapImage
    ---   → 改为**显式传参 + 注入**，不靠全局状态。
    local GameBootstrap = require("systems.GameBootstrap")
    GameBootstrap.setDeps({
        GameState = GameState, TimeSystem = TimeSystem, UI = UI, GameUI = GameUI,
        Profile = Profile, MusicManager = MusicManager, SaveManager = SaveManager,
        DiplomacySystem = DiplomacySystem, LeaderSystem = LeaderSystem,
        getMapWidget = function() return mapWidget_ end,
        BuildMapWidget = function(...) return BuildMapWidget(...) end,
        BuildGameOverlays = function(...) return BuildGameOverlays(...) end,
        OnNewDay = function(...) return OnNewDay(...) end,
        tryLoadMapImage = function() return tryLoadMapImage() end,
    })
    GameBootstrap.run(factionId, camState, settings)
    end, {
        synchronous = synchronous == true,
        onComplete = function()
            assert(StartPreparation.isOwner() and StartPreparation.isBusy(), "提交必须仍持准备作业owner")
            -- 六步完成才挂新UI树并提交；家庭/身份的准备片不能提前被新根Render观察。
            if uiRoot_ then UI.SetRoot(uiRoot_) end
            currentPhase_, GameState.phase = "playing", "playing"
            print("[Main] 游戏开始：完整世界已提交，玩家势力 " .. tostring(factionId))
        end,
        onError = function()
            currentPhase_, GameState.phase = "preparing", "preparing"
        end,
    })
    if accepted and isolatePreviousGame then
        -- 旧局map/控件Render持同一GameState；只在直接重开时摘掉旧树，避免观察半世界。
        -- 不重建选国页、不碰地图渲染器；正常选国页的独立selectGS照常可渲染。
        uiRoot_ = UI.Panel { width = "100%", height = "100%", pointerEvents = "none" }
        UI.SetRoot(uiRoot_)
        -- 3D层有独立renderer视口；现有disable只摘视口，步骤3原enable再挂回。
        require("map.MapLayer").disable()
    end
    if accepted and synchronous then StartPreparation.pump() end
    return accepted and not StartPreparation.isFailed()
end

--- 正式接口只排队；不因SHOT_MODE默认同步，后续真实Update才推进。
function StartGame(factionId, camState, settings)
    return beginStartGame(factionId, camState, settings, false)
end

--- 显式同步兼容旧专项；运行同六步和失败保护，不用于生产或默认截图路径。
function StartGameSync(factionId, camState, settings)
    return beginStartGame(factionId, camState, settings, true)
end

-- ============================================================================
-- Build Game UI (Map + Overlays)
-- ============================================================================

--- 建地图层与地图 widget（3D shader 路线：P 社式 GPU 逐像素）
function BuildMapWidget()
    -- ⚠️ 2026-11-09 用户："我想切回2d的做法"。
    --   3D shader 路线的根本缺陷：颜色来自 province_id 位图（NEAREST → 硬方块台阶），
    --   边界来自 polygon 向量（平滑斜线）。两者来源不同、形状天然不一致 ——
    --   放大时色块边缘会突出或凹进线外（截图为证）。提高精度/混合颜色都贴不严。
    --   2D 矢量路线里颜色和边界**同一份多边形数据**，从根本上不会错位。
    --   置 false 即走 2D（MapRenderPass 的 2D 绘制段全部保留，只是被 shaderRenderer 短路）。
    --   想回 3D 只改这一个常量。
    local USE_SHADER_MAP = true

    local shaderRenderer = nil
    if USE_SHADER_MAP then
    do
        local ok, MapLayer = pcall(require, "map.MapLayer")
        if ok and MapLayer then
            -- 取色函数：政治视图（省 → 归属势力色）
            local colorFn, keyFn, occFn, occColorFn = MapLayer.makePoliticalFns(GameState)
            local ok2, sr = pcall(MapLayer.ensure, colorFn, keyFn, occFn, occColorFn)
            if ok2 and sr and not sr.failed then
                shaderRenderer = sr
                MapLayer.enable()
                print("[Main] 地图走 3D shader 路线")
                -- 🔴 2026-12-06：关掉 shader 的像素省界，改由 VectorBorderOverlay 画矢量线。
                --   原因：像素边界来自 province_id 位图，放大后必然是 texel 级方块，
                --   并且缩放时采到不同像素 → 边界闪烁（用户多次反馈）。
                --   矢量层在 zoom >= VectorBorderOverlay.MIN_ZOOM 时接管。
                if sr.forceProvinceBorder then
                    sr:forceProvinceBorder(false)
                    print("[Main] 已关闭 shader 像素省界（改由矢量层绘制）")
                end
                -- 被占条纹样式（2026-10-25）：选国页设置 → shader uniform
                --   stripeWidth: 1极细 2细 3中 4粗 → 周期 10/14/22/36 texel
                --   stripeScope: 1每省独立 2整片连续
                --   ⚠️ 周期表只放在 MapRenderer.stripePeriodFor，别在这里再写一份
                local csw = _G.CS_SETTINGS and tonumber(_G.CS_SETTINGS.stripeWidth) or 2
                local csr = _G.CS_SETTINGS and tonumber(_G.CS_SETTINGS.stripeScope) or 1
                local okMR, MRcfg = pcall(require, "map.MapRenderer")
                local period = (okMR and MRcfg.stripePeriodFor) and MRcfg.stripePeriodFor(csw) or 14
                if sr.setStripeStyle then
                    sr:setStripeStyle(period, csr == 1)
                end
            else
                -- 🔴 2026-11-18：把 pcall 吞掉的真实原因打出来（同 CountrySelect）。
                print("[Main] ⚠️ 3D 地图层创建失败 → 回退 2D 矢量")
                print("[Main]    原因：" .. tostring(sr))
            end
        end
    end
    else
        print("[Main] 地图走 2D 矢量路线")
    end

    -- 被占条纹样式（2026-10-25）：选国页设置 → 2D/3D 两条渲染路径都生效
    --   ⚠️ 必须在 MapRenderer.create 之前调：deps 是建图时拍快照的。
    do
        local ok, MR = pcall(require, "map.MapRenderer")
        if ok and MR then
            if MR.ApplyStripeSettings then MR.ApplyStripeSettings(_G.CS_SETTINGS) end
            -- 占领显示方式（2026-10-26）：保留条纹 / 直接占领
            if MR.ApplyOccStyle then MR.ApplyOccStyle(_G.CS_SETTINGS) end
        end
    end

    mapWidget_ = MapRenderer.create(GameState, shaderRenderer, {
        -- 视口对齐到地图 widget 区域（每帧由相机控制器回调）
        onSyncViewport = function(x, y, w, h)
            local MapLayer = require("map.MapLayer")
            MapLayer.syncRect(x, y, w, h)
        end,
    })
    Profile.mark("MapRenderer.create（地图 widget）")

    -- 地图回调注册已拆到 map/MapCallbacks.lua（2026-10-10，12 个回调）
    local MapCallbacks = require("map.MapCallbacks")
    MapCallbacks.setDeps({
        GameState = GameState, GameUI = GameUI, MilitarySystem = MilitarySystem,
        UI = UI, ActMode = ActMode,
        OnProvinceClicked = function(...) return OnProvinceClicked(...) end,
    })
    MapCallbacks.register(mapWidget_)

    -- 🔬 离屏诊断（2026-12-03）：SHOT_SELECT_PROV=<省id> 时自动选中一个省，
    --   用于截图验证"选中金边"。不设则无影响。
    if os.getenv and os.getenv("SHOT_SELECT_PROV") then
        local raw = os.getenv("SHOT_SELECT_PROV")
        local target = (raw ~= "auto") and tonumber(raw) or nil
        if not target then
            -- auto / 非数字 → 取第一个有主的省
            for _, p2 in ipairs(require("data.Provinces").data or {}) do
                local live = GameState.provinces and GameState.provinces[p2.id]
                if live and live.ownerId then target = p2.id; break end
            end
        end
        if target and mapWidget_ and mapWidget_.setSelectedProvince then
            mapWidget_:setSelectedProvince(target, "faction")
            print(string.format("[Main] SHOT_SELECT_PROV → 选中省 %d（按势力高亮）", target))
        end
    end

end

--- 建 UI 覆盖层（顶栏 / 省份面板 / 外交 / 消息…）
function BuildGameOverlays()
    -- 科技/事件两个回调已并入 ui/GameCallbacks.lua 的 registerExtra()（2026-10-11）

    -- Create UI overlays (top bar, province panel, diplomacy, messages)
    --   回调表已拆到 ui/GameCallbacks.lua（2026-10-10，30 个 on* 回调）
    local GameCallbacks = require("ui.GameCallbacks")
    GameCallbacks.setDeps({
        GameState = GameState, GameUI = GameUI, TimeSystem = TimeSystem,
        DiplomacySystem = DiplomacySystem, PolicySystem = PolicySystem,
        MapRenderer = MapRenderer, UI = UI,
        getMapWidget = function() return mapWidget_ end,
        ShowMainMenu = function(...) return ShowMainMenu(...) end,
        ShowSaveSlots = function(...) return ShowSaveSlots(...) end,
        ShowSwitchFaction = function(...) return ShowSwitchFaction(...) end,
        SwitchViewFaction = function(...) return SwitchViewFaction(...) end,
    })
    GameCallbacks.registerExtra()
    gameUIPanel_ = GameUI.create(GameState, GameCallbacks.build())

    -- 声明式 UI 宿主（2026-09-13）：挂覆盖层 + 注册"游戏能做的动作"
    --   面板描述在 data/Panels.lua（模组可照样加自己的）
    do
        local UIPanelHost = require("ui.UIPanelHost")
        require("data.Panels")                      -- 注册内置面板描述
        UIPanelHost.attach(gameUIPanel_)
        UIPanelHost.registerAction("speed_up", function()
            TimeSystem.increaseSpeed(); GameState.paused = false
        end)
        UIPanelHost.registerAction("speed_down", function()
            TimeSystem.decreaseSpeed(); GameState.paused = false
        end)
        UIPanelHost.registerAction("toggle_pause", function()
            TimeSystem.togglePause()
        end)
        UIPanelHost.registerAction("open_policy", function()
            UIPanelHost.close()
            if GameUI.togglePolicyPanel then GameUI.togglePolicyPanel() end
        end)
        UIPanelHost.registerAction("focus_province", function(arg)
            local pid = tonumber(arg)
            if pid and mapWidget_ and mapWidget_.focusProvince then
                UIPanelHost.close()
                mapWidget_:focusProvince(pid, 2.0)
            end
        end)
        print("[Main] 声明式 UI 宿主已挂载（面板：" .. tostring(#require("ui.UIDesc").list()) .. " 块）")
    end

    -- Build root: map behind, UI overlays in front
    -- ⚠️ 2026-11-09：3D shader 层在根面板**下面**，根面板必须透明才能露出它。
    --   （2D 路线时要用不透明底防手机透白底；现在回到 3D，改回透明。）
    uiRoot_ = UI.Panel {
        id = "gameRoot",
        width = "100%",
        height = "100%",
        backgroundColor = { 12, 18, 30, 0 },
        children = {
            -- Map occupies full screen
            mapWidget_,
            -- UI overlay on top (pointerEvents = box-none for pass-through)
            gameUIPanel_,
        }
    }

    -- 准备作业内先只构树；六步全部成功由onComplete一次性挂根。
    -- 同步读档不属于准备owner，保持原立即挂根行为。
    if not StartPreparation.isOwner() then UI.SetRoot(uiRoot_) end
end

--- 一次性建好整个游戏界面（地图 widget + UI 覆盖层）
function BuildGameUI()
    BuildMapWidget()
    BuildGameOverlays()
end
-- ============================================================================
-- Province Click Handler
-- ============================================================================
-- 国交行动已拆到 ui/ActMode.lua；初始化在文件顶部（见 ActMode.install()）。


-- 地图点省分发（2026-10-10 拆到 map/ProvinceClickHandler.lua，66 行）
--   ⚠️ 全局名 OnProvinceClicked 保留（MapCallbacks 的 onProvinceClick 转发调它）。
local ProvinceClickHandler = require("map.ProvinceClickHandler")
ProvinceClickHandler.setDeps({
    GameState = GameState, GameUI = GameUI, ActMode = ActMode,
    getMapWidget = function() return mapWidget_ end,
    IsActModeTarget = function(...) return IsActModeTarget(...) end,
    RunInteractionOnProvince = function(...) return RunInteractionOnProvince(...) end,
})
function OnProvinceClicked(provinceId) return ProvinceClickHandler.onProvinceClicked(provinceId) end

-- ============================================================================
-- Time Callbacks
-- ============================================================================

-- 每月结算（2026-10-10 拆到 systems/MonthlyTick.lua，105 行）
--   ⚠️ checkGameOver 用**延迟注入**：CheckGameOver 定义在本文件更靠后的位置，
--   这里先给一个转发闭包（调用时才解析 _G.CheckGameOver），避免前向引用拿到 nil。
local MonthlyTick = require("systems.MonthlyTick")
local StaggeredAI = require("systems.StaggeredAI")
MonthlyTick.setDeps({
    GameState = GameState, TimeSystem = TimeSystem, EconomySystem = EconomySystem,
    DiplomacySystem = DiplomacySystem, AIManager = AIManager, PolicySystem = PolicySystem,
    checkGameOver = function() return CheckGameOver() end,
})
MonthlyTick.install()

-- 考课（2026-10-19 考课制批 3）：两年一考全国县令。
--   挂 month 钩子（**不用 year 钩子**——year 在建局/读档时也会 fire，会误触发考课）。
require("systems.AssessmentSystem").install()


function OnNewDay(t)
    -- （军队行军已改为每帧推进，见 HandleUpdate；
    --   政策的"实施进度"2026-09-16 已废弃 —— 政策点即生效，没有再按天推进的东西）

    -- 资源注册表：结算"每天 +N"的注册型资源（2026-09-13）
    local Resources = require("data.Resources")
    for _, faction in pairs(GameState.factions) do
        if faction.alive then
            Resources.settleDaily(GameState, faction)
        end
    end

    -- 侠客游历（2026-10-24 批 2）：逐跳推进，最多每天走一跳。
    do
        local Travel = require("systems.WandererTravel")
        local Context = require("core.PlayerContext")
        -- 玩家扮演的侠客
        local me = Context.getPerson(GameState)
        if me and me.isWanderer then Travel.tick(GameState, me) end
        -- 其他侠客（AI 驱动的将来接；现在只有玩家这一个会走）
        for _, c in ipairs(GameState.wanderers or {}) do
            if me == nil or c.id ~= me.id then
                if c.personal and c.personal.travel then Travel.tick(GameState, c) end
            end
        end
    end
    -- 只登记稳定ID到期任务，日回调不在月锁里直接跑非紧急AI。
    StaggeredAI.onDay(GameState, t)
end

-- ============================================================================
-- Victory / Defeat Check
-- ============================================================================

function CheckGameOver()
    -- 🔧 无势力模式（玩家未选择势力）：不判定胜负
    if not GameState.playerFactionId then return end
    local player = GameState.getPlayerFaction()
    if not player or not player.alive then
        require("core.PlayerContext").sync(GameState)
        GameState.phase = "playing"
        return
    end

    -- Check if player controls all provinces
    local allOwned = true
    for _, prov in pairs(GameState.provinces) do
        if prov.ownerId ~= GameState.playerFactionId then
            allOwned = false
            break
        end
    end

    if allOwned then
        currentPhase_ = "gameover"
        GameState.addMessage("天下一统！你赢得了最终胜利！", "system")
        TimeSystem.pause()
        ShowGameOverScreen(true)
    end
end

-- 胜负结算画面（2026-10-10 拆到 ui/GameOverScreen.lua，44 行）
--   ⚠️ 全局名 ShowGameOverScreen 保留（CheckGameOver 调它）。
local GameOverScreen = require("ui.GameOverScreen")
GameOverScreen.setDeps({
    GameState = GameState, TimeSystem = TimeSystem, UI = UI,
    getUiRoot = function() return uiRoot_ end,
    StartGame = function(...) return StartGame(...) end,
})
function ShowGameOverScreen(victory) return GameOverScreen.show(victory) end

-- ============================================================================
-- Frame Update
-- ============================================================================

-- 每帧主循环（2026-10-10 拆到 systems/FrameLoop.lua，97 行）
--   ⚠️ 全局函数名 HandleUpdate 必须保留：Start() 里 SubscribeToEvent("Update","HandleUpdate")
--   按**名字**找函数，转发不可省。
local FrameLoop = require("systems.FrameLoop")
FrameLoop.setDeps({
    GameState = GameState, GameUI = GameUI, TimeSystem = TimeSystem,
    StaggeredAI = StaggeredAI,
    MilitarySystem = MilitarySystem, MusicManager = MusicManager, MainMenu = MainMenu,
    ScenarioEditor = ScenarioEditor, UI = UI, OffscreenHarness = OffscreenHarness,
    ExitActMode = function() return ExitActMode() end,
    getPhase = function() return _G.__getPhase and _G.__getPhase() end,
    getGameUIPanel = function() return _G.__getGameUIPanel and _G.__getGameUIPanel() end,
})
function HandleUpdate(eventType, eventData)
    -- 任何旧弹窗/Context/玩法钩子都不能观察半建世界；本帧只泵一次共享准备预算。
    if StartPreparation.isBusy() or currentPhase_ == "preparing" then
        return FrameLoop.handleUpdate(eventType, eventData)
    end
    if deferredHarnessStart_ then
        deferredHarnessStart_ = false
        OffscreenHarness.start()
    end
    -- 缺依赖提示：UI 根还没建好时排队，等根节点就绪再弹（2026-10-29）
    local okD, MDD = pcall(require, "ui.MissingDepsDialog")
    if okD and MDD and MDD.tick then
        MDD.tick(function() return _G.__getUiRoot and _G.__getUiRoot() end)
    end
    return FrameLoop.handleUpdate(eventType, eventData)
end

-- ============================================================================
-- Key Input
-- ============================================================================

-- 键盘输入（2026-10-11 拆到 systems/KeyInputHandler.lua，41 行）
--   ⚠️ 全局名 HandleKeyDown 必须保留：Start() 里 SubscribeToEvent("KeyDown","HandleKeyDown")
--   按**名字**找函数。
local KeyInputHandler = require("systems.KeyInputHandler")
KeyInputHandler.setDeps({
    GameState = GameState, GameUI = GameUI, TimeSystem = TimeSystem,
    ExitActMode = function() return ExitActMode() end,
    getPhase = function() return _G.__getPhase and _G.__getPhase() end,
    getMapWidget = function() return _G.__getMapWidget and _G.__getMapWidget() end,
})
function HandleKeyDown(eventType, eventData) return KeyInputHandler.handleKeyDown(eventType, eventData) end
