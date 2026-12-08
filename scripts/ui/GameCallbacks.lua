-- ============================================================================
-- GameCallbacks.lua — GameUI 回调表（2026-10-10 从 main.lua 拆出，246 行）
--
-- 拆分模式：导出 M.build() 返回整张回调表（29 个 on* 回调），
--   依赖（系统模块／mapWidget_／跨面板函数）通过 setDeps 注入。
--
-- 内容：速度／暂停／调军／国交行动／和谈提交与收尾／外交开关／自身与朝廷面板／
--   政策与变法／科技／地图模式／缩放／和平选择／存档读档／换国旁观／音乐／退出。
-- ============================================================================

local M = {}
local Context = require("core.PlayerContext")

---@type table<string, any>
local deps = {}

--- 返回 GameUI.create 用的整张回调表
---@return table
function M.build()
    return {
        onSpeedChange = function(delta)
            local steps = math.abs(delta)
            for _ = 1, steps do
                if delta > 0 then
                    deps.TimeSystem.increaseSpeed()
                else
                    deps.TimeSystem.decreaseSpeed()
                end
            end
            local idx, speedName = deps.TimeSystem.getSpeed()
            deps.GameState.speed = idx
            deps.GameState.paused = false
            print("[Main] 速度调整: " .. speedName)
        end,

        onPauseToggle = function()
            deps.TimeSystem.togglePause()
            local paused = deps.TimeSystem.isPaused()
            deps.GameState.paused = paused
            deps.GameState.speed = paused and 0 or (select(1, deps.TimeSystem.getSpeed()))
            local status = paused and "暂停" or "继续"
            print("[Main] " .. status)
        end,

        onSetSpeed = function(index)
            deps.TimeSystem.setSpeed(index)
            deps.TimeSystem.resume()   -- 切速度档 = 继续游戏（修复暂停后点档时间不走的 bug）
            local idx, speedName = deps.TimeSystem.getSpeed()
            deps.GameState.speed = idx
            deps.GameState.paused = false
            print("[Main] 速度设置: " .. speedName)
        end,

        onMoveArmy = function(fromId)
            -- Enter army move mode: let the player pick a target province on the map
            local prov = deps.GameState.getProvince(fromId)
            if not prov then return end
            if not Context.requireAction(deps.GameState, "调军", deps.GameState.playerFactionId) then return end
            -- 门槛已去掉（2026-09-28 用户："去掉门槛"）：
            --   原来要求驻军 ≥500 才能调军，但调军固定派**一半** →
            --   打完仗兵力掉到 500 以下就**再也派不出去**（用户："第二次尝试派军
            --   结果发现这回就不行了"）。现在只要 >0 就能调。
            local garrison = prov.garrison or 0
            if garrison < 1 then
                deps.GameState.addMessage("该省没有驻军，无法调军", "warning")
                return
            end
            local neighbors = prov.neighbors or {}
            if #neighbors == 0 then
                deps.GameState.addMessage("该省份没有相邻领地", "info")
                return
            end
            -- Activate army move mode on the map widget
            if deps.getMapWidget() then
                deps.getMapWidget():enterArmyMoveMode(fromId, neighbors)
                deps.GameState.addMessage("请在地图上选择调军目标（绿色高亮省份）", "info")
            end
        end,

        -- 省份面板里的国交行动按钮（点别国省份 → 暗杀/间谍/宣战…）
        onInteraction = function(actionId, targetFactionId)
            RunInteraction(actionId, targetFactionId)
        end,

        -- 外交面板的行动栏：点一个 → 关面板 → 地图进入"点/涂抹国家即执行"模式
        onStartActMode = function(actionId)
            EnterActMode(actionId)
        end,
        onExitActMode = function()
            ExitActMode()
        end,

        -- 2026-09-16 删：onDeclareWar（省份面板/外交行的专属按钮都去掉了，
        --   操作统一走 RunInteraction，见 onInteraction / onStartActMode）

        -- 2026-09-16 删：onProposePeace（同上，走 RunInteraction 的 peace 分支）

        onSubmitPeace = function(cfg)
            local pid = deps.GameState.playerFactionId
            if not Context.requireAction(deps.GameState, "议和", pid) then return end
            -- 收集条约窗口的选择（选中省 / 赔款 / 附庸 / 吞并）
            local terms = cfg.terms or {}
            terms.provinces = {}
            for selPid, _ in pairs(deps.GameUI.getPeaceSelection()) do
                terms.provinces[#terms.provinces + 1] = selPid
            end
            terms.gold = deps.GameUI.getPeaceGold()
            terms.food = deps.GameUI.getPeaceFood()
            terms.vassal = deps.GameUI.getPeaceVassal()
            terms.annexAll = deps.GameUI.getPeaceAnnex()
            -- 灭国（吞并全部）是决定性胜利，附庸无意义，强制关掉
            if terms.annexAll then
                terms.vassal = false
            end
            local ok, reason = deps.DiplomacySystem.submitPeace(deps.GameState, pid, cfg.targetId, terms)
            if ok then
                deps.GameState.addMessage(reason, "diplomacy")
            else
                deps.GameState.addMessage("求和失败: " .. tostring(reason), "warning")
            end
            deps.GameUI.hidePeaceDialog()
        end,

        onCancelPeace = function()
            deps.GameUI.hidePeaceDialog()
        end,

        onAcceptPeace = function()
            local pending = deps.GameState.pendingPeace
            if not pending or not Context.requireAction(deps.GameState, "议和", pending.targetId) then return end
            local ok, reason = deps.DiplomacySystem.respondPendingPeace(deps.GameState, true)
            deps.GameState.addMessage(reason, "diplomacy")
            deps.GameUI.hidePeaceDialog()
        end,

        onRejectPeace = function()
            local pending = deps.GameState.pendingPeace
            if not pending or not Context.requireAction(deps.GameState, "议和", pending.targetId) then return end
            local ok, reason = deps.DiplomacySystem.respondPendingPeace(deps.GameState, false)
            deps.GameState.addMessage(reason, "diplomacy")
            deps.GameUI.hidePeaceDialog()
        end,

        -- 2026-09-16 删：onImproveRelation（同上，走 RunInteraction 的 improve 分支）

        onDiplomacyToggle = function()
            deps.GameUI.toggleDiplomacy(deps.GameState)
        end,

        -- 顶栏左上角拆成两个入口（2026-09-16 用户拍板）：
        --   自身 = 君主个人；朝廷 = 左官员 / 右后宫
        onToggleSelfPanel = function()
            deps.GameUI.toggleSelfPanel()
        end,
        onToggleCourtPanel = function()
            deps.GameUI.toggleCourtPanel()
        end,

        onPolicyToggle = function()
            deps.GameUI.togglePolicyPanel()
        end,

        onPolicyAxis = function(axisId, optionId)
            local pid = deps.GameState.playerFactionId
            if not Context.requireAction(deps.GameState, "调整政策", pid) then return end
            local ok, reason = deps.PolicySystem.setAxis(deps.GameState, pid, axisId, optionId)
            if not ok then
                deps.GameState.addMessage("调整政策失败：" .. tostring(reason), "warning")
            end
        end,

        onReformActivate = function(reformId)
            local pid = deps.GameState.playerFactionId
            if not Context.requireAction(deps.GameState, "变法", pid) then return end
            local ok, reason = deps.PolicySystem.activateReform(deps.GameState, pid, reformId)
            if not ok then
                deps.GameState.addMessage("变法失败: " .. tostring(reason), "warning")
            end
        end,

        onTechToggle = function()
            deps.GameUI.toggleTechPanel()
        end,

        onSetMapMode = function(mode)
            deps.GameState.mapMode = mode
            -- 地形模式（2026-09-19 用户：「文化」按钮改「地形」）：
            --   只设 mapMode —— 地形色/省界都在 deps.MapRenderer 的 LUT 里按 mapMode 判断
            if deps.getMapWidget() then deps.getMapWidget().lutDirty_ = true end
            if mode == "ally" and not deps.GameState.allyViewFactionId then
                deps.GameState.allyViewFactionId = deps.GameState.playerFactionId
            end
            local names = {
                political = "政治", region = "地区", war = "战争",
                ally = "盟友", resource = "资源", terrain = "地形",
            }
            -- 🔴 2026-11-18 修（用户："地图上的确是改为国家了但是右下角的按钮不是这样"）：
            --   原来只改 gameState.mapMode，**没通知面板刷新** —— 按钮高亮停在旧模式上。
            --   refreshMapModePanel 本身是按 gameState.mapMode 更新按钮的，补调即可。
            if deps.GameUI and deps.GameUI.refreshMapModePanel then
                deps.GameUI.refreshMapModePanel(deps.GameState)
            end
            deps.GameState.addMessage("切换到" .. (names[mode] or mode) .. "模式", "system")
        end,

        onZoomIn = function()
            if deps.getMapWidget() and deps.getMapWidget().zoomIn then
                deps.getMapWidget():zoomIn()
            end
        end,

        onZoomOut = function()
            if deps.getMapWidget() and deps.getMapWidget().zoomOut then
                deps.getMapWidget():zoomOut()
            end
        end,

        -- 和平会议：已选省份同步到地图金色高亮
        onPeaceSelectionChanged = function(ids)
            if not deps.getMapWidget() then return end
            local set = {}
            for _, pid in ipairs(ids or {}) do
                set[pid] = true
            end
            deps.getMapWidget().peaceSelectedIds = set
        end,

        -- 和平条约打开：镜头聚焦到被索取方领土 + 开启地图涂抹选省
        -- （仅 propose 模式开启涂抹；respond 模式只是展示条款，不拦截地图交互）
        onPeaceDialogOpened = function(cfg, gs)
            if not deps.getMapWidget() then return end
            local isPropose = cfg and cfg.mode == "propose"
            deps.getMapWidget().paintEnabled = isPropose
            if isPropose and cfg.terms then
                local ids = {}
                for _, item in ipairs(cfg.terms.provinceList or {}) do
                    ids[#ids + 1] = item.id
                end
                deps.getMapWidget():focusTerritory(ids, { paddingRatio = 0.12, maxZoom = 3.0 })
            end
        end,

        -- 和平条约关闭：关闭地图涂抹选省
        onPeaceDialogClosed = function()
            if not deps.getMapWidget() then return end
            deps.getMapWidget().paintEnabled = deps.GameUI.isActMode()   -- 条约关了，但国交行动模式可能还开着
            -- 🔴 2026-11-16 修（用户："停战合约关闭后点国家，最外部的亮圈出问题了"）：
            --   条约打开时涂过的省记在 peaceSelectedIds 里（MapRenderPass 画金色高亮），
            --   关闭时没清 → 那层旧高亮一直盖在地图上，与点国家时新设的整国描边叠加，
            --   看起来像"高亮坏了"。点别处会触发 onPeaceSelectionChanged 传空表才自愈。
            deps.getMapWidget().peaceSelectedIds = nil
        end,

        onSave = function()
            -- 打开存档位面板选择保存位置（空位直接存，覆盖需确认）
            deps.GameUI.hideSettings()
            deps.ShowSaveSlots("save")
        end,

        onLoadGame = function()
            deps.GameUI.hideSettings()
            deps.ShowSaveSlots("load")
        end,

        -- 换视角（2026-09-15）：同一局里换国家 / 切看海，**世界原样不动**（清单 E ③）
        --   两个入口都先关掉设置面板：切看海是**原地**换（deps.UI 根不换），
        --   不关的话设置面板会一直盖在游戏上。
        onSwitchFaction = function()
            deps.GameUI.hideSettings()
            deps.ShowSwitchFaction()
        end,

        onSpectate = function()
            deps.GameUI.hideSettings()
            deps.SwitchViewFaction(nil)
        end,

        -- 沙盒动作（2026-10-24）：面板里「切过去 / 变成游侠」走这两个回调。
        --   切换国家复用官方的 SwitchViewFaction（世界原样不动，只换视角）；
        --   变成游侠 = 用官方开局那条线造一个无国籍人物并绑定为玩家。
        sandbox = {
            switchFaction = function(factionId)
                deps.GameUI.hideSandboxPanel()
                deps.SwitchViewFaction(factionId)
            end,
            becomeWanderer = function()
                deps.GameUI.hideSandboxPanel()
                local gs = deps.GameState
                -- 2026-11-14：游侠并入 people 开关 —— 关掉人物时不允许变身。
                local peopleOn = true
                do
                    local okF, Features = pcall(require, "core.Features")
                    if okF and type(Features) == "table" and type(Features.on) == "function" then
                        peopleOn = Features.on("people")
                    end
                end
                if not peopleOn then
                    gs.addMessage("人物模组已关闭，不能切换为游侠", "info")
                    return
                end
                if gs.playerCharacterId then
                    gs.addMessage("当前已经是人物身份，不能再变成游侠", "info")
                    return
                end
                local W = require("systems.WandererSystem")
                local c = W.create(gs, {})
                gs.playerCharacterId = c.id
                gs.playerCharacterRecord = c
                gs.playerFactionId = nil            -- 脱离国家
                local PlayerContext = require("core.PlayerContext")
                PlayerContext.bind(gs, c.id)
                gs.addMessage("你已化作布衣游侠：" .. tostring(c.name), "system")
                print("[Sandbox] 切换为游侠：" .. tostring(c.name))
            end,
        },

        onToggleMusic = function(on)
            print("[Main] 音乐 " .. (on and "开" or "关") .. "（音乐系统开发中）")
        end,

        onExitToMenu = function()
            print("[Main] 返回主菜单")
            deps.ShowMainMenu()
        end,
    }
end

--- 注册不在回调表里的两个 GameUI 回调（2026-10-11 从 main.lua 的 BuildGameOverlays 并入）
---   科技开始研究 / 事件选项。依赖与 build() 完全相同，无需新增。
function M.registerExtra()
    -- 科技：点卡片 → 开始研究（2026-09-16）
    deps.GameUI.onTechStart = function(techId)
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function"
            and not Features.on("tech") then
            return
        end
        local TechSystem = require("systems.TechSystem")
        local f = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        if not f then return end
        if not Context.requireAction(deps.GameState, "研究", f.id) then return end
        local ok, err = TechSystem.startTech(deps.GameState, f, techId)
        if not ok then
            deps.GameState.addMessage("无法研究：" .. tostring(err), "warning")
        end
        deps.GameUI.refreshTechPanel(deps.GameState)
    end

    -- 事件弹窗：玩家点选项 → 交给 EventSystem 应用效果（事件系统 2026-09-13）
    deps.GameUI.onEventChoose = function(index)
        local pendingIndex = deps.GameUI.openEventIndex_ or 1
        local pending = require("systems.EventSystem").getPendingList()[pendingIndex]
        if not pending or not Context.requireAction(deps.GameState, "国家事件", pending.factionId) then return end
        -- 2026-09-16：多事件——按"打开时记下的第几条"精确处理
        local ok, err = require("systems.EventSystem").choose(
            deps.GameState, index, pendingIndex)
        deps.GameUI.openEventIndex_ = nil
        deps.GameUI.hideEventDialog()
        if ok then
            deps.GameState.addMessage("已做出抉择。", "system")
        else
            print("[Event] ⚠️ 选项处理失败：" .. tostring(err))
        end
        -- 处理完事件，时间继续（保持玩家原来的暂停偏好：这里默认恢复正常流速）
        deps.GameState.paused = false
        deps.TimeSystem.resume()
    end
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, TimeSystem, DiplomacySystem, PolicySystem, MapRenderer, UI, mapWidget_, ShowMainMenu, ShowSaveSlots, ShowSwitchFaction, SwitchViewFaction }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
