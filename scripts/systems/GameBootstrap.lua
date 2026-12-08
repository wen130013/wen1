-- ============================================================================
-- GameBootstrap.lua — 开局步骤列表（2026-10-10 从 main.lua 拆出，246 行）
--
-- 进游戏的重活拆成有序步骤（顺序敏感：状态 → 时间 → 地图 → 界面 → 收尾）。
-- 每步带 label / weight / fn；run成对记录CPU/墙钟，首个失败立即停止。
--
-- 拆分模式：导出 M.buildSteps() 返回步骤数组；依赖通过 setDeps 注入。
-- ============================================================================

local M = {}
local Preparation = require("core.StartPreparation")
local lastProfile_ = {}

-- 计时必须成对，不用Profile.mark的“距上标签”冒充函数成本。
local function measured(label, fn)
    local cpu, wall = Preparation.clock(), Preparation.wallClock()
    local result = table.pack(pcall(fn)) -- Lua5.4允许协程穿过pcall；仍仅显式安全点yield。
    local entry = { label = label, cpuMs = (Preparation.clock() - cpu) * 1000,
        wallMs = Preparation.wallClock() - wall, ok = result[1] }
    lastProfile_[#lastProfile_ + 1] = entry
    print(string.format("[StartPerf:v1] %s CPU=%.2fms 墙钟=%.2fms ok=%s",
        label, entry.cpuMs, entry.wallMs, tostring(entry.ok)))
    if not result[1] then error(tostring(result[2]), 0) end
    return table.unpack(result, 2, result.n)
end

---@type table<string, any>
local deps = {}

    function M.buildSteps(factionId, camState, settings)
        return {
            { label = "初始化势力与省份…", weight = 22, fn = function()
                -- 0. 地图渲染由 P 社式 shader 3D 层负责（见 deps.BuildMapWidget）
                measured("world.init", function() deps.GameState.init(factionId) end)
                deps.Profile.mark("GameState.init")

                -- 侠客开局（2026-10-24）：factionId == nil 时玩家是"布衣之身"，
                --   不选国家但也不看海。造一个无国籍人物并绑定为玩家。
                --   ⚠️ 与「观察」（看海）的区别：看海 = 完全不扮演人；
                --     侠客 = 扮演一个没有国家的人。
                -- ⚠️ 2026-11-14：人物模组关闭时，选国页的「布衣入世」按钮**根本不会出现**
                --   （见 CountrySelect.lua），所以这里不需要再降级处理 ——
                --   走到这个分支说明人物系统是开着的。
                if factionId == nil and settings and settings.wanderer == true then
                    local W = require("systems.WandererSystem")
                    local c = W.create(deps.GameState, {})
                    deps.GameState.playerCharacterId = c.id
                    deps.GameState.playerCharacterRecord = c
                    deps.GameState.playerFactionId = nil
                    deps.GameState.playerContextVersion = 1
                    deps.GameState.isWandererRun = true
                    print(string.format("[Main] 侠客开局：%s（id=%s）",
                        tostring(c.name), tostring(c.id)))
                end
            end },
            { label = "初始化时间与历法…", weight = 8, fn = function()
                deps.TimeSystem.init()
                deps.GameState.speed = select(1, deps.TimeSystem.getSpeed())   -- sync initial speed to deps.UI
                deps.GameState.paused = false

                -- SHOT_SPEED=<档位 1~5> → 直接跳到该速度
                --   离屏验证"按月/按年结算"用：默认速度下要跑很久才过一个游戏月
                local shotSpeed = os.getenv and tonumber(os.getenv("SHOT_SPEED") or "")
                if shotSpeed then
                    deps.TimeSystem.setSpeed(shotSpeed)
                    deps.GameState.speed = select(1, deps.TimeSystem.getSpeed())
                    print("[Main] SHOT_SPEED=" .. tostring(shotSpeed))
                end

                -- 按月 / 按日 / 按年回调
                deps.TimeSystem.onNamed("month", "game.month", function(t) OnNewMonth(t) end)
                deps.TimeSystem.onNamed("day", "game.day", function(t) deps.OnNewDay(t) end)
                deps.TimeSystem.onNamed("year", "game.year", function(t)
                    deps.GameState._successionYearInProgress = true
                    local CS = require("systems.CharacterSystem")
                    CS.processYear(deps.GameState, t)
                    deps.LeaderSystem.processYear(deps.GameState, t)
                    -- 合法配偶家庭的年度生育统一交给 FamilySystem，避免双生育。
                    CS.processYearBirths(deps.GameState, t)
                    -- 幼主成年 → 亲政
                    CS.processRegency(deps.GameState)
                    -- 游方士人上门（每年 25% 概率来一位求仕者）
                    CS.processYearWanderers(deps.GameState)
                    deps.GameState._successionYearInProgress = nil
                    require("systems.PersonSuccession").process(deps.GameState, t)
                    require("systems.LocalFinance").reconcile(deps.GameState)
                    require("systems.Hooks").fire("year", { gameState = deps.GameState, time = t })
                end)
            end },
            { label = "准备地图（底图 / 判省图 / 配色）…", weight = 30, fn = function()
                deps.BuildMapWidget()
                deps.Profile.mark("BuildMapWidget（含地图层）")
            end },
            { label = "加载地图底图…", weight = 20, fn = function() return deps.tryLoadMapImage() end },
            { label = "构建界面…", weight = 30, fn = function()
                -- 顶栏可能提前触发ensureInit；先明确新局，避免创始人被当旧档未知谱系。
                measured("characters.ensure-new", function()
                    require("systems.CharacterSystem").ensureInit(deps.GameState, true)
                end)
                Preparation.checkpoint("bootstrap.characters")
                measured("ui.build-overlays", function() deps.BuildGameOverlays() end)
                deps.Profile.mark("BuildGameOverlays")
            end },
            { label = "进入游戏…", weight = 10, fn = function()
                -- 无缝切换到战略地图曲《运筹帷幄》
                deps.MusicManager.play("ycww")

                -- 继承选国页的镜头视角（放大位置），避免开局跳回全图
                if camState and deps.getMapWidget() then
                    if camState.camX then deps.getMapWidget().camX = camState.camX end
                    if camState.camY then deps.getMapWidget().camY = camState.camY end
                    if camState.zoom then
                        deps.getMapWidget().zoom = camState.zoom
                        deps.getMapWidget().targetZoom = camState.zoom
                    end
                    if deps.getMapWidget()._clampCamera then deps.getMapWidget():_clampCamera() end
                end

                print("[Main] 开局收尾中（尚未提交playing，玩家势力 " .. tostring(factionId) .. "）")

                -- 🔴 2026-12-01：保证"选了国就真的掌权"。
                --   用户反馈：装人物模组后选国开局，顶栏显示「观战」。
                --   根因：有人物模式下玩家身份靠 playerCharacterId 推导，
                --   而 controlledFactionId 要求此人**是君主或摄政**（isGovernor）。
                --   只要绑定缺失/指向普通人，playerFactionId 就会被推导成 nil → 观战。
                --   这里在开局最后统一兜底：绑定缺失或没掌权时，绑到所选国的国君。
                if factionId ~= nil then
                    local okF, Features = pcall(require, "core.Features")
                    local peopleOn = true
                    if okF and type(Features) == "table" and type(Features.on) == "function" then
                        peopleOn = Features.on("people")
                    end
                    if peopleOn then
                        local PC = require("core.PlayerContext")
                        local GS = deps.GameState
                        local controlled = PC.controlledFactionId(GS)
                        if controlled ~= factionId then
                            local f = GS.factions[factionId]
                            local ruler = f and PC.find(GS, f.leaderId)
                            if ruler and ruler.alive ~= false then
                                GS.playerCharacterId = ruler.id
                                GS.playerCharacterRecord = ruler
                                GS.playerContextVersion = GS.playerContextVersion or 1
                                PC.sync(GS)
                                print(string.format(
                                    "[Main] 玩家身份兜底：绑定 %s 的国君 %s（原 controlled=%s）",
                                    tostring(f.name), tostring(ruler.name), tostring(controlled)))
                            else
                                print(string.format(
                                    "[Main] ⚠️ 玩家身份兜底失败：势力 %s 找不到可用国君（leaderId=%s）",
                                    tostring(factionId), tostring(f and f.leaderId)))
                            end
                        end
                    end
                end

                -- 无人物模式（模组 100007）：把"玩家 = 所选国家"最终钉住。
                --   ⚠️ 放在开局最后一步，此时所有会改写 playerFactionId 的路径都跑完了。
                --      有人物模式不碰这里（行为完全不变）。
                do
                    local okF, Features = pcall(require, "core.Features")
                    local peopleOn = true
                    if okF and type(Features) == "table" and type(Features.on) == "function" then
                        peopleOn = Features.on("people")
                    end
                    if not peopleOn and factionId ~= nil then
                        deps.GameState.playerFactionIdDirect = factionId
                        deps.GameState.playerFactionId = factionId
                        deps.GameState.playerCharacterId = nil
                        deps.GameState.playerCharacterRecord = nil
                        deps.GameState.playerContextVersion = 1
                        print("[Main] 无人物模式：玩家国家固定为 " .. tostring(factionId))
                    end
                end

                -- 核心系统（2026-09-16）：开局记核心（= 初始归属）+ 接管 rebellion 钩子
                measured("core.ensure", function() require("systems.CoreSystem").ensureInit(deps.GameState) end)
                require("systems.CoreSystem").registerHooks()
                Preparation.checkpoint("bootstrap.cores")

                -- ensureInit第二次有ready早退；仍保留原调用与业务顺序并分别测量。
                measured("characters.ensure-ready", function()
                    require("systems.CharacterSystem").ensureInit(deps.GameState, true)
                end)
                measured("family.ensure", function()
                    require("systems.FamilySystem").ensure(deps.GameState, deps.TimeSystem.getState())
                end)
                Preparation.checkpoint("bootstrap.family")
                measured("context.restore", function() require("core.PlayerContext").restore(deps.GameState) end)
                -- 初月任务在首个正常帧准备；新局不能继承同一GameState表的旧队列。
                require("systems.StaggeredAI").reset(deps.GameState)
                Preparation.checkpoint("bootstrap.context")

                -- 截图模式附加：SHOT_ZOOM=3.0 → 直接跳到该倍率
                -- （离屏验证整图底图的 LOD 切换：≥1.0 用全分辨率图）
                local shotZoom = os.getenv and tonumber(os.getenv("SHOT_ZOOM") or "")
                if shotZoom and deps.getMapWidget() then
                    deps.getMapWidget().zoom = shotZoom
                    deps.getMapWidget().targetZoom = shotZoom
                    if deps.getMapWidget()._clampCamera then deps.getMapWidget():_clampCamera() end
                    print("[Main] SHOT_ZOOM=" .. tostring(shotZoom))
                end
                -- SHOT_SELPROV=<省id|1=玩家第一省> → 选中该省（离屏验证"选中高亮/国境轮廓"用）
                local shotSel = os.getenv and os.getenv("SHOT_SELPROV")
                if shotSel and deps.getMapWidget() then
                    local selId = tonumber(shotSel)
                    if selId == 1 or selId == nil then
                        local pf2 = deps.GameState.getPlayerFaction()
                        selId = pf2 and pf2.provinces and pf2.provinces[1] or nil
                    end
                    if selId then
                        -- 镜头也拉过去（不然选中的省可能在视口外，看不到高亮）
                        deps.getMapWidget():focusProvince(selId, tonumber(os.getenv("SHOT_ZOOM") or "") or 3.0)
                        -- SHOT_PANEL=1 → 顺便把省份面板打开（离屏验证面板里的按钮排布）
                        if os.getenv("SHOT_PANEL") == "1" and deps.GameUI.showProvincePanel then
                            local prov = deps.GameState.getProvince and deps.GameState.getProvince(selId)
                            if prov then deps.GameUI.showProvincePanel(selId, prov) end
                        end
                        print("[Main] SHOT_SELPROV=" .. tostring(selId))
                    end
                end
                -- SHOT_WASTELAND=<省id|1=玩家首省> → 把该省变成沙漠（离屏看沙漠化表现）
                local shotWaste = os.getenv and os.getenv("SHOT_WASTELAND")
                if shotWaste and deps.getMapWidget() then
                    local wid = tonumber(shotWaste)
                    if wid == 1 or wid == nil then
                        local pf3 = deps.GameState.getPlayerFaction()
                        wid = pf3 and pf3.provinces and pf3.provinces[1] or nil
                    end
                    if wid then
                        deps.GameState.setWasteland(wid, true)
                        deps.getMapWidget():focusProvince(wid, tonumber(os.getenv("SHOT_ZOOM") or "") or 2.0)
                        print("[Main] SHOT_WASTELAND=" .. tostring(wid))
                    end
                end
                -- SHOT_CAM="x,y" → 把镜头对到地图该坐标（配合 SHOT_ZOOM 看局部细节）
                local shotCam = os.getenv and os.getenv("SHOT_CAM")
                if shotCam and deps.getMapWidget() then
                    local sx, sy = shotCam:match("^(%-?%d+),(%-?%d+)$")
                    if sx then
                        deps.getMapWidget().camX = tonumber(sx)
                        deps.getMapWidget().camY = tonumber(sy)
                        if deps.getMapWidget()._clampCamera then deps.getMapWidget():_clampCamera() end
                        print("[Main] SHOT_CAM=" .. shotCam)
                    end
                end
                -- 开场日志已由 deps.GameState.init 统一写（2026-09-16：删掉这里的重复一份，
                --   修"开局出现两条一模一样的通知"）

                -- SHOT_MAPMODE=<id> → 切地图模式（离屏验证：resource 资源产出标注等）
                if os.getenv and os.getenv("SHOT_MAPMODE") then
                    deps.GameState.mapMode = os.getenv("SHOT_MAPMODE")
                    print("[Main] SHOT_MAPMODE=" .. tostring(deps.GameState.mapMode))
                end

                -- 截图模式：模拟宣战+战斗（验证战争列表/战斗卡布局）
                if os.getenv and os.getenv("SHOT_MODE") then
                    local playerId = deps.GameState.playerFactionId
                    local enemyId = nil
                    for fid, f in pairs(deps.GameState.factions) do
                        if fid ~= playerId and f.provinces and #f.provinces > 0 then
                            enemyId = fid
                            break
                        end
                    end
                    if enemyId then
                        deps.DiplomacySystem.declareWar(deps.GameState, playerId, enemyId)
                        local eprov = deps.GameState.factions[enemyId].provinces[1]
                        deps.GameState.battles = {
                            [eprov] = {
                                -- 数值随兵力总量 ÷5（2026-09-17），离屏截图才跟真实战况同一量级
                                att = { factionId = playerId, size = 160, morale = 100 },
                                def = { factionId = enemyId, size = 120, morale = 100 },
                                progress = 0.4,
                            },
                        }
                        -- SHOT_SAVELOAD=1 → 存/读档往返自检（验证"存档记录模组 + 读档校验"）
                        if os.getenv and os.getenv("SHOT_SAVELOAD") then
                            local SM = require("save.SaveManager")
                            local TS = require("core.TimeSystem")
                            local okS, errS = SM.saveToSlot(1, deps.GameState, TS.getState())
                            print("[ShotSaveLoad] 存档 → " .. tostring(okS) .. " " .. tostring(errS or ""))
                            local back = SM.loadSlot(1)
                            local md = back and back.mods
                            if md then
                                local first = (md.list or {})[1] or {}
                                print(string.format("[ShotSaveLoad] 读回：游玩集=%s 模组数=%d 首个=%s v%s",
                                    tostring(md.playset), #(md.list or {}),
                                    tostring(first.name), tostring(first.version)))
                            else
                                print("[ShotSaveLoad] ⚠️ 读回失败或无 mods 字段")
                            end
                        end
                        -- SHOT_BATTLE_DEF=<兵力> → 加大守方兵力（离屏验证"溃退"用：让攻方必败）
                        local shotDef = os.getenv and tonumber(os.getenv("SHOT_BATTLE_DEF") or "")
                        if shotDef then
                            deps.GameState.battles[eprov].def.size = shotDef
                            print("[Main] SHOT_BATTLE_DEF：守方兵力设为 " .. tostring(shotDef))
                        end
                        -- SHOT_DEFEND=1 → 造一场"敌人进攻玩家省"的战斗（守方 6 人，攻方必胜）
                        --   走真实战斗流程，验证"AI 打赢后占领玩家的省"地图怎么显示（用户实际场景）
                        if os.getenv and os.getenv("SHOT_DEFEND") then
                            local pf = deps.GameState.getPlayerFaction()
                            local pprov = pf and pf.provinces and pf.provinces[1]
                            if pprov then
                                deps.GameState.battles[pprov] = {
                                    att = { factionId = enemyId, size = 200, morale = 100 },
                                    def = { factionId = playerId, size = 6, morale = 100 },
                                    progress = 0.9,
                                }
                                print("[ShotDefend] 敌人进攻玩家省 " .. tostring(pprov) .. "（守方 6 人，攻方必胜）")
                            end
                        end
                        -- SHOT_PEACE_DLG=1 → 挂起一个 AI 求和（离屏验证"和约弹窗 → 暂停"）
                        if os.getenv and os.getenv("SHOT_PEACE_DLG") then
                            deps.GameState.pendingPeace = {
                                proposerId = enemyId, targetId = playerId, terms = { gold = 100 },
                            }
                            print("[ShotPeaceDlg] 已挂起 AI 求和，等待弹窗")
                        end
                        -- SHOT_PEACE=1 → 直接走一次"接受AI求和"（离屏验证停战收尾：清战斗 + 撤回在途军队）
                        if os.getenv and os.getenv("SHOT_PEACE") then
                            local function countBattles()
                                local n = 0
                                for _ in pairs(deps.GameState.battles or {}) do n = n + 1 end
                                return n
                            end
                            local function countArmies()
                                return #(deps.GameState.armies or {})
                            end
                            local function hasWarBetween(f1, f2)
                                for _, w in pairs(deps.GameState.wars or {}) do
                                    if (w.aId == f1 and w.dId == f2) or (w.dId == f1 and w.aId == f2) then
                                        return true
                                    end
                                end
                                return false
                            end
                            -- 造一支在途军队，覆盖"停战撤回在途部队"路径
                            deps.GameState.armies = deps.GameState.armies or {}
                            table.insert(deps.GameState.armies, {
                                factionId = playerId, from = eprov, to = eprov,
                                size = 50, morale = 80, progress = 0, totalHours = 72, realElapsed = 0,
                            })
                            local b0, a0 = countBattles(), countArmies()
                            deps.GameState.pendingPeace = {
                                proposerId = enemyId, targetId = playerId, terms = { gold = 100 },
                            }
                            local okP, reasonP = deps.DiplomacySystem.respondPendingPeace(deps.GameState, true)
                            print(string.format(
                                "[ShotPeace] 接受求和: %s (%s) | 战斗 %d→%d | 在途军队 %d→%d | 战争记录还在=%s",
                                tostring(okP), tostring(reasonP),
                                b0, countBattles(), a0, countArmies(),
                                tostring(hasWarBetween(playerId, enemyId))))
                        end
                        -- SHOT_OCCUPY=1 → 直接把该省标成"被占领"（离屏验证斜条纹用，不用等战斗打完）
                        if os.getenv and os.getenv("SHOT_OCCUPY") then
                            local p = deps.GameState.provinces[eprov]
                            if p then
                                p.occupiedBy = playerId
                                print("[Main] SHOT_OCCUPY：省 " .. tostring(eprov) .. " 标记为被占领")
                            end
                        end
                    end
                end
            end },
        }
    end


--- 六步完整顺序执行；失败会抛给准备作业，后续步骤不再继续。
function M.run(factionId, camState, settings)
    lastProfile_ = {}
    local steps = M.buildSteps(factionId, camState, settings)
    for i, st in ipairs(steps) do
        measured(string.format("step.%d %s", i, st.label), st.fn)
        -- 已超共享预算时才让出，不在廉价阶段强制多空等一帧。
        Preparation.checkpoint("bootstrap.step." .. i)
    end
    print(string.format("[Main] 六步全部完成 %d 步（等待提交完整世界）", #steps))
end

function M.getLastProfile()
    local out = {}
    for i, entry in ipairs(lastProfile_) do
        local copy = {}
        for k, v in pairs(entry) do copy[k] = v end
        out[i] = copy
    end
    return out
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, TimeSystem, UI, GameUI, Profile, MusicManager, SaveManager, DiplomacySystem, LeaderSystem, getMapWidget, BuildMapWidget, BuildGameOverlays, OnNewDay }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
