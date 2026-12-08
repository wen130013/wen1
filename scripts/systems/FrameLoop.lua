-- ============================================================================
-- FrameLoop.lua — 每帧主循环（2026-10-10 从 main.lua 拆出，97 行）
--
-- 顺序：国交右键取消 → 音乐 → 主菜单动画 → 编辑器 → [非 playing 直接返回]
--   → 时间推进 → 军队行军+战斗 → AI 和谈弹窗 → 事件队列 → 离屏钩子
--   → 声明式面板刷新 → UI 标签刷新。
--
-- 拆分模式：导出 M.handleUpdate(eventType, eventData)；只读状态用 getter 注入。
-- ============================================================================

local M = {}
local MonthWork = require("core.MonthWork")
local Preparation = require("core.StartPreparation")
local FrameBudget = require("core.FrameBudget")

---@type table<string, any>
local deps = {}

local function handleUpdate(eventType, eventData)
    local dt = eventData["TimeStep"]:GetFloat()

    -- 独立开局栅栏先于任何Context/游戏UI/编辑器/历法读取；完成片也直接return。
    -- busy期间dt不补入新局，且单帧不可循环pump重置共享6ms预算。
    if Preparation.isBusy() or deps.getPhase() == "preparing" then
        deps.MusicManager.update(dt)
        Preparation.pump()
        return
    end
    if deps.getPhase() == "playing" then Preparation.noteFirstUpdate() end

    -- 国交行动模式：右键 = 取消（和 ESC 一样，手机上也能用两指/长按以外的方式退出）
    if deps.GameUI.isActMode() and input:GetMouseButtonPress(MOUSEB_RIGHT) then
        deps.ExitActMode()
    end


    -- 音乐交叉淡化每帧驱动（主菜单/游戏均需）
    deps.MusicManager.update(dt)

    -- 主菜单入场动画驱动
    deps.MainMenu.update(dt)

    -- 编辑器帧驱动（首帧全图对焦等）
    if deps.getPhase() == "editor" and deps.ScenarioEditor.onUpdate then
        deps.ScenarioEditor.onUpdate(dt)
    end

    local resumed = false
    local gameHours, realSeconds = 0, 0
    -- 异常后的日期/军账不可继续；留Render和非玩法音乐，整局恢复另走入口guard。
    if deps.TimeSystem.isFailed() then return end
    if MonthWork.isBusy() then
        MonthWork.pump()
        if MonthWork.isPending() then return end
        -- 续原监听；Time拥有原dt/需求，忙时现实dt从未补入，也不重算军时。
        local complete
        complete, gameHours, realSeconds = deps.TimeSystem.update(0)
        if MonthWork.isPending() or not complete then return end
        MonthWork.release()
        resumed = true
    end

    -- 当前死亡/pending的轻补偿在阶段return前，非每帧全世界扫描。
    if not resumed then require("core.PlayerContext").sync(deps.GameState) end
    if deps.getPhase() ~= "playing" then return end

    if not resumed then
        local staggered = deps.StaggeredAI
        if staggered then
            if staggered.isFailed(deps.GameState) then return end
            if not deps.TimeSystem.isPaused() then
                staggered.pump(deps.GameState, { canStart = FrameBudget.canStart })
                FrameBudget.checkpoint("ai.daily")
                if staggered.isFailed(deps.GameState) then return end
            end
        end
        -- AI日界续点只续当前dt；不把等待中的新dt叠加为无限时间债。
        local complete
        complete, gameHours, realSeconds = deps.TimeSystem.update(dt)
        if MonthWork.isBusy() or not complete then return end
    end

    -- 1-6保原连续fractional军时/原dt一次；最高逐hour hook已提交，不重复乘观测速率。
    if gameHours > 0 then
        deps.MilitarySystem.updateArmies(deps.GameState, gameHours, realSeconds)
        deps.MilitarySystem.processBattles(deps.GameState, gameHours)
    end

    -- 战争警报（弹框 + 暂停）已于 2026-09-18 删除（用户："删掉战争警报的暂停 + 弹红框，
    -- 改右上角普通通知"）：战斗开始/结束只发 notify 消息 → 挂到顶栏下右侧的通知条。
    -- 时间**不再被战斗打断**；玩家想议和时点右下角战旗进和谈。

    -- AI 求和玩家：弹出和平谈判窗口等玩家决定
    --
    -- ⚠️ 必须核对这份和谈**是发给"现在这个玩家国家"的**（2026-09-15 换视角）：
    --    pendingPeace 挂在全局状态里，换国家/切看海之后它**不会自己消失**。
    --    只判"有没有 pendingPeace"的话：换成别国后这个旧弹窗照样弹，
    --    而点「接受/拒绝」走的是 respondPendingPeace，里头按 `pending.targetId` 结算
    --    —— 也就是**以旧国家的身份**割地赔款，替别国做了主。
    --    加这一条后：旧弹窗自动不显示，那份和谈仍留在状态里，换回去还会再弹。
    local pendingPeace = deps.GameState.pendingPeace
    if pendingPeace and pendingPeace.targetId == deps.GameState.playerFactionId
        and deps.getGameUIPanel()
        and not deps.GameUI.isPeaceDialogVisible() then
        deps.GameUI.showPeaceDialog(deps.GameState, {
            mode = "respond",
            proposerId = pendingPeace.proposerId,
            targetId   = pendingPeace.targetId,
            terms      = pendingPeace.terms,
        })
        -- 诊断（2026-09-19）：和约弹窗应让游戏暂停
        print("[Peace] 和约弹窗打开：暂停=" .. tostring(deps.TimeSystem.isPaused()))
    end

    -- 事件处理（2026-09-16 改版 · 用户拍板）：
    --   🔴 时间不暂停；事件挂成"顶栏下的小条"，点开才弹框（是否自动展开由设置开关决定）；
    --   关掉弹框 ≠ 放弃事件——小条常驻，直到做出选择
    --
    -- ⚠️ 和上面的和谈一样，要核对事件**是发给"现在这个玩家国家"的**（2026-09-15 换视角）：
    --    事件在生成那一刻记下了 factionId，换国家后这个旧事件不会自己消失。
    --    不核对的话：换成晋国了，齐国的旧事件还弹出来；点选项走 EventSystem.choose，
    --    里头按 `p.factionId` 结算 —— 效果落到齐国头上，等于替别国做抉择。
    do
        local EventSystem = require("systems.EventSystem")
        -- 2026-09-16：支持多条——过滤出"发给当前玩家"的事件（换视角后旧玩家的遗留事件不挂）
        local pendingAll = EventSystem.getPendingList() or {}   --[[@as table[] ]]
        local list = {}
        for _, p in ipairs(pendingAll) do
            if p.factionId == deps.GameState.playerFactionId then
                list[#list + 1] = p
            end
        end
        deps.GameUI.updatePendingEvent(list, deps.GameUI.isEventAutoPopup())

        -- 离屏验证钩子已拆到 dev/deps.OffscreenHarness.lua（2026-10-10，43 个 SHOT_* 钩子）
        --   ⚠️ 初始化在文件顶部（Start 里也要用同一份 deps）
        deps.OffscreenHarness.run()
    end

    -- 声明式面板：刷新绑定值（宿主内部按 10 次/秒限流）
    require("ui.UIPanelHost").refresh()

    -- Update deps.UI labels
    if deps.getGameUIPanel() then
        deps.GameUI.update(deps.GameState, deps.TimeSystem)
    end

    -- Update message log from game state
    local msgs = deps.GameState.getRecentMessages(5)
    if msgs and #msgs > 0 then
        -- deps.GameUI.refreshMessages() is called inside deps.GameUI.update
    end
end


-- xpcall/finally使早return和故障也结束本帧；pump内部不能重新beginFrame续杯。
function M.handleUpdate(eventType, eventData)
    FrameBudget.beginFrame(eventData["TimeStep"]:GetFloat())
    local ok, err = xpcall(function() handleUpdate(eventType, eventData) end, debug.traceback)
    FrameBudget.endFrame()
    if not ok then error(err, 0) end
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, TimeSystem, MilitarySystem, StaggeredAI?, MusicManager, MainMenu, ScenarioEditor, UI, OffscreenHarness, ExitActMode, getPhase, getGameUIPanel }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
    -- 让 FrameBudget 知道"现在有协作式后台作业在跑"。
    --   有作业时直接用满当帧可达预算，不再从 6ms 慢升 640 帧（那要 25 秒）。
    --   作业每个 checkpoint 都会让出，给少了只会把总时长拉长。
    FrameBudget.setBusyProbe(function()
        return MonthWork.isBusy() or Preparation.isBusy()
    end)
    deps.TimeSystem.setBackpressure(function()
        local ai = deps.StaggeredAI
        return ai ~= nil and (ai.isFailed(deps.GameState) or ai.hasDueBacklog(deps.GameState))
    end)
    deps.TimeSystem.setHourAdvance(function(hours, realSeconds)
        deps.MilitarySystem.updateArmies(deps.GameState, hours, realSeconds)
        deps.MilitarySystem.processBattles(deps.GameState, hours)
        FrameBudget.checkpoint("military.hour")
    end)
end

return M
