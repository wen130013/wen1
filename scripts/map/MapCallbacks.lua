-- ============================================================================
-- MapCallbacks.lua — 地图 widget 回调注册（2026-10-10 从 main.lua 拆出，149 行）
--
-- 12 个回调：UI 遮挡判定 / 点省 / 涂抹 / 军队移动目标 / 清除高亮 / 点军队旗 /
--   点驻军旗 / 点战斗行 / 调军入口。
--
-- 拆分模式：导出 M.register(mapWidget)；依赖通过 setDeps 注入。
--   mapWidget 由调用方创建后传入（本模块不持有它）。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

--- 给地图 widget 挂上全部回调
---@param mapWidget table MapRenderer.create() 的返回值
function M.register(mapWidget)
    -- deps.UI 遮挡（2026-09-19 用户："我点那个上面不会透过这个框直接点到后边的领土"）：
    --   点击落在浮层面板（征召/研究/战争条）上时，地图这边直接吞掉，不去选省
    mapWidget.pointerBlockCheck = function(x, y)
        return deps.GameUI.isPointOverPanel(x, y)
    end

    -- Set up province click handler
    mapWidget.onProvinceClick = function(provinceId)
        deps.OnProvinceClicked(provinceId)
    end

    -- 地图"涂抹/点选"统一入口（2026-09-16 泛化）：
    --   ① 和平条约选省（可索取省才涂）② 国交行动（点/涂抹国家即执行）
    mapWidget.onPaintProvince = function(provinceId, forceSelect)
        if deps.GameUI.isPeacePickMode() then
            deps.GameUI.togglePeaceProvincePick(provinceId, forceSelect)
        elseif deps.GameUI.isActMode() then
            RunInteractionOnProvince(provinceId, forceSelect == true)
        end
    end

    -- 一次涂抹结束（松开鼠标）：把"这次涂抹已处理过的国家"清掉
    mapWidget.onPaintEnd = function()
        deps.ActMode.clearPainted()
    end

    -- 哪些省能被涂（按下起点判定：可涂省上按住才涂抹，否则拖动地图）
    mapWidget.isPaintable = function(provinceId)
        if deps.GameUI.isPeacePickMode() then
            return deps.GameUI.isProvincePickable(provinceId)
        elseif deps.GameUI.isActMode() then
            return IsActModeTarget(provinceId)
        end
        return false
    end

    -- Army move target selected on map（2026-09-26：改成寻路，可点任意省）
    mapWidget.onArmyMoveTarget = function(fromId, toId)
        local prov = deps.GameState.getProvince(fromId)
        local target = deps.GameState.getProvince(toId)
        if not prov or not target then return end
        local pid = deps.GameState.playerFactionId
        if not require("core.PlayerContext").requireAction(deps.GameState, "调军", pid) then return end
        -- 调军数量由玩家在军队面板里选（2026-10-04 用户："仿照他们去弄"）：
        --   原来是固定派一半、玩家没法选；现在读面板输入框，
        --   面板没开/没填时退回"一半"（保持旧行为兜底）。
        local moveSize = deps.GameUI.moveWanted and deps.GameUI.moveWanted() or 0
        if moveSize < 1 then
            moveSize = math.max(1, math.floor((prov.garrison or 0) * 0.5))
        end
        if moveSize < 1 then return end
        -- orderMove：BFS 找路 → 逐段行军（不是只能走相邻一步）
        local ok, result = deps.MilitarySystem.orderMove(deps.GameState, pid, fromId, toId, moveSize)
        if ok then
            -- 传 pid 启用通行权过滤（只走自家/无主/交战国，中立国绕开）
            local path = deps.MilitarySystem.findPath(deps.GameState, fromId, toId, pid)
            local hops = path and (#path - 1) or 1
            deps.GameState.addMessage(string.format("从 %s 调军 %d 前往 %s（%d 段路程）",
                prov.name, moveSize, target.name, hops), "military")
        else
            deps.GameState.addMessage("调军失败: " .. tostring(result), "warning")
        end
    end

    -- 面板关闭时清掉地图高亮（2026-09-23 用户："关闭详情（点叉号）…为什么这个区块还是发亮"）：
    --   省份选中高亮 + 军队旗的沿形金光。**只在用户主动关面板/点空白时调** ——
    --   程序化 hide（点别的省顺手收起）不能调，否则会把刚设上的新高亮也清掉。
    deps.GameUI.onClearMapHighlight = function()
        if mapWidget and mapWidget.clearSelectionHighlight then
            mapWidget:clearSelectionHighlight()
        end
    end

    -- 点击地图上的军队旗标 → 打开军队详情面板（2026-09-23 用户："点击军队 → 弹出界面"；
    --   行军中的军队也能点开 → 随时拦截/改道，避开 AoH3"移动中点不到"的坑）
    mapWidget.onArmyClick = function(army)
        if not deps.GameState.playerFactionId then return end   -- 观战模式不给开操作面板
        deps.GameUI.hideProvincePanel()
        -- 高亮**二选一**（2026-09-23 用户："点区块发亮之后再点军队旗，为什么区块还发亮"）：
        --   选中军队 = 取消省选中 → 地图上的省高亮熄灭，只留旗子的沿形金光
        mapWidget:setSelectedProvince(nil)
        deps.GameUI.showUnitPanel(army, "army")
    end

    -- 点击省上的驻军旗 → 只开左下角驻军面板，不走省份点击
    --   （旗面经常压到邻省边界；穿透选省会弹左上角省份面板，或选中错误的省）
    --   返回 false = 这次不拦截，交给省份点击（选地区 / 和谈涂抹 / 国交行动）
    mapWidget.onGarrisonClick = function(provId)
        if not deps.GameState.playerFactionId then return false end
        if deps.GameUI.isArmyPickMode and deps.GameUI.isArmyPickMode() then return false end
        if deps.GameUI.isPeacePickMode and deps.GameUI.isPeacePickMode() then return false end
        if IsActMode and IsActMode() then return false end
        local prov = deps.GameState.getProvince(provId)
        if not prov or prov.isWasteland or (prov.garrison or 0) <= 0 then return false end
        print(string.format("[Main] 点击驻军旗: %s (ID:%s) 兵力 %d — 只开驻军面板，不选省",
            tostring(prov.name), tostring(provId), prov.garrison or 0))
        deps.GameUI.hideProvincePanel()
        -- 同 onArmyClick：省高亮熄灭，只留这面旗的金光（2026-09-23 用户反馈）
        mapWidget:setSelectedProvince(nil)
        deps.GameUI.showUnitPanel({ provId = provId }, "garrison")
        return true
    end

    -- 点击战斗行（2026-09-26 用户："交战中也可以看到他们的士气"）
    --   交战中双方都已从 armies/驻军里移出（由 battle 对象接管），
    --   所以必须单独给战斗行一个点击入口，否则战斗期间完全看不到士气。
    --   只读面板：显示攻守双方各自的兵力 + 士气。
    mapWidget.onBattleClick = function(battle, provId)
        if not deps.GameState.playerFactionId then return false end
        if deps.GameUI.isArmyPickMode and deps.GameUI.isArmyPickMode() then return false end
        if deps.GameUI.isPeacePickMode and deps.GameUI.isPeacePickMode() then return false end
        if IsActMode and IsActMode() then return false end
        if not battle then return false end
        print(string.format("[Main] 点击战斗行: 省 %s — 显示双方兵力/士气", tostring(provId)))
        deps.GameUI.hideProvincePanel()
        mapWidget:setSelectedProvince(nil)
        -- 把省 id 挂上去：面板标题要显示"交战中 · 某省"
        battle.provId = provId
        deps.GameUI.showUnitPanel(battle, "battle")
        return true
    end

    -- 军队面板「移动」按钮（2026-09-26 改为 AoH3 式：点按钮 → 点**任意**目标省）
    --   旧版只能点相邻的绿色省（enterArmyMoveMode 用 neighbors 列表）——
    --   手机上要先看清哪块是相邻的、还只能走一步，很别扭。
    --   现在：点「调军」→ 进入待选目标状态 → 点地图上任意省 → 自动 BFS 寻路走过去。
    deps.GameUI.startArmyMove = function(fromId)
        if not require("core.PlayerContext").requireAction(deps.GameState, "调军", deps.GameState.playerFactionId) then return end
        local prov = deps.GameState.getProvince(fromId)
        if not prov then return end
        -- 门槛已去掉（2026-09-28）：只要还有驻军就能调（同上一条注释）
        local garrison = prov.garrison or 0
        if garrison < 1 then
            deps.GameState.addMessage("该省没有驻军，无法调军", "warning")
            return
        end
        if mapWidget then
            -- ⚠️ 必须先收起军队详情面板（2026-09-26 用户："点击我的军队然后点击个区域
            --   为什么他没有办法去往这个地方"）：
            --   左下角 unitPanelBox 是**全屏容器**，isPointOverPanel 会用它吞掉点击
            --   （见 deps.GameUI.isPointOverPanel）→ 面板开着时，左半屏的目标省全点不动。
            --   进调军模式就该让出地图，选完目标再按需要打开。
            --   2026-10-04：**先记下调军数量**再关面板 —— hideUnitPanel 会清 unitTarget，
            --   关掉后就查不到驻军了，数量会退回"一半"（用户报的正是这个 bug）。
            if deps.GameUI.beginArmyMoveCount then deps.GameUI.beginArmyMoveCount(garrison) end
            deps.GameUI.hideUnitPanel()
            if deps.GameUI.onClearMapHighlight then deps.GameUI.onClearMapHighlight() end
            mapWidget:enterArmyMoveMode(fromId)   -- 不传邻居 = 任意省都可选
            deps.GameState.addMessage("请在地图上点选目标省份", "info")
        end
    end
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, MilitarySystem, UI, ActMode, OnProvinceClicked }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
