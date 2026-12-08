-- ============================================================================
-- OffscreenHarness.lua — 离屏验证钩子（2026-10-10 从 main.lua 拆出，391 行）
--
-- 43 个 SHOT_* / OCC_STYLE 环境变量钩子：开面板、切地图模式、注入点击、
--   造战斗、验证朝廷/科技/政策/事件/通知等。**只在离屏验证时生效**，
--   正式运行（无这些环境变量）时每个钩子都是"条件不成立、直接跳过"。
--
-- 拆分模式：导出 M.run()，由 HandleUpdate 在游戏逻辑之后调用；
--   依赖通过 setDeps 注入（含 getMapWidget 间接取地图）。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

--- 执行所有离屏钩子（无匹配环境变量时几乎无开销）
--- 离屏钩子的共享状态（Start 装填、Update 消费）
local state = {
    measurePlaysetCountdown_ = nil, measureRectCountdown_ = nil,
    switchCountdown_ = nil, switchThunk_ = nil,
    tapCountdown_ = nil, tapQueue_ = nil,
}

--- Start() 里的一次性钩子（读环境变量决定入口/预置数据/开面板）
---   正式运行（无 SHOT_* 环境变量）时全部条件不成立，无副作用。
function M.start()
    -- SHOT_MONTHDRIVE=<N> → 直接连推 N 个游戏月（离屏验证"按月结算"用）
    --   为什么不靠真实时间：默认速度下过一个游戏月要很久，离屏跑到一半进程就退了
    --
    -- 🔴 2026-11-18 重写：原实现直接 `OnNewMonth(nil)`，而 MonthlyTick.request
    --   要读 t.year/t.month → 每次运行必报 `attempt to index a nil value (local 't')`
    --   （这条错误在 lod4~lod8 每轮都出现 1 次，就是它）。
    --
    --   现在照 FrameLoop 的真实次序走：
    --     ① TimeSystem.update(dt) 推进历法，跨月时 fire("month") → OnNewMonth(t)
    --     ② 月结是协作式作业，跨月后必须 MonthWork.pump() 一帧一帧跑到 finished，
    --        再 TimeSystem.update(0) 续原监听、MonthWork.release() 解锁
    --   ⚠️ 不在这里 Manual（手动）调 OnNewMonth：那会绕过月锁语义，测不出真实开销。
    if os.getenv and os.getenv("SHOT_MONTHDRIVE") and deps.getPhase() == "playing" then
        local n = tonumber(os.getenv("SHOT_MONTHDRIVE")) or 1
        local Resources = require("data.Resources")
        local TimeSystem = require("core.TimeSystem")
        local MonthWork = require("core.MonthWork")
        local function dumpRes(tag)
            local f = deps.GameState.getPlayerFaction()
            if not f then return end
            local parts = {}
            for _, d in ipairs(Resources.list()) do
                if not Resources.isBinding(d) and d.computed == nil then
                    parts[#parts + 1] = string.format("%s=%d", tostring(d.name),
                        math.floor(Resources.get(f, d.id) or 0))
                end
            end
            print(string.format("[MonthDrive] %s | 金=%d 粟=%d | %s", tag,
                math.floor(f.gold or 0), math.floor(f.food or 0), table.concat(parts, " ")))
        end
        dumpRes("推之前")
        -- dt 单位是**秒**：1 速 = 24 游戏小时/秒 → 一个月 720 小时 = 30 秒。
        --   多喂 1 秒保证跨过整点边界，不依赖起始 hour。
        TimeSystem.setSpeed(3)
        if TimeSystem.isPaused() then TimeSystem.resume() end
        local StaggeredAI = require("systems.StaggeredAI")
        local pushed, guard = 0, 0
        while pushed < n and guard < n * 200 do
            guard = guard + 1
            local y0, m0 = TimeSystem.getTime()
            -- ① 推进历法。返回 complete=false 只表示"本 dt 没走完"（多半是撞上月锁），
            --   不是失败 —— update 内部会续挂起的批次，下面 pump 完月结再回来即可。
            TimeSystem.update(31)
            -- ② 月结作业：一帧一帧 pump 到 finished（真实 FrameLoop 每帧也只 pump 一次）
            if MonthWork.isBusy() then
                while MonthWork.isPending() do MonthWork.pump() end
                TimeSystem.update(0)          -- 续原历法监听
                MonthWork.release()           -- 解锁
            end
            -- ③ 日错峰待办会反过来给历法施加 backpressure（hasDueBacklog 为真时
            --   TimeSystem.update 直接返回、一小时都不走）。真实 FrameLoop 每帧都会
            --   staggered.pump()，这里必须照做，否则永远推不动（实测实推 0 月）。
            StaggeredAI.pump(deps.GameState)
            local y1, m1 = TimeSystem.getTime()
            if y0 ~= y1 or m0 ~= m1 then
                pushed = pushed + 1
                dumpRes("第" .. pushed .. "月")
            end
        end
        print(string.format("[MonthDrive] 完成：请求%d月，实推%d月", n, pushed))
        engine:Exit()
    end

    -- SHOT_SLOT_CLICK=<控件id> → 点一下顶栏空位里的按钮（验证"洞 5"整条链路：
    --   模组注册空位条目 → 顶栏出现按钮 → 点它 → 声明式面板真的打开）
    if os.getenv and os.getenv("SHOT_SLOT_CLICK") and deps.UI.FindById and deps.getPhase() == "playing" then
        local w = deps.UI.FindById(os.getenv("SHOT_SLOT_CLICK"))
        if w and w.OnClick then
            w:OnClick(nil)
            print("[Main] SHOT_SLOT_CLICK=" .. os.getenv("SHOT_SLOT_CLICK"))
        else
            print("[Main] ⚠️ SHOT_SLOT_CLICK：找不到控件 " .. tostring(os.getenv("SHOT_SLOT_CLICK")))
        end
    end

    -- SHOT_SWITCH=next|spectate|<势力id> → 切换视角（验证"同一局换国家 / 看海"）
    --   next     = 随便挑一个**别的**活着的势力（不用写死 id）
    --   spectate = 进看海（playerFactionId = nil）
    --   顺带打印"换之前/换之后"的世界指纹，**证明世界没被重置**
    --   SHOT_SWITCH_DELAY=<帧数>：把切换推迟到第 N 帧再执行。
    --     为什么需要：本块在"首屏就绪"就跑，那会儿**第一帧还没渲染**，
    --     面板都还是空的 —— 于是"面板停在旧视角"这类 bug 根本照不出来。
    --     先跑 N 帧让旧视角的界面画出来，再切，才验得到「换完界面跟着换」。
    if os.getenv and os.getenv("SHOT_SWITCH") and deps.getPhase() == "playing" then
        local arg = os.getenv("SHOT_SWITCH")

        local function doSwitch()
            -- 世界指纹用模块级的 deps.worldFingerprint()（deps.SwitchViewFaction 里也会打一对）
            local beforeFp  = deps.worldFingerprint()
            local beforeId  = deps.GameState.playerFactionId
            local beforeName = (function()
                local f = beforeId and deps.GameState.factions[beforeId]
                return f and tostring(f.name) or "（无 · 观战）"
            end)()

            local pid
            if arg == "spectate" then
                pid = nil
            elseif arg == "next" then
                for id, f in pairs(deps.GameState.factions) do
                    if f.alive and id ~= deps.GameState.playerFactionId then pid = id break end
                end
            else
                pid = tonumber(arg)
            end

            local ok, reason = deps.SwitchViewFaction(pid)
            local afterF = deps.GameState.playerFactionId and deps.GameState.factions[deps.GameState.playerFactionId]
            print(string.format("[Shot] SHOT_SWITCH=%s → ok=%s %s", arg, tostring(ok), tostring(reason or "")))
            print(string.format("[Shot]   视角：%s(id=%s) → %s(id=%s)",
                beforeName, tostring(beforeId),
                afterF and tostring(afterF.name) or "（无 · 观战）", tostring(pid)))
            print("[Shot]   世界换之前：" .. beforeFp)
            print("[Shot]   世界换之后：" .. deps.worldFingerprint())
        end

        local delay = tonumber(os.getenv("SHOT_SWITCH_DELAY") or "") or 0
        if delay > 0 then
            state.switchCountdown_ = delay
            state.switchThunk_     = doSwitch
            print(string.format("[Shot] SHOT_SWITCH=%s 推迟到第 %d 帧执行", arg, delay))
        else
            doSwitch()
        end
    end

    -- SHOT_RECT=<控件id> → 上膛：等 10 帧后打印该控件的绝对矩形（在 HandleUpdate 里执行）
    if os.getenv and os.getenv("SHOT_RECT") then
        state.measureRectCountdown_ = 10
        print("[Rect] SHOT_RECT=" .. os.getenv("SHOT_RECT") .. " 已上膛（10 帧后量）")
    end

    -- SHOT_TAP="x,y[;x2,y2;...]" → 注入**真实鼠标点击**（物理像素坐标；UI 坐标 = 物理 × 窗口UI尺寸/窗口物理尺寸）
    --   走 InputAdapter → hit test → Widget:OnPointerDown/Up → MapWidget → getProvinceAtPoint，
    --   和真机点击是同一条链路（补 MAP_HANDOFF 里"没有屏幕坐标注入式点击实测"的缺口）。
    --   支持一次上膛**多次点击**（首次在第 60 帧、其后每 20 帧一次）——
    --   "选国家 → 再点内部选省"这类两段式交互必须连点两次才验得到。
    --   语法：`x,y` = 单击；`x1,y1>x2,y2` = **拖动**（按下 → 分步移动 → 抬起）
    if os.getenv and os.getenv("SHOT_TAP") then
        local queue = {}
        for pair in os.getenv("SHOT_TAP"):gmatch("[^;]+") do
            local x1, y1, x2, y2 = pair:match(
                "^%s*(%-?%d+)%s*,%s*(%-?%d+)%s*>%s*(%-?%d+)%s*,%s*(%-?%d+)%s*$")
            if x1 then
                queue[#queue + 1] = { tonumber(x1), tonumber(y1), tonumber(x2), tonumber(y2) }
            else
                local xs, ys = pair:match("^%s*(%-?%d+)%s*,%s*(%-?%d+)%s*$")
                if xs and ys then queue[#queue + 1] = { tonumber(xs), tonumber(ys) } end
            end
        end
        if #queue > 0 then
            state.tapQueue_ = queue
            state.tapCountdown_ = 60
            local desc = {}
            for i = 1, #queue do desc[i] = string.format("(%d,%d)", queue[i][1], queue[i][2]) end
            print(string.format("[Tap] SHOT_TAP 上膛 %d 次点击：%s（首次 60 帧后，其后每 20 帧一次）",
                #queue, table.concat(desc, " ")))
        else
            print("[Tap] ⚠️ SHOT_TAP 格式应为 \"x,y[;x2,y2;...]\"，收到：" .. tostring(os.getenv("SHOT_TAP")))
        end
    end

    -- SHOT_FACTIONDBG=<势力id> → 打印该势力实际占的省（id + 名字 + 中心坐标）
    --   用途：验"换图之后势力落在哪" —— 省份 id 是按包各自编号的，
    --   同一个 id 在两张图里可能是相隔几千公里的两块地（eu4 的 1249=雒阳，world 的 1249=法国 Foix）。
    if os.getenv and os.getenv("SHOT_FACTIONDBG") then
        local fid = tonumber(os.getenv("SHOT_FACTIONDBG"))
        local Provinces = require("data.Provinces")
        local f = fid and deps.GameState.factions[fid]
        if f and f.provinces then
            local parts = {}
            for i, pid in ipairs(f.provinces) do
                local p = Provinces.byId[pid]
                parts[#parts + 1] = string.format("%d:%s@%d,%d", pid,
                    tostring(p and p.name or "?"),
                    p and math.floor(p.center[1]) or -1,
                    p and math.floor(p.center[2]) or -1)
                if i >= 8 then parts[#parts + 1] = "…" break end
            end
            print(string.format("[Main] SHOT_FACTIONDBG 势力%d「%s」占 %d 省：%s（当前包 %s %dx%d）",
                fid, tostring(f.name), #f.provinces, table.concat(parts, " "),
                tostring(deps.MapPack.activeId), deps.MapPack.MAP_W or -1, deps.MapPack.MAP_H or -1))
        else
            print("[Main] SHOT_FACTIONDBG：找不到势力 " .. tostring(fid))
        end
    end

    -- SHOT_SWITCHPAGE=1 → 打开「切换角色」页（走设置面板那条路，但不用手点）
    --   配 SHOT_CLICK=csRandomBtn|csSpectateBtn|csStartBtn 验证页内按钮真的有效果
    --   放在 SHOT_SWITCH 之后：它会把 phase 改成 "select"，后面那些守 "playing" 的钩子就不跑了
    if os.getenv and os.getenv("SHOT_SWITCHPAGE") and deps.getPhase() == "playing" then
        print("[Shot] SHOT_SWITCHPAGE=1 → 打开切换角色页")
        deps.ShowSwitchFaction()
    end

    -- SHOT_MODSLOT=write|check → 验证"模组格子"能活过存档（洞 2）
    --   write：往 f.mods / deps.GameState.mods 塞东西 → 存到 1 号位 → 从盘上读回来看
    --   check：打印**当前**势力/全局格子里有什么（配合 SHOT_LOAD 用，验"读档真的还原了"）
    local modSlotCmd = os.getenv and os.getenv("SHOT_MODSLOT")
    if modSlotCmd and deps.getPhase() == "playing" then
        local pf = deps.GameState.getPlayerFaction()
        if modSlotCmd == "write" and pf then
            pf.mods = pf.mods or {}
            pf.mods["999999"] = { talents = { "张三" }, counter = 42 }
            deps.GameState.mods = deps.GameState.mods or {}
            deps.GameState.mods["999999"] = { routes = { "临淄-邯郸" } }
            print("[ModSlot] 写入：势力格 counter=42、全局格 routes=1 条")
            local SM, TS = require("save.SaveManager"), require("core.TimeSystem")
            local okS, errS = SM.saveToSlot(1, deps.GameState, TS.getState())
            print("[ModSlot] 存档 → " .. tostring(okS) .. " " .. tostring(errS or ""))
            local back = SM.loadSlot(1)
            local bf = back and back.factions and back.factions[tostring(pf.id)]
            print(string.format("[ModSlot] 盘上读回：势力格=%s 全局格=%s",
                tostring(bf and bf.mods and bf.mods["999999"] and bf.mods["999999"].counter),
                tostring(back and back.modState and back.modState["999999"]
                    and table.concat(back.modState["999999"].routes or {}, ","))))
        elseif pf then
            -- 老存档兼容：字段被剥掉后，这里应该看到**空表**（不是 nil，模组要能直接往上写）
            print(string.format("[ModSlot] 当前：势力格=%s（类型 %s）全局格=%s（类型 %s）",
                tostring(pf.mods and pf.mods["999999"] and pf.mods["999999"].counter), type(pf.mods),
                tostring(deps.GameState.mods and deps.GameState.mods["999999"]
                    and table.concat(deps.GameState.mods["999999"].routes or {}, ",")), type(deps.GameState.mods)))
        end
    end

    -- 离屏测试钩子：SHOT_MODS=1 → 模组面板；SHOT_NEWGAME=1 → 开始新游戏弹窗
    if os.getenv and os.getenv("SHOT_MODS") then
        if deps.UI.FindById then
            local ov = deps.UI.FindById("modsOverlay")
            if ov then
                ov:Show()
                print("[Main] SHOT_MODS：已打开模组面板")
                -- SHOT_MODTAG=官方 → 模拟点了这个类型标签（验证"点了会不会亮"）
                local tag = os.getenv("SHOT_MODTAG")
                if tag and ov.modsSetTag_ then
                    ov.modsSetTag_(tag)
                    print("[Main] SHOT_MODTAG=" .. tag)
                end
            end
        end
    end
    if os.getenv and os.getenv("SHOT_SAVEPAGE") then
        -- 打开存档页（先造几条假存档，方便看排版）
        local SM = require("save.SaveManager")
        SM.saveToSlot(1, deps.GameState, deps.TimeSystem.getState())
        local ok2, RSlots = pcall(require, "ui.SaveSlotsPanel")
        if ok2 and RSlots and RSlots.show then
            RSlots.show({ mode = "load", root = deps.UI.GetRoot(),
                onSaveToSlot = function() return true end,
                onLoad = function() return true end,
            })
            print("[Main] SHOT_SAVEPAGE：已打开存档页")
        end
    end
    -- SHOT_EVENT=<事件id>[,<id2>,...] → 立刻把事件塞进待处理队列（逗号分隔可多个，2026-09-16）
    -- SHOT_EVENT_PICK=<选项号> → 再自动选队首事件的第 n 个选项（验证效果真的落地）
    -- SHOT_DEMO6=1 → 演示场景：3 个待处理事件 + 3 条通知（看"多个怎么摆"）
    local shotEvent = os.getenv and os.getenv("SHOT_EVENT")
    if shotEvent then
        local EventSystem = require("systems.EventSystem")
        local Resources = require("data.Resources")
        local pf = deps.GameState.playerFactionId
        local lastId = nil
        for id in string.gmatch(shotEvent, "[^,]+") do
            if EventSystem.forcePending(id, pf, deps.GameState.factions[pf]) then
                print("[Main] SHOT_EVENT：" .. id .. " 已入队")
                lastId = id
            else
                print("[Main] ⚠️ SHOT_EVENT：找不到事件 " .. tostring(id))
            end
        end
        local pick = tonumber(os.getenv("SHOT_EVENT_PICK") or "")
        if pick and lastId then
            local f = deps.GameState.factions[pf]
            local before = f and Resources.get(f, "food") or 0
            EventSystem.choose(deps.GameState, pick)
            local after = f and Resources.get(f, "food") or 0
            print(string.format("[Main] SHOT_EVENT_PICK=%d：效果已应用（粮草 %s → %s）",
                pick, tostring(before), tostring(after)))
        end
    end

    -- SHOT_DEMO6=1 → 演示：3 个待处理事件 + 3 条通知（2026-09-16 用户要看"多个怎么摆"）
    if os.getenv and os.getenv("SHOT_DEMO6") == "1" then
        local EventSystem = require("systems.EventSystem")
        local pf = deps.GameState.playerFactionId
        EventSystem.forcePending("harvest_good", pf)
        EventSystem.forcePending("harvest_bad", pf)
        EventSystem.forcePending("envoy_gift", pf)
        deps.GameState.addMessage("齐向鲁宣战！两国关系降至 -40", "war", true)
        deps.GameState.addMessage("秦吞并了巴国", "war", true)
        deps.GameState.addMessage("吴与越签订和约，罢兵停战", "diplomacy", true)
        print("[Main] SHOT_DEMO6：3 个待处理事件 + 3 条通知 已造")
    end

    -- SHOT_WAR=1 → 造一场战争（看右下战争列表的"双旗 + 战争分"）
    if os.getenv and os.getenv("SHOT_WAR") == "1" then
        local WarSystem = require("systems.WarSystem")
        local pf = deps.GameState.playerFactionId
        -- 找两个和玩家接壤的邻居当对手（验证"多场战争左右并排"）
        ---@type number[]
        local enemyIds = {}
        local myProvs = deps.GameState.factions[pf] and deps.GameState.factions[pf].provinces or {}
        for _, pid2 in ipairs(myProvs) do
            local p = deps.GameState.provinces[pid2]
            if p and p.neighbors then
                for _, nb in ipairs(p.neighbors) do
                    local np = deps.GameState.provinces[nb]
                    if np and np.owner and np.owner ~= pf then
                        local dup = false
                        for _, e in ipairs(enemyIds) do if e == np.owner then dup = true end end
                        if not dup then enemyIds[#enemyIds + 1] = np.owner end
                    end
                    if #enemyIds >= 2 then break end
                end
            end
            if #enemyIds >= 2 then break end
        end
        if #enemyIds == 0 then enemyIds = { pf == 1 and 2 or 1 } end
        -- 不够两场就再补一个别的势力（离屏验证"多场并排"用）
        if #enemyIds < 2 then
            for fid in pairs(deps.GameState.factions) do
                local dup = false
                for _, e in ipairs(enemyIds) do if e == fid then dup = true end end
                if not dup and fid ~= pf then
                    enemyIds[#enemyIds + 1] = fid
                    break
                end
            end
        end
        for _, eid in ipairs(enemyIds) do
            deps.WarSystem.startWar(deps.GameState, pf, eid)
        end
        if deps.GameUI.forceRefreshWarList then deps.GameUI.forceRefreshWarList(deps.GameState) end
        -- SHOT_PEACE=1 → 顺便打开和谈面板（离屏验证版式）
        if os.getenv("SHOT_PEACE") == "1" then
            local PeacePanel = require("ui.PeacePanel")
            PeacePanel.Open(deps.GameState, enemyIds[1], deps.GameUI.refs and deps.GameUI.refs.rootPanel, nil)
            print("[Main] SHOT_PEACE：已打开和谈面板 vs " .. tostring(enemyIds[1]))
        end
        print(string.format("[Main] SHOT_WAR：已造 %d 场战争 玩家(%s) vs %s",
            #enemyIds, tostring(pf), table.concat(enemyIds, ",")))
    end

    -- SHOT_MODDBG=1 → 打印修正器管道的拆解（基础/加法/百分比/连乘/取整），
    --   用来核对"资源效果真的进了公式"以及"老加成数值没变"
    if os.getenv and os.getenv("SHOT_MODDBG") then
        local Modifiers = require("systems.Modifiers")
        local Resources = require("data.Resources")
        local pf = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        if pf then
            local ctx = { gameState = deps.GameState, faction = pf }
            -- 洞 4：**直接照公共接口清单遍历** —— 清单有 8 个口就打印 8 个，
            --   以后加口自动跟上，不用改这段
            local keys = {}
            for k in pairs(Modifiers.KEYS) do keys[#keys + 1] = k end
            table.sort(keys)
            for _, key in ipairs(keys) do
                local b = Modifiers.breakdown(100, "faction", key, ctx)
                print(string.format(
                    "[ModDBG] %-14s 基础100 → 加法%+.2f 百分比%+.3f 连乘×%.3f = %.3f",
                    key, b.flat, b.mul, b.scale, b.value))
            end
            print(string.format("[ModDBG] 玩家势力=%s 积分=%s",
                tostring(pf.name), tostring(Resources.get(pf, "jifen"))))
        end
    end

    -- SHOT_MODRULE=1 → 证明"模组挂上去真的生效"（洞 4 的验收）
    --   ① 往 militaryPower 挂 +50%（模组式的外部规则）→ 看连乘是不是变大了
    --   ② 往一个**不存在**的 key 挂 → 看有没有当场警告（公共接口自检）
    if os.getenv and os.getenv("SHOT_MODRULE") and deps.getPhase() == "playing" then
        local Modifiers = require("systems.Modifiers")
        local pf = deps.GameState.getPlayerFaction()
        if pf then
            local ctx = { gameState = deps.GameState, faction = pf }
            print(string.format("[ModRule] 挂之前 militaryPower 连乘 = ×%.4f",
                Modifiers.breakdown(1.0, "faction", "militaryPower", ctx).scale))
            Modifiers.rule{
                scope = "faction", key = "militaryPower", op = "scale",
                value = 1.5, source = "test:外挂战力+50%",
            }
            print(string.format("[ModRule] 挂之后 militaryPower 连乘 = ×%.4f（应 ×1.5）",
                Modifiers.breakdown(1.0, "faction", "militaryPower", ctx).scale))
            print("[ModRule] 下面这一条会挂到不存在的 key 上（应该出现警告）：")
            Modifiers.rule{
                scope = "faction", key = "魔法值", op = "flat",
                value = 99, source = "test:没人听的频道",
            }
        end
    end
    -- （2026-11-12 删除 SHOT_CULTURE 块：文化系统已取消，改为"文化 = 国名"）

    -- SHOT_UIPANEL=<面板id> → 打开一块声明式面板（离屏验证 UIDesc/UIBuilder/UIPanelHost）
    -- SHOT_UIACTION=<动作名>[,参数] → 顺便派发一个动作（验证动作派发链）
    local shotPanel = os.getenv and os.getenv("SHOT_UIPANEL")
    if shotPanel then
        local UIPanelHost = require("ui.UIPanelHost")
        if UIPanelHost.open(shotPanel) then
            print("[Main] SHOT_UIPANEL：" .. shotPanel .. " 已打开")
        end
        local act = os.getenv("SHOT_UIACTION")
        if act then
            local name, arg = act:match("^([^,]+),?(.*)$")
            UIPanelHost.dispatch(name, (arg ~= "" and arg or nil), nil)
            print("[Main] SHOT_UIACTION：" .. tostring(act) .. " 已派发")
        end
    end
    -- SHOT_PROVPREVIEW=1 → 打开游玩集，再点「省界方案」按钮（验证整条链路）
    if os.getenv and os.getenv("SHOT_PROVPREVIEW") then
        local ov = deps.UI.FindById and deps.UI.FindById("playsetOverlay")
        if ov then
            ov:Show()
            local btn = ov:FindById("playsetProvincePreviewBtn")
            if btn and btn.props and btn.props.onClick then
                btn.props.onClick(btn)
                print("[Main] SHOT_PROVPREVIEW：已点击「省界方案」")
            else
                print("[Main] ⚠️ SHOT_PROVPREVIEW：找不到按钮 playsetProvincePreviewBtn")
            end
        else
            print("[Main] ⚠️ SHOT_PROVPREVIEW：找不到 playsetOverlay")
        end
    end
    if os.getenv and os.getenv("SHOT_PLAYSET") then
        if deps.UI.FindById then
            local ov = deps.UI.FindById("playsetOverlay")
            if ov then
                ov:Show()
                print("[Main] SHOT_PLAYSET：已打开游玩集面板")
                -- SHOT_PLAYSET_SET=<控件id>=<文字> → 给输入框填字（模拟玩家打字）
                local setSpec = os.getenv("SHOT_PLAYSET_SET")
                if setSpec then
                    local sid, sval = setSpec:match("^([^=]+)=(.*)$")
                    local w = sid and ov:FindById(sid)
                    if w and w.SetValue then
                        w:SetValue(sval)
                        print("[Main] SHOT_PLAYSET_SET：" .. sid .. " = " .. tostring(sval))
                    else
                        print("[Main] ⚠️ SHOT_PLAYSET_SET：找不到输入框 " .. tostring(sid))
                    end
                end
                -- SHOT_PLAYSET_MEASURE=1 → 打印底部那一排的真实宽度（确认没挤爆，别靠眼估）
                --   ⚠️ 不能在这儿直接量：这时还没跑过布局（w 会是 nan）
                --   → 挂个倒计时，等几帧、布局算完了再量
                if os.getenv("SHOT_PLAYSET_MEASURE") then
                    state.measurePlaysetCountdown_ = 8
                    print("[Measure] 已排程：8 帧后量按钮行")
                end
                -- SHOT_PLAYSET_CLICK=<控件id>[,<控件id>...] → 依次模拟点它们
                --   （截图点不了鼠标；走 Button:OnClick，所以"禁用态"也会被如实拦住）
                local clickId = os.getenv("SHOT_PLAYSET_CLICK")
                if clickId then
                    for oneId in clickId:gmatch("[^,]+") do
                        local w = ov:FindById(oneId)
                        if w and w.OnClick then
                            w:OnClick(nil)
                            print("[Main] SHOT_PLAYSET_CLICK=" .. oneId)
                        else
                            print("[Main] ⚠️ SHOT_PLAYSET_CLICK：找不到控件 " .. tostring(oneId))
                        end
                    end
                end
            end
        end
    end
    -- SHOT_PICKER=1 → 打开「选一个包导入」弹窗（离屏截图用）
    if os.getenv and os.getenv("SHOT_PICKER") then
        if deps.UI.FindById then
            local ov = deps.UI.FindById("packPickerOverlay")
            if ov then
                ov:Show()
                print("[Main] SHOT_PICKER：已打开导入弹窗")
                local clickId = os.getenv("SHOT_PICKER_CLICK")
                if clickId then
                    local w = ov:FindById(clickId)
                    if w and w.OnClick then
                        w:OnClick(nil)
                        print("[Main] SHOT_PICKER_CLICK=" .. clickId)
                    else
                        print("[Main] ⚠️ SHOT_PICKER_CLICK：找不到控件 " .. tostring(clickId))
                    end
                end
            end
        end
    end

    -- SHOT_LOADCONFIRM=1 → 弹出「读档前确认」窗（离屏截图用）
    --   有真差异就用真的；没有就造一个假的 —— 这样截图一定能看到三个按钮和分组列表
    if os.getenv and os.getenv("SHOT_LOADCONFIRM") and deps.getPhase() == "menu" then
        local data = deps.SaveManager.loadSlot(1)
        if data then
            local diff = deps.SaveManager.diffMods(data)
            if not diff then
                diff = {
                    savePlayset = "标准（旧）", curPlayset = "标准",
                    playsetChanged = true, savePlaysetExists = true,
                    missing = { { id = "100237", name = "诸子学派" } },
                    extra   = { { id = "100300", name = "新军制" } },
                    versionChanged = { { id = "100088", name = "通用图标包", saveV = "1.2", curV = "2.0" } },
                }
                print("[Shot] SHOT_LOADCONFIRM：存档没差异 → 用造的假数据截图")
            end
            deps.MainMenu.confirmLoadMods(diff, data, function()
                print("[Shot] SHOT_LOADCONFIRM：玩家选了「进入」（截图模式不真的进）")
            end)
            print("[Shot] SHOT_LOADCONFIRM：已弹出读档确认")

            -- SHOT_LOADCONFIRM_CLICK=<控件id> → 再点一下某个按钮（验证三个按钮真的接上了）
            local cid = os.getenv("SHOT_LOADCONFIRM_CLICK")
            if cid then
                local w = deps.UI.FindById and deps.UI.FindById(cid)
                if w and w.OnClick then
                    w:OnClick(nil)
                    print("[Shot] 点了 " .. cid)
                else
                    print("[Shot] ⚠️ 找不到控件 " .. tostring(cid))
                end
            end
        else
            print("[Shot] ⚠️ SHOT_LOADCONFIRM：1 号位没有存档")
        end
    end

    -- SHOT_PACK=<动作> → 离屏验证「模组包」的打包/解包（这块是二进制格式，先单独验，别混进 deps.UI 调）
    --   <游玩集名>        导出这一整套（连模组一起打）
    --   exportmod:<模组id> 导出单个模组
    --   import:<包路径>    导入一个包
    --   list              列出 exports/ 里有什么
    local packCmd = os.getenv and os.getenv("SHOT_PACK")
    if packCmd then
        local ModPack = require("mods.ModPack")
        if packCmd == "list" then
            local packs = ModPack.listPacks()
            print(string.format("[Pack] exports/ 里有 %d 个包", #packs))
            for _, p in ipairs(packs) do
                print(string.format("[Pack]   %s → kind=%s name=%s files=%s err=%s", p.file,
                    tostring(p.manifest and p.manifest.kind),
                    tostring(p.manifest and p.manifest.name),
                    tostring(p.manifest and p.manifest.files), tostring(p.err)))
            end
        elseif packCmd:sub(1, 10) == "exportmod:" then
            local ok, msg = ModPack.exportMod(packCmd:sub(11))
            print(string.format("[Pack] exportMod → ok=%s %s", tostring(ok), tostring(msg)))
        elseif packCmd:sub(1, 7) == "import:" then
            local ok, msg = ModPack.importPack(packCmd:sub(8))
            print(string.format("[Pack] import → ok=%s %s", tostring(ok), tostring(msg)))
        else
            local ok, msg = ModPack.exportPlayset(packCmd)
            print(string.format("[Pack] exportPlayset(%s) → ok=%s %s", packCmd, tostring(ok), tostring(msg)))
        end
    end

    if os.getenv and os.getenv("SHOT_SETTINGS") then
        -- 局内：走 deps.GameUI.showSettings() —— 它顺带 refreshSettings()，
        -- 能把「看海中」的禁用态刷出来（直接 FindById 强开的话这些刷新就都跳过了）
        if deps.getPhase() == "playing" and deps.GameUI and deps.GameUI.showSettings then
            deps.GameUI.showSettings()
            print("[Main] SHOT_SETTINGS：已打开局内设置")
        elseif deps.UI.FindById then
            local ov = deps.UI.FindById("settingsOverlay")
            if ov then ov:Show() print("[Main] SHOT_SETTINGS：已打开设置") end
        end
    end
    -- SHOT_NEWGAME=1 → 点一下主菜单的「新的游戏」按钮
    --   2026-09-15 改：原来这个是"打开选地图弹窗"，那个弹窗已按用户要求删除
    --   → 改成点按钮本身更有意义：它顺带验证"菜单 → 直接进选国页"这条链真的通了。
    if os.getenv and os.getenv("SHOT_NEWGAME") then
        local btn = deps.UI.FindById and deps.UI.FindById("btnNewGame")
        if btn and btn.OnClick then
            btn:OnClick(nil)
            print("[Main] SHOT_NEWGAME：已点击「新的游戏」")
        else
            print("[Main] ⚠️ SHOT_NEWGAME：找不到 btnNewGame")
        end
    end
end

--- 每帧执行的钩子（由 HandleUpdate 调）
function M.run()
    -- 离屏测量：SHOT_PLAYSET_MEASURE 排的倒计时到了 → 量按钮行（这时的布局才是算好的）
    if state.measurePlaysetCountdown_ then
        state.measurePlaysetCountdown_ = state.measurePlaysetCountdown_ - 1
        if state.measurePlaysetCountdown_ <= 0 then
            state.measurePlaysetCountdown_ = nil
            local ov = deps.UI.FindById and deps.UI.FindById("playsetOverlay")
            local apply = ov and ov:FindById("playsetApplyBtn")
            local row = apply and apply.parent          -- Widget 上就是 .parent 字段
            if row and row.children then
                local rl = row:GetAbsoluteLayout()
                print(string.format("[Measure] 按钮行 x=%.1f w=%.1f", rl.x, rl.w))
                for i, c in ipairs(row.children) do
                    local cl = c:GetAbsoluteLayout()
                    print(string.format("[Measure]   #%d x=%.1f w=%.1f", i, cl.x, cl.w))
                end
            else
                print("[Measure] ⚠️ 找不到按钮行")
            end
        end
    end

    -- 离屏：SHOT_RECT=<控件id> 排的倒计时到了 → 打印它的绝对矩形（连父容器一起）
    --   用途：布局出问题时**量**，别靠肉眼估 —— 比如"文字被容器切掉"，
    --   量出 内容高 > 容器高 就实锤了，还能知道差多少。
    --   排倒计时是因为控件刚建时布局还没算（Yoga 要等一帧），当场量全是 0。
    --   ⚠️ "上膛"写在 Start() 里（不能写这，否则每帧都重置，倒计时永远到不了）
    if state.measureRectCountdown_ then
        state.measureRectCountdown_ = state.measureRectCountdown_ - 1
        if state.measureRectCountdown_ <= 0 then
            state.measureRectCountdown_ = nil
            local id = os.getenv("SHOT_RECT")
            local w = deps.UI.FindById and deps.UI.FindById(id)
            if w then
                local r = w:GetAbsoluteLayout()
                print(string.format("[Rect] %s  x=%.1f y=%.1f w=%.1f h=%.1f", id, r.x, r.y, r.w, r.h))
                -- 祖先链（absolute 定位出问题时靠这个看它到底相对谁算的）
                local depth, anc = 0, w.parent
                while anc and depth < 6 do
                    local al = anc:GetAbsoluteLayout()
                    if al then
                        print(string.format("[Rect]   ↑祖先%d x=%.1f y=%.1f w=%.1f h=%.1f",
                            depth + 1, al.x, al.y, al.w, al.h))
                    end
                    anc = anc.parent
                    depth = depth + 1
                end
                if w.children then
                    for i, c in ipairs(w.children) do
                        local cl = c:GetAbsoluteLayout()
                        if cl then
                            print(string.format("[Rect]   子#%d y=%.1f h=%.1f（底=%.1f）",
                                i, cl.y, cl.h, cl.y + cl.h))
                        end
                    end
                end
            else
                print("[Rect] ⚠️ 找不到控件 " .. tostring(id))
            end
        end
    end

    -- 离屏：SHOT_TAP 排的倒计时到了 → 注入一次真实点击（和真机点同一条链路）
    if state.tapCountdown_ and state.tapQueue_ and #state.tapQueue_ > 0 then
        state.tapCountdown_ = state.tapCountdown_ - 1
        if state.tapCountdown_ <= 0 then
            local p2 = table.remove(state.tapQueue_, 1)
            local tx, ty = p2[1], p2[2]
            if #state.tapQueue_ == 0 then state.tapQueue_ = nil end
            state.tapCountdown_ = 20
            local hit = deps.UI.FindWidgetAt and deps.UI.FindWidgetAt(tx, ty)
            local hitId = "?"
            if hit then
                hitId = tostring(hit.id or (hit.props and hit.props.id) or hit.className or "widget")
            end
            if p2[3] then
                -- 拖动手势：按下 → 分步移动（deps.UI 每步都会派发 OnPointerMove）→ 抬起
                print(string.format("[Tap] 注入拖动 (%d,%d) → (%d,%d)", tx, ty, p2[3], p2[4]))
                deps.UI.HandleMouseDown(tx, ty, MOUSEB_LEFT)
                for i = 1, 6 do
                    deps.UI.HandleMouseMove(tx + (p2[3] - tx) * i / 6, ty + (p2[4] - ty) * i / 6)
                end
                deps.UI.HandleMouseUp(p2[3], p2[4], MOUSEB_LEFT)
                return
            end
            print(string.format("[Tap] 注入点击 (%d,%d) → hit test 命中：%s", tx, ty, hitId))
            deps.UI.HandleMouseDown(tx, ty, MOUSEB_LEFT)
            deps.UI.HandleMouseUp(tx, ty, MOUSEB_LEFT)
            local selId = deps.getMapWidget() and deps.getMapWidget().getSelectedProvince and deps.getMapWidget():getSelectedProvince()
            local Provinces = require("data.Provinces")
            local p = selId and Provinces.byId[selId]
            -- 命中的 widget 就是地图（选国页/游戏内都是同一类 widget）→ 直接从它读状态
            local mw = hit
            print(string.format("[Tap] 点击后：地图选中省 = %s ｜ 粒度 = %s ｜ 只选国家 = %s",
                p and (tostring(p.name) .. "(" .. tostring(selId) .. ")") or "无",
                tostring((mw and mw.selectionLevel_) or (deps.getMapWidget() and deps.getMapWidget().selectionLevel_) or "无"),
                tostring((mw and mw.factionSelectOnly) or false)))
            local titleW = deps.UI.FindById and deps.UI.FindById("provName")
            if titleW then
                print("[Tap] 省份面板标题 = " .. tostring(titleW.text))
            else
                print("[Tap] 省份面板标题控件未找到（面板未打开？）")
            end
        end
    end

    -- 离屏：SHOT_SWITCH_DELAY 排的倒计时到了 → 执行换视角
    --   （放这儿是为了让旧视角的界面先画出来几帧，否则照不出"面板停在旧视角"）
    if state.switchCountdown_ then
        state.switchCountdown_ = state.switchCountdown_ - 1
        if state.switchCountdown_ <= 0 then
            state.switchCountdown_ = nil
            local fn = state.switchThunk_
            state.switchThunk_ = nil
            if fn then fn() end
        end
    end
    -- SHOT_EVENT_OPEN=1 → 把队首待处理事件弹出来（离屏看正文：如"变法之议"的随机提议人）
    if os.getenv and os.getenv("SHOT_EVENT_OPEN") == "1" and not deps.GameUI._shotEventOpenDone then
        deps.GameUI._shotEventOpenDone = true
        local p = require("systems.EventSystem").getPending()
        if p then
            deps.GameUI.showEventDialog(p)
            print("[Main] SHOT_EVENT_OPEN：已弹出队首事件")
        end
    end

    -- SHOT_NOTICE=1 → 打开一张"通知详情"弹窗（离屏验证：居中 / 大小），只开一次
    if os.getenv and os.getenv("SHOT_NOTICE") == "1" and not deps.GameUI._shotNoticeDone then
        deps.GameUI._shotNoticeDone = true
        deps.GameUI.showNoticeDialog("这是一条测试通知：验证详情弹窗的居中位置与大小。")
    end


    -- SHOT_TECHSTART=<科技id> → 先开始研究（**必须排在"打开面板"之前**，否则面板显示的还是旧状态）
    if os.getenv and os.getenv("SHOT_TECHSTART") and not deps.GameUI._shotTechStartDone then
        deps.GameUI._shotTechStartDone = true
        local TechSystem = require("systems.TechSystem")
        local f = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        local tid = os.getenv("SHOT_TECHSTART")
        if f and tid then
            TechSystem.ensureRegistered()
            local ok, err = TechSystem.startTech(deps.GameState, f, tid)
            print("[Main] SHOT_TECHSTART=" .. tostring(tid) .. " → " .. (ok and "开始研究" or tostring(err)))
        end
    end
    -- SHOT_MAPMODE=<模式id> → 切地图模式（离屏验证地形/战争等视图，2026-09-19）
    --   只设 mapMode：地形色/省界都在 LUT 里按 mapMode 判断，签名一变自动重建
    if os.getenv and os.getenv("SHOT_MAPMODE") and not deps.GameUI._shotMapModeDone then
        deps.GameUI._shotMapModeDone = true
        deps.GameState.mapMode = os.getenv("SHOT_MAPMODE")
        if deps.getMapWidget() then deps.getMapWidget().lutDirty_ = true end
        print("[Main] SHOT_MAPMODE=" .. tostring(deps.GameState.mapMode))
    end
    -- SHOT_ARMY=1 → 打开征召军队弹窗（离屏验证布局，2026-09-19）
    if os.getenv and os.getenv("SHOT_ARMY") == "1" and not deps.GameUI._shotArmyDone then
        deps.GameUI._shotArmyDone = true
        deps.GameUI.toggleArmyPanel()
        -- 附加 SHOT_ARMY_UNITLIST=1 → 展开兵种下拉（验证灰名/列表布局）
        if os.getenv("SHOT_ARMY_UNITLIST") == "1" then
            deps.GameUI.toggleArmyUnitList(true)
        end
    end
    -- SHOT_SPEEDMENU=1 → 打开时间流速弹窗（离屏验证 7 档布局）
    if os.getenv and os.getenv("SHOT_SPEEDMENU") == "1" and not deps.GameUI._shotSpeedDone then
        deps.GameUI._shotSpeedDone = true
        deps.GameUI.toggleSpeedMenu()
    end
    -- SHOT_TECH=1 → 打开科技面板（离屏验证面板布局）
    -- SHOT_TECHCAT=<类id> → 顺便切到指定分类（wealth/people/war/culture/system/craft）
    if os.getenv and os.getenv("SHOT_TECH") == "1" and not deps.GameUI._shotTechDone then
        deps.GameUI._shotTechDone = true
        deps.GameUI.toggleTechPanel()
        local cat = os.getenv("SHOT_TECHCAT")
        if cat and deps.GameUI.onTechCatClick then
            deps.GameUI.onTechCatClick(cat)
            print("[Main] SHOT_TECHCAT=" .. cat)
        end
    end
    -- 政策面板开着时：刷新变法区（未解锁的隐藏；2026-09-16）
    --   放"每帧"而不是 toggle 里——toggle 那条调用链之前没生效过（排查未果），每帧最稳；
    --   函数内有签名短路，不会白刷
    if deps.GameUI.isPolicyPanelOpen and deps.GameUI.isPolicyPanelOpen() then
        deps.GameUI.refreshPolicyPanel(deps.GameState)
    end

    -- SHOT_CLICK_REFORM=<变法id> → 先解锁、再模拟点它一下（验证 onClick 链路 + callbacks 传参修复）
    if os.getenv and os.getenv("SHOT_CLICK_REFORM") and not deps.GameUI._shotClickReformDone then
        deps.GameUI._shotClickReformDone = true
        local PolicySystem = require("systems.PolicySystem")
        local f = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        local rid = os.getenv("SHOT_CLICK_REFORM")
        if f then
            deps.PolicySystem.unlockReform(deps.GameState, f.id, rid)
            deps.GameUI.togglePolicyPanel()
            local UI = require("urhox-libs/UI")
            local w = deps.UI.FindById and deps.UI.FindById("policyReform_" .. rid)
            if w and w.OnClick then
                w:OnClick(nil)
                print("[Main] SHOT_CLICK_REFORM 已点击：" .. rid)
            else
                print("[Main] SHOT_CLICK_REFORM 没找到按钮：" .. rid)
            end
        end
    end

    -- SHOT_DIPLO=1 → 打开外交面板（看国交行动栏）
    if os.getenv and os.getenv("SHOT_DIPLO") and not deps.GameUI._shotDiploDone then
        deps.GameUI._shotDiploDone = true
        deps.GameUI.toggleDiplomacy(deps.GameState)
        print("[Main] SHOT_DIPLO：已打开外交面板")
    end

    -- SHOT_CORETEST=1 → 核心系统的算法自检（保留分 / 过期 / 上限裁剪），结果打日志
    if os.getenv and os.getenv("SHOT_CORETEST") and not deps.GameUI._shotCoreTestDone then
        deps.GameUI._shotCoreTestDone = true
        local CoreSystem = require("systems.CoreSystem")
        local TimeSystem = require("core.TimeSystem")
        CoreSystem.ensureInit(deps.GameState)
        local year = select(1, deps.TimeSystem.getTime())
        local pid = 985
        local p = deps.GameState.provinces[pid]
        -- 7 个候选：寿命 / 失去时间 各不相同（fid 1..7 都是现存势力）
        local specs = {
            { fid = 1, life = 300, lost = 20 },   -- 周：长命 + 新近失去 → 该留
            { fid = 2, life = 150, lost = 60 },   -- 齐
            { fid = 3, life = 2,   lost = 10 },   -- 晋：短命 → 该裁
            { fid = 4, life = 400, lost = 90 },   -- 楚：长命但久远
            { fid = 5, life = 10,  lost = 95 },   -- 秦：短命又久远 → 该裁
            { fid = 6, life = 250, lost = 105 },  -- 鲁：超 100 年 → 该直接过期
            { fid = 7, life = 120, lost = 50 },   -- 宋
        }
        p.cores = {}
        for _, s in ipairs(specs) do
            local f = deps.GameState.factions[s.fid]
            if f then
                f.foundedYear = year - s.life
                f.destroyedYear = year
                f.culture = "华夏"
                p.cores[s.fid] = { gainedYear = year - s.life, lostYear = year - s.lost }
                print(string.format("[CoreTest] 候选 %s（%d）：存续 %d 年 · 失去 %d 年 → 分 %.1f",
                    tostring(f.name), s.fid, s.life, s.lost,
                    CoreSystem.scoreFor(deps.GameState, s.fid, p.cores[s.fid], p, year)))
            end
        end
        p._coreLastOwner = p.ownerId
        CoreSystem.processMonthly(deps.GameState)
        local left = {}
        for fid, _ in pairs(p.cores) do left[#left + 1] = tostring(fid) end
        table.sort(left)
        print("[CoreTest] 结算后还剩 " .. #left .. " 个核心：" .. table.concat(left, ","))
    end

    -- SHOT_REVOLT=<省id>,<核心势力id>[,dead|none] → 强制该省叛乱（离屏验证复国/自立）
    --   dead：把核心势力先"判死"（验**复国**路径）
    --   none：不给任何核心（验**自立建新国** + 方位命名路径）
    if os.getenv and os.getenv("SHOT_REVOLT") and not deps.GameUI._shotRevoltDone then
        deps.GameUI._shotRevoltDone = true
        local sid, sfid, mode = os.getenv("SHOT_REVOLT"):match("^(%d+),?(%d*),?(%a*)$")
        local pid = tonumber(sid)
        local p = pid and deps.GameState.provinces[pid]
        local CoreSystem = require("systems.CoreSystem")
        CoreSystem.ensureInit(deps.GameState)
        if p then
            local ownerBefore = p.ownerId
            if mode == "none" then
                p.cores = {}
                print(string.format("[Main] SHOT_REVOLT：省 %d「%s」（%s 的）→ 无核心，走自立",
                    pid, tostring(p.name), tostring(ownerBefore)))
            else
                local fid = tonumber(sfid)
                p.cores = p.cores or {}
                p.cores[fid] = { gainedYear = -770 }
                if mode == "dead" then
                    local f = deps.GameState.factions[fid]
                    f.alive = false
                    f.provinces = {}
                    f.destroyedYear = -760
                    print(string.format("[Main] SHOT_REVOLT：把「%s」判死（模拟已被灭）",
                        tostring(f.name)))
                end
                print(string.format("[Main] SHOT_REVOLT：省 %d「%s」（%s 的）核心=%s",
                    pid, tostring(p.name), tostring(ownerBefore), tostring(fid)))
            end
            CoreSystem.handleRebellion(deps.GameState, pid)
            print(string.format("[Main] SHOT_REVOLT 结果：省 %d 现在属于「%s」",
                pid, tostring(deps.GameState.factions[p.ownerId] and deps.GameState.factions[p.ownerId].name)))
        end
    end

    -- SHOT_SELF=1 → 打开「自身」面板（君主五维）
    if os.getenv and os.getenv("SHOT_SELF") and not deps.GameUI._shotSelfDone then
        deps.GameUI._shotSelfDone = true
        deps.GameUI.toggleSelfPanel()
        print("[Main] SHOT_SELF：已打开自身面板")
    end

    -- SHOT_COURT=1[,<职位id>] → 打开「朝廷」面板；给了职位id就顺手任命一个人（验任命链路）
    if os.getenv and os.getenv("SHOT_COURT") and not deps.GameUI._shotCourtDone then
        deps.GameUI._shotCourtDone = true
        deps.GameUI.toggleCourtPanel()
        local postId = os.getenv("SHOT_COURT"):match("^1,([%a_]+)$")   -- 职位 id 里有下划线
        -- 这几个是"切页"开关，不是职位 id，别拿去任命（否则日志刷"没有这个职位"）
        if postId == "harem" or postId == "ruler"
           or postId == "general" or postId == "consort" or postId == "office" then
            postId = nil
        end
        if postId then
            local CharacterSystem = require("systems.CharacterSystem")
            local pf = deps.GameState.getPlayerFaction()
            local cands = pf and CharacterSystem.candidatesFor(deps.GameState, pf.id) or {}
            if pf and cands[1] then
                local ok, why = CharacterSystem.appoint(deps.GameState, pf.id, postId, cands[1].id)
                print(string.format("[Main] SHOT_COURT：任命 %s → %s（%s）",
                    tostring(cands[1].name), postId, tostring(ok and "成功" or why)))
            end
        end
        -- SHOT_COURT=1,<页名> → 顺手切到该页（验页签切换）
        --   页名：ruler（君主）/ harem（后宫）/ general（将军）
        local wantTab = os.getenv("SHOT_COURT"):match("^1,(%a+)$")
        local tabBtnId = ({
            ruler = "courtTabRulerBtn",
            harem = "courtTabConsortBtn",
            consort = "courtTabConsortBtn",
            general = "courtTabGeneralBtn",
            office = "courtTabOfficeBtn",
            talent = "courtTabTalentBtn",
        })[wantTab]
        if tabBtnId then
            local btn = deps.UI.FindById(tabBtnId)
            if btn and btn.OnClick then
                btn:OnClick(nil)
                print("[Main] SHOT_COURT：已切到 " .. tostring(wantTab) .. " 页")
            end
        end
        deps.GameUI.refreshCourtPanel(deps.GameState)
        -- SHOT_COURT=1,detail → 再打开一个人物详情（验证详情弹层）
        local pfId = deps.GameState.playerFactionId
        local courtEnv = os.getenv("SHOT_COURT") or ""
        if courtEnv:find("detail") and pfId then
            local target = nil
            for _, c in ipairs(require("systems.CharacterSystem").consortsOf(deps.GameState, pfId)) do
                target = deps.UI.FindById("courtConsort_" .. tostring(c.id))
                if target then break end
            end
            if target and target.OnClick then
                target:OnClick(nil)
                print("[Main] SHOT_COURT：已打开人物详情")
            end
        end
        print("[Main] SHOT_COURT：已打开朝廷面板")
    end

    -- SHOT_FLAGDEMO=1 → 打出「燕尾旗画廊」（1/2/3 字国名 + 不同排版，离屏看旗子画法）
    if os.getenv and os.getenv("SHOT_FLAGDEMO") and not deps.GameUI._shotFlagDemoDone then
        deps.GameUI._shotFlagDemoDone = true
        require("dev.FlagGallery").deps.Start()
    end

    -- OCC_STYLE=1..4 → 被占领表现方案（离屏对比用；四种方案都做出来让用户挑）
    --   1=现状(压暗+占领方斜纹) 2=EU4强制明暗 3=HOI4铺满 4=铺满+省中心旗标
    if os.getenv and os.getenv("OCC_STYLE") and not deps.GameUI._occStyleDone then
        deps.GameUI._occStyleDone = true
        deps.MapRenderer.SetOccupiedStyle(tonumber(os.getenv("OCC_STYLE")) or 1)
    end

    -- SHOT_OCCUPY_PROV=<省id|self>[,<占领方势力id>] → 直接把该省标成"被占领"
    --   （离屏看被占表现：压暗底 + 占领方粗斜纹 + 占领方描边；默认占领方=玩家）
    --   self = 玩家第一省；省略占领方时自动取"非玩家的第一个势力"
    --   （2026-09-19 加：验证"敌方占了我的省"这个玩家实际会遇到的场景）
    if os.getenv and os.getenv("SHOT_OCCUPY_PROV") and not deps.GameUI._shotOccupyDone then
        deps.GameUI._shotOccupyDone = true
        local sid, sby = os.getenv("SHOT_OCCUPY_PROV"):match("^([%w_]+),?(%d*)$")
        local id = tonumber(sid)
        local by = tonumber(sby)
        if not id and sid == "self" then
            local pf = deps.GameState.getPlayerFaction()
            id = pf and pf.provinces and pf.provinces[1] or nil
            if id and not by then
                for fid in pairs(deps.GameState.factions) do
                    if fid ~= deps.GameState.playerFactionId then by = fid break end
                end
            end
        end
        by = by or deps.GameState.playerFactionId
        local p = id and deps.GameState.provinces[id]
        if p and by then
            p.occupiedBy = by
            local f = deps.GameState.factions[by]
            print(string.format("[Main] SHOT_OCCUPY_PROV=%d 被 %s 占领", id,
                tostring(f and f.name or by)))
        end
    end

    -- SHOT_PICKPROV=<省id> → 走真实回调"点一下这个省"（弹省份面板；看别国的国交行动按钮）
    if os.getenv and os.getenv("SHOT_PICKPROV") and not deps.GameUI._shotPickProvDone then
        deps.GameUI._shotPickProvDone = true
        local id = tonumber(os.getenv("SHOT_PICKPROV"))
        if id then
            deps.OnProvinceClicked(id)
            print("[Main] SHOT_PICKPROV=" .. id)
            -- SHOT_PICKACT=<行动id> → 再点一下省份面板里的那个国交行动按钮
            local actId = os.getenv("SHOT_PICKACT")
            if actId and deps.UI.FindById then
                local w = deps.UI.FindById("provAct_" .. actId)
                if w and w.OnClick then
                    w:OnClick(nil)
                    print("[Main] SHOT_PICKACT=" .. actId)
                else
                    print("[Main] ⚠️ SHOT_PICKACT：找不到按钮 " .. actId)
                end
            end
        end
    end

    -- SHOT_ACTMODE=<行动id> → 进入国交行动模式（看横幅 + 地图待命状态）
    -- SHOT_ACTCLICK=<省id> → 走地图真实回调"点一下"该省（验证点国家即执行）
    -- SHOT_ACTPAINT=<省id>,<省id>,... → 模拟"涂抹"刷过这些省（验证批量执行 + 去重）
    if os.getenv and os.getenv("SHOT_ACTMODE") and not deps.GameUI._shotActDone then
        deps.GameUI._shotActDone = true
        EnterActMode(os.getenv("SHOT_ACTMODE"))
        local click = os.getenv("SHOT_ACTCLICK")
        local paint = os.getenv("SHOT_ACTPAINT")
        if click and deps.getMapWidget() and deps.getMapWidget().onPaintProvince then
            deps.getMapWidget().onPaintProvince(tonumber(click))
            print("[Main] SHOT_ACTCLICK=" .. click)
        end
        if paint and deps.getMapWidget() and deps.getMapWidget().onPaintProvince then
            for id in string.gmatch(paint, "[^,]+") do
                deps.getMapWidget().onPaintProvince(tonumber(id), true)   -- true = 来自涂抹
            end
            if deps.getMapWidget().onPaintEnd then deps.getMapWidget().onPaintEnd() end
            print("[Main] SHOT_ACTPAINT=" .. paint)
        end
        -- SHOT_ACTEXIT=1 → 立刻退出模式（验证"取消"链路：横幅收起 + 不再拦地图点击）
        if os.getenv("SHOT_ACTEXIT") then
            ExitActMode()
            print("[Main] SHOT_ACTEXIT：退出后 isActMode=" .. tostring(deps.GameUI.isActMode()))
        end
    end

    -- SHOT_CLICK_AXIS=<轴id>,<立场名> → 打开政策面板并模拟点该档位
    --   （2026-09-17：政策改成光谱轴后，验证"点完立刻生效 + 数值真的变"）
    if os.getenv and os.getenv("SHOT_CLICK_AXIS") and not deps.GameUI._shotClickAxisDone then
        deps.GameUI._shotClickAxisDone = true
        local spec = os.getenv("SHOT_CLICK_AXIS")
        local axisId, optId = spec:match("^([^,]+),(.+)$")
        deps.GameUI.togglePolicyPanel()
        local PolicySystem = require("systems.PolicySystem")
        local pf = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        local g0 = pf and deps.PolicySystem.getGoldModifier(pf) or 0
        local f0 = pf and deps.PolicySystem.getFoodModifier(pf) or 0
        local UI = require("urhox-libs/UI")
        local w = axisId and optId and deps.UI.FindById
            and deps.UI.FindById("policyAxis_" .. axisId .. "_" .. optId)
        if w and w.OnClick then
            w:OnClick(nil)
            local g1 = pf and deps.PolicySystem.getGoldModifier(pf) or 0
            local f1 = pf and deps.PolicySystem.getFoodModifier(pf) or 0
            print(string.format(
                "[Main] SHOT_CLICK_AXIS 已点击：%s/%s（金钱倍率 %.3f → %.3f，粮草倍率 %.3f → %.3f）",
                axisId, optId, g0, g1, f0, f1))
        else
            print("[Main] SHOT_CLICK_AXIS 没找到按钮：" .. tostring(spec))
        end
    end

    -- SHOT_POLICY=1 → 打开政策面板（离屏验证：无变法时显示"无"）
    -- 2026-09-16：从 deps.Start 挪到这里——deps.Start 阶段 deps.UI 还没装配，togglePolicyPanel 会撞空
    if os.getenv and os.getenv("SHOT_POLICY") and not deps.GameUI._shotPolicyDone then
        deps.GameUI._shotPolicyDone = true
        deps.GameUI.togglePolicyPanel()
        print("[Main] SHOT_POLICY：已打开政策面板")
    end
    -- SHOT_REFORM=<变法id> → 直接解锁该变法并打开政策面板（验证"有人提出→变法区出现"）
    if os.getenv and os.getenv("SHOT_REFORM") and not deps.GameUI._shotReformDone then
        deps.GameUI._shotReformDone = true
        local PolicySystem = require("systems.PolicySystem")
        local f = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        if f then
            deps.PolicySystem.unlockReform(deps.GameState, f.id, os.getenv("SHOT_REFORM"))
            deps.GameUI.togglePolicyPanel()
            print("[Main] SHOT_REFORM=" .. tostring(os.getenv("SHOT_REFORM")) .. " 已解锁并打开政策面板")
        end
    end
    -- SHOT_TECHCAT=<类id> → 切到该类（验证各页布局，如 craft=技艺）
    if os.getenv and os.getenv("SHOT_TECHCAT") and not deps.GameUI._shotTechCatDone then
        deps.GameUI._shotTechCatDone = true
        deps.GameUI.onTechCatClick(os.getenv("SHOT_TECHCAT"))
    end
    -- SHOT_TECHGO=<科技id> → 直接完成一项（离屏验证：效果落没落到管道）
    if os.getenv and os.getenv("SHOT_TECHGO") and not deps.GameUI._shotTechGoDone then
        deps.GameUI._shotTechGoDone = true
        local TechSystem = require("systems.TechSystem")
        local f = deps.GameState.getPlayerFaction and deps.GameState.getPlayerFaction()
        local tid = os.getenv("SHOT_TECHGO")
        if f then
            TechSystem.ensureRegistered()
            TechSystem.complete(deps.GameState, f, tid)
            print("[Main] SHOT_TECHGO=" .. tostring(tid) .. " 已直接完成")
            -- 立刻复查：效果是否进了管道（以防"注册/完成"之间有时序问题）
            local Modifiers = require("systems.Modifiers")
            local b = Modifiers.breakdown(100, "faction", "foodIncome",
                { gameState = deps.GameState, faction = f })
            print(string.format("[Main] 复查 foodIncome：基础 100 → %.2f（研究后应 >100）", b.value))
        end
    end
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, TimeSystem, PolicySystem, MapRenderer, UI, getMapWidget, Start, OnProvinceClicked }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
