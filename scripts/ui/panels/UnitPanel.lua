-- ============================================================================
-- UnitPanel.lua — 军队详情面板（2026-10-10 从 GameUI.lua 拆出，609 行）
--
-- 拆分模式（详见 NoticePanel.lua 头部说明）：导出 create(ctx) / install(GameUI)，
-- ctx 注入 UI/GameUI/refs/COLORS/SmallButton，**不 require GameUI**（避免循环依赖）。
--
-- 形态 A：行军中（点地图军队旗标）→ 兵力/士气/行程 + [急行军][停止]
-- 形态 B：驻军（点自己的省）      → 兵力/归属/地形 + [调军][任将][解散]
-- 形态 C：交战中（点战斗行）      → 双方兵力/士气对照（只读）
-- ============================================================================

local M = {}

-- ── 模块级共享引用（create 时注入）──────────────────────────────
---@type any
local UI
---@type any
local GameUI
---@type table
local refs
---@type table
local COLORS
---@type function
local SmallButton

-- 前向声明：块内互相调用，定义顺序在下方按原文件保持
local moveWanted, beginArmyMoveCount, bumpMoveCount, setMoveCountMax
local showUnitPanel, hideUnitPanel, refreshUnitPanel

--- 军队对象是否仍在 gs.armies 里（2026-10-11 M05）。
---   到达 / 并入战斗 / 溃散后 MilitarySystem 会 table.remove 掉它，面板持有的
---   refs.unitTarget 可能已成旧对象 —— 不校验就会继续显示旧数据、操作旧对象。
---@param gs table|nil
---@param army table|nil
---@return boolean
local function armyAlive(gs, army)
    if not gs or not army or not gs.armies then return false end
    for i = 1, #gs.armies do
        if gs.armies[i] == army then return true end
    end
    return false
end

-- ============================================================================
-- 3.56) 军队详情面板（2026-09-23 用户："点击军队 → 弹出界面"）
--   形态 A：**行军中**（点地图上的军队旗标）→ 兵力 / 士气 / 行程 + [急行军][停止]
--   形态 B：**驻军**（点自己的省）→ 兵力 / 归属 / 地形 + [移动][征募][解散]
--   · 位置：**左下角贴边**（用户："不能挡视野""他左边有这么大的地方"），
--     不遮右下角的模式按钮；
--   · 外层 box-none + 内层 auto：点面板外照样能点地图（与征召面板同款规矩）；
--   · 按钮高 52px（手机手指友好）；兵力用大字号（用户："兵力不够明显"）。
-- ============================================================================
local function createUnitPanel()
    local MIL = require("systems.MilitarySystem")

    --- 统一按钮工厂（大尺寸、金边，风格与全局一致）
    local function mkBtn(text, w, fn, bg)
        return UI.Button {
            text = text, width = w, height = 52, fontSize = 15,
            backgroundColor = bg or { 46, 58, 78, 235 },
            hoverBackgroundColor = { 64, 80, 105, 245 },
            pressedBackgroundColor = { 34, 44, 60, 255 },
            borderRadius = 8, borderWidth = 1, borderColor = { 96, 84, 68, 180 },
            onClick = fn,
        }
    end

    --- 按钮 + 说明小字（2026-09-23 用户："按钮要有说明"，参考「世界征服者」的按钮排）
    ---   按钮占满可用宽度（flexGrow），下面一行 11px 灰字说明这个按钮干什么
    local function mkBtnCol(text, desc, fn, bg)
        return UI.Panel {
            flexGrow = 1, flexDirection = "column", gap = 3,
            children = {
                UI.Button {
                    text = text, width = "100%", height = 46, fontSize = 15,
                    backgroundColor = bg or { 46, 58, 78, 235 },
                    hoverBackgroundColor = { 64, 80, 105, 245 },
                    pressedBackgroundColor = { 34, 44, 60, 255 },
                    borderRadius = 8, borderWidth = 1, borderColor = { 96, 84, 68, 180 },
                    onClick = fn,
                },
                UI.Label {
                    text = desc, fontSize = 11, fontColor = { 148, 143, 133, 255 },
                    textAlign = "center", width = "100%",
                },
            },
        }
    end

    refs.unitTitleLabel  = UI.Label { text = "", fontSize = 16, fontColor = { 214, 172, 96, 255 }, fontWeight = "bold" }
    refs.unitTroopsLabel = UI.Label { text = "0", fontSize = 18, fontWeight = "bold", fontColor = { 235, 240, 250, 255 } }
    refs.unitMoraleLabel = UI.Label { text = "—", fontSize = 14, fontColor = { 210, 215, 225, 255 } }
    refs.unitRouteLabel  = UI.Label { text = "", fontSize = 13, fontColor = { 170, 165, 150, 255 } }
    -- 将军行（2026-09-23）：显示驻军统帅 + 统兵上限；点「任将」换人
    --   有将军的驻军才会月度自动补员（用户拍板），所以这行也是"会不会自己补兵"的提示
    refs.unitCommanderLabel = UI.Label { text = "", fontSize = 13, fontColor = { 214, 172, 96, 235 } }

    -- 兵种明细（2026-09-24 用户："我需要弄显示这里它的兵种才对，因为可能会有很多个兵种"）：
    --   一支军队可以有多个兵种，所以按**行**列出每个兵种 + 人数，而不是一行"兵种：轻步兵"。
    --   行在创建时按兵种表全建好，刷新时只改文字/显隐（UI 库不支持重建 children 重排）。
    refs.unitMixTitle = UI.Label { text = "兵种构成", fontSize = 12, fontColor = { 150, 160, 175, 255 } }
    refs.unitMixRows = {}
    refs.unitMixList = UI.Panel {
        width = "100%", flexDirection = "column", gap = 3,
        children = (function()
            local Units = require("data.Units")
            local rows = {}
            for _, u in ipairs(Units.all()) do
                -- 每行：兵种名（左） + 人数（右）
                local nameLbl = UI.Label {
                    text = u.name, fontSize = 13, fontColor = { 226, 220, 205, 255 },
                }
                local cntLbl = UI.Label {
                    text = "0", fontSize = 13, fontColor = { 235, 240, 250, 255 }, fontWeight = "bold",
                }
                local row = UI.Panel {
                    flexDirection = "row", alignItems = "center", width = "100%",
                    paddingHorizontal = 8, paddingVertical = 3,
                    backgroundColor = { 30, 38, 53, 200 }, borderRadius = 5,
                    children = {
                        nameLbl,
                        UI.Panel { flexGrow = 1 },
                        cntLbl,
                    },
                }
                refs.unitMixRows[u.id] = { row = row, name = nameLbl, count = cntLbl }
                rows[#rows + 1] = row
            end
            return rows
        end)(),
    }
    refs.unitHintLabel   = UI.Label { text = "", fontSize = 12, fontColor = { 150, 150, 150, 255 } }

    -- 交战中（2026-09-26 用户："交战中也可以看到他们的士气"）：
    --   点战斗行 → 显示**双方对照**：攻方（旗+兵力+士气） vs 守方（旗+兵力+士气）。
    --   只读 —— 交战中不给操作按钮（指挥靠调兵，不靠这里）。
    --   ⚠️ 标签必须先建好再引用（表构造器里只能写 `名字 = 值`）。
    refs.unitBattleAttName   = UI.Label { text = "", fontSize = 13, fontWeight = "bold",
                                          fontColor = { 235, 180, 170, 255 } }
    refs.unitBattleAttSize   = UI.Label { text = "0", fontSize = 15, fontWeight = "bold",
                                          fontColor = { 235, 240, 250, 255 } }
    refs.unitBattleAttMorale = UI.Label { text = "", fontSize = 12,
                                          fontColor = { 200, 170, 170, 255 } }
    refs.unitBattleDefName   = UI.Label { text = "", fontSize = 13, fontWeight = "bold",
                                          fontColor = { 180, 200, 235, 255 } }
    refs.unitBattleDefSize   = UI.Label { text = "0", fontSize = 15, fontWeight = "bold",
                                          fontColor = { 235, 240, 250, 255 } }
    refs.unitBattleDefMorale = UI.Label { text = "", fontSize = 12,
                                          fontColor = { 170, 185, 210, 255 } }
    refs.unitBattleRow = UI.Panel {
        width = "100%", flexDirection = "row", alignItems = "center", gap = 6,
        paddingHorizontal = 8, paddingVertical = 8,
        backgroundColor = { 44, 30, 34, 220 }, borderRadius = 8,
        children = {
            -- 攻方
            UI.Panel {
                flexGrow = 1, flexShrink = 1, flexDirection = "column", gap = 2,
                children = {
                    refs.unitBattleAttName,
                    UI.Panel {
                        flexDirection = "row", alignItems = "baseline", gap = 4,
                        children = {
                            refs.unitBattleAttSize,
                            refs.unitBattleAttMorale,
                        },
                    },
                },
            },
            UI.Label { text = "⚔", fontSize = 16, fontColor = { 214, 172, 96, 255 }, flexShrink = 0 },
            -- 守方
            UI.Panel {
                flexGrow = 1, flexShrink = 1, flexDirection = "column", gap = 2,
                alignItems = "flex-end",
                children = {
                    refs.unitBattleDefName,
                    UI.Panel {
                        flexDirection = "row", alignItems = "baseline", gap = 4,
                        children = {
                            refs.unitBattleDefMorale,
                            refs.unitBattleDefSize,
                        },
                    },
                },
            },
        },
    }
    refs.unitCloseBtn    = UI.Button {
        -- ⚠️ 用 "×"（U+00D7）而不是 "✕"（U+2715）：MiSans 里没有 U+2715，
        --   渲染成一个方框豆腐块（2026-09-24 用户截图反馈）。同文件征召面板的关闭键
        --   一直用的就是 "×"，能正常显示。
        text = "×", width = 46, height = 46, fontSize = 22,
        -- flexShrink = 0：标题行是 row 容器，默认 flexShrink=1 会把按钮**压成竖条**
        --   （2026-09-23 用户："这个叉号为什么是长方形"）→ 固定尺寸不让它被压缩
        flexShrink = 0,
        backgroundColor = { 40, 36, 34, 230 }, hoverBackgroundColor = { 78, 22, 26, 255 },
        borderRadius = 6, borderWidth = 1, borderColor = { 96, 84, 68, 180 },
        onClick = function()
            hideUnitPanel()
            -- 军队旗的沿形金光一起熄灭（2026-09-23）
            if GameUI.onClearMapHighlight then GameUI.onClearMapHighlight() end
        end,
    }

    -- 形态 A 按钮：急行军 / 停止（等宽两列，各带一行说明）
    --   2026-10-11（M05）：两个按钮都先校验军队**还在 gs.armies 里**。
    --   面板每 0.25s 才刷新一次，这中间军队可能已到达/并入战斗被移除；
    --   直接对旧对象调 forcedMarch/stopArmy 会改到不该改的字段。
    refs.unitArmyBtns = UI.Panel {
        flexDirection = "row", gap = 10, width = "100%",
        children = {
            mkBtnCol("急行军", "加速，伤士气", function()
                local t, gs = refs.unitTarget, refs.gameState
                if not armyAlive(gs, t) then hideUnitPanel(); return end
                if not require("core.PlayerContext").requireAction(gs, "指挥军队", t.factionId) then return end
                local ok, msg = MIL.forcedMarch(t)
                if refs.unitHintLabel and msg then refs.unitHintLabel:SetText(msg) end
                refreshUnitPanel(refs.gameState)
            end, { 96, 66, 40, 235 }),
            mkBtnCol("停 止", "就地驻防", function()
                local t, gs = refs.unitTarget, refs.gameState
                if not armyAlive(gs, t) then hideUnitPanel(); return end
                if not require("core.PlayerContext").requireAction(gs, "指挥军队", t.factionId) then return end
                -- 落点由 stopArmy 决定并回传（含"就近找己方省"兜底）；
                --   面板不能再自己按 progress 猜，否则会切到系统实际没去的省（M05）。
                local ok, destId = MIL.stopArmy(gs, t)
                if ok and destId then
                    -- 停下来 = 就地驻防 → 面板切换成驻军形态（继续展示，不闪断）
                    showUnitPanel({ provId = destId }, "garrison")
                end
            end),
        },
    }

    -- 形态 B 按钮：调军 / 任将 / 解散（等宽，各带一行说明）
    --   为什么没有「征募」：顶部「军队」页就是征兵入口（2026-09-23 用户："征募…上边有军队
    --     所以说就不需要这个了"）。
    --   为什么没有「分兵」：我们的军队模型 = **省里的驻军数字**（不是 CK3 那种可自由移动的
    --     独立军团）。"派一部分兵出去、留一部分守家"这件事本身就是「调军」在做。
    --     真要拆成两支**独立军团**，得先把军队对象化（后续大改）。
    --   为什么没有「合并」：同理 —— 同一格里永远只有一个驻军数字，没有"多支可合并"。
    -- 调军数量（2026-10-04 用户："仿照他们去弄" —— 照征兵面板的做法：
    --   可手打 + 两侧 ± 按钮；原来固定派一半，玩家没法选）
    refs.unitMoveCountField = UI.TextField {
        id = "unitMoveCountField",
        value = "100",
        height = 46, width = 100, flexGrow = 1, flexShrink = 1, fontSize = 16,
        onChange = function() refreshUnitPanel(refs.gameState) end,
    }
    refs.unitMoveCountRow = UI.Panel {
        id = "unitMoveCountRow",
        width = "100%", padding = 10, gap = 8,
        backgroundColor = { 30, 38, 53, 235 }, borderRadius = 7,
        children = {
            UI.Label { text = "调军数量", fontSize = 13, fontColor = COLORS.gold },
            UI.Panel {
                flexDirection = "row", alignItems = "center", gap = 8, width = "100%",
                children = {
                    UI.Button {
                        id = "unitMoveMinus", text = "−100", width = 74, height = 46, fontSize = 14, flexShrink = 0,
                        backgroundColor = { 46, 58, 78, 235 },
                        hoverBackgroundColor = { 66, 82, 108, 245 },
                        pressedBackgroundColor = { 38, 48, 66, 250 },
                        borderRadius = 6,
                        onClick = function() bumpMoveCount(-100) end,
                    },
                    refs.unitMoveCountField,
                    UI.Button {
                        id = "unitMovePlus", text = "+100", width = 74, height = 46, fontSize = 14, flexShrink = 0,
                        backgroundColor = { 46, 58, 78, 235 },
                        hoverBackgroundColor = { 66, 82, 108, 245 },
                        pressedBackgroundColor = { 38, 48, 66, 250 },
                        borderRadius = 6,
                        onClick = function() bumpMoveCount(100) end,
                    },
                },
            },
            UI.Label {
                id = "unitMoveMaxBtn", text = "全部调走", fontSize = 12,
                fontColor = { 235, 180, 120, 255 },
                pointerEvents = "auto",
                onClick = function() setMoveCountMax() end,
            },
        },
    }

    refs.unitGarrisonBtns = UI.Panel {
        flexDirection = "row", gap = 8, width = "100%",
        children = {
            mkBtnCol("调 军", "点地图选目标省", function()
                local t = refs.unitTarget
                if t and GameUI.startArmyMove then GameUI.startArmyMove(t.provId) end
            end),
            mkBtnCol("任 将", "指派统帅", function()
                local t = refs.unitTarget
                if t and GameUI.showCommanderPick then GameUI.showCommanderPick(t.provId) end
            end),
            mkBtnCol("解 散", "遣散这些兵", function()
                local t, gs = refs.unitTarget, refs.gameState
                if not t or not gs or not gs.playerFactionId then return end
                if not require("core.PlayerContext").requireAction(gs, "解散驻军", gs.playerFactionId) then return end
                local n = MIL.disbandGarrison(gs, gs.playerFactionId, t.provId)
                if n <= 0 then
                    refs.unitHintLabel:SetText("这里不是你的省，或没有可遣散的兵")
                else
                    refs.unitHintLabel:SetText(string.format("已遣散 %d 兵", n))
                    refreshUnitPanel(gs)
                end
            end, { 96, 40, 40, 235 }),
        },
    }

    refs.unitPanelBox = UI.Panel {
                -- 贴左贴底（2026-09-23 用户："这个下边儿和左边儿怎么都没有贴满"）：
                --   去掉 marginLeft / marginBottom，左边和下边完全贴住屏幕边缘；
                --   只留左上的圆角，避免贴着屏幕边还露出圆角缺口。
                width = 360,
                -- ⚠️ 高度上限由 syncNavigationLayout 按屏高写（2026-10-05 用户：横屏小屏
                --   "都抄边了" —— 面板原来没上限，内容一撑就顶穿顶栏，标题被切）。
                --   这里给个保守默认，真正生效值在布局时算。
                maxHeight = 480,
                -- ⚠️ 必须**完全不透明**（2026-09-24 用户截图反馈：面板里透出地图上的
                --   省份标签「巴 180」，看着像 UI 里多了两个莫名的方框）。
                --   原来是 245/255，剩下的 4% 透明度足够让背后的地图标签显形。
                backgroundColor = { 26, 24, 22, 255 },
                borderRadiusTopRight = 10,
                borderWidth = 1, borderColor = { 96, 84, 68, 220 },
                padding = 14, gap = 8,
                pointerEvents = "auto",
                onClick = function() end,        -- 点面板本体不关
                children = {
                    -- 标题行
                    UI.Panel {
                        flexDirection = "row", alignItems = "center", width = "100%",
                        children = {
                            refs.unitTitleLabel,
                            UI.Panel { flexGrow = 1 },
                            refs.unitCloseBtn,
                        },
                    },
                    -- 兵力 + 士气**压成一行**（2026-09-23 用户："还有能不能把它们放在一个行"）
                    --   兵力数字从 30 号降到 22 号（用户："这个数字太大了"），仍是最醒目的一项
                    UI.Panel {
                        flexDirection = "row", alignItems = "flex-end", gap = 10, width = "100%",
                        paddingVertical = 6, paddingHorizontal = 10,
                        backgroundColor = { 30, 44, 66, 225 }, borderRadius = 8,
                        children = {
                            UI.Label { text = "兵力", fontSize = 12, fontColor = { 150, 160, 175, 255 } },
                            refs.unitTroopsLabel,
                            UI.Panel { flexGrow = 1 },
                            UI.Label { text = "士气", fontSize = 12, fontColor = { 150, 160, 175, 255 } },
                            refs.unitMoraleLabel,
                        },
                    },
                    refs.unitRouteLabel,
                    refs.unitCommanderLabel,
                    refs.unitBattleRow,     -- 交战中：双方对照（默认隐藏）
                    refs.unitHintLabel,
                    -- 兵种构成（2026-09-24）：兵种可能很多，给一个**可滚动**的明细区，
                    --   最多占 150px 高，超出就滚 —— 否则兵种一多会把下面的按钮顶出屏幕
                    refs.unitMixTitle,
                    UI.ScrollView {
                        -- flexShrink=1：屏矮时**这个区先让位**（它是唯一可压缩的），
                        --   否则面板被 maxHeight 夹住后，多出来的部分会把标题挤出可视区
                        width = "100%", maxHeight = 150, flexShrink = 1,
                        scrollY = true, scrollX = false, showScrollbar = true,
                        children = { refs.unitMixList },
                    },
                    UI.Divider { color = { 96, 84, 68, 150 }, thickness = 1 },
                    refs.unitMoveCountRow,   -- 调军数量（仅驻军形态显示）
                    refs.unitArmyBtns,
                    refs.unitGarrisonBtns,
                },
    }
    refs.unitPanel = UI.Panel {
        position = "absolute", left = 0, bottom = 0,
        pointerEvents = "box-none",          -- 面板外穿透，不挡地图点击
        children = { refs.unitPanelBox },
    }
    refs.unitPanel:Hide()
    return refs.unitPanel
end

--- 调军数量：读输入框（空/非法 → 取当前驻军；上限 = 驻军数）
---   2026-10-04 修：进调军模式时会 hideUnitPanel（它清掉 unitTarget），
---   所以这里优先用进入时**记下的** cap（refs.moveCap_），没有才回退到面板。
---@return number
moveWanted = function()
    local cap = refs.moveCap_
    if not cap or cap < 1 then
        local t = refs.unitTarget
        local gs = refs.gameState
        local prov = t and gs and gs.provinces and gs.provinces[t.provId] or nil
        cap = prov and (prov.garrison or 0) or 0
    end
    if cap < 1 then return 0 end
    local raw = refs.unitMoveCountField and refs.unitMoveCountField:GetValue() or ""
    local n = tonumber(raw) or cap
    if n < 1 then n = 1 end
    if n > cap then n = cap end
    return math.floor(n)
end

--- 进入调军模式时记下"这次能调多少"（面板随后会被关掉，状态不能靠它）
---@param cap number
beginArmyMoveCount = function(cap)
    refs.moveCap_ = math.max(0, math.floor(cap or 0))
    -- 输入框里的值若超出新上限，夹回去
    if refs.unitMoveCountField then
        local cur = tonumber(refs.unitMoveCountField:GetValue()) or 0
        if cur < 1 or cur > refs.moveCap_ then
            refs.unitMoveCountField:SetValue(tostring(math.max(1, math.floor(refs.moveCap_ * 0.5))))
        end
    end
end

--- 加减调军数量（照征兵面板的 bump）
---@param delta number
bumpMoveCount = function(delta)
    local n = moveWanted() + delta
    local t = refs.unitTarget
    local gs = refs.gameState
    local prov = t and gs and gs.provinces and gs.provinces[t.provId] or nil
    local cap = prov and (prov.garrison or 0) or 0
    if n < 1 then n = 1 end
    if n > cap then n = cap end
    if refs.unitMoveCountField then refs.unitMoveCountField:SetValue(tostring(n)) end
    refreshUnitPanel(gs)
end

--- 一键全部调走（2026-10-04：仿照 CK3 可自由分兵，允许不留守军）
setMoveCountMax = function()
    local t = refs.unitTarget
    local gs = refs.gameState
    local prov = t and gs and gs.provinces and gs.provinces[t.provId] or nil
    local cap = prov and (prov.garrison or 0) or 0
    if refs.unitMoveCountField then refs.unitMoveCountField:SetValue(tostring(cap)) end
    refreshUnitPanel(gs)
end

--- 打开军队面板
---@param target table 行军军队对象（army）或 { provId = n }（驻军）或战斗对象（battle）
---@param mode string "army"（行军）| "garrison"（驻军）| "battle"（交战，2026-09-26）
showUnitPanel = function(target, mode)
    if not refs.unitPanel or not target then return end
    refs.unitTarget = target
    refs.unitMode = mode or "army"
    -- 是不是**自己的**军队（2026-09-24 用户："为什么点击敌人的军队会出现和我们一样的操作"）
    --   别人的军队/驻军：只看信息（将军、兵种、兵力），**不给任何操作按钮**
    --   （AoH3 也是这么做的：点敌国军队只弹详情）
    local gs = refs.gameState
    local pfId = gs and gs.playerFactionId
    local ownerId
    if refs.unitMode == "battle" then
        -- 交战中：任一方是自己 → 算"自己的仗"（但交战形态本来就不给按钮，只读）
        local att = target.att and target.att.factionId
        local def = target.def and target.def.factionId
        ownerId = (att == pfId and att) or (def == pfId and def) or att
    elseif refs.unitMode == "garrison" then
        local p = gs and gs.provinces and gs.provinces[target.provId]
        ownerId = p and (p.occupiedBy or p.ownerId)
    else
        ownerId = target.factionId
    end
    refs.unitIsOwn = (pfId ~= nil and ownerId == pfId)
    if refs.unitArmyBtns then
        if refs.unitMode == "army" and refs.unitIsOwn then refs.unitArmyBtns:Show() else refs.unitArmyBtns:Hide() end
    end
    if refs.unitGarrisonBtns then
        if refs.unitMode == "garrison" and refs.unitIsOwn then refs.unitGarrisonBtns:Show() else refs.unitGarrisonBtns:Hide() end
    end
    refs.unitPanel:Show()
    refreshUnitPanel(refs.gameState)
end

--- 关闭军队面板
hideUnitPanel = function()
    if refs.unitPanel then refs.unitPanel:Hide() end
    refs.unitTarget = nil
    refs.unitMode = nil
end

--- 填充"兵种构成"明细（2026-09-24）
---   一支军队可以有多个兵种 → 按行列出「兵种名 + 人数」，只显示**有人的**兵种。
---   行是创建时全建好的，这里只改文字 + 显隐（UI 库不支持重建 children 重排）。
---@param detail table<string, number> 兵种id → 人数
---@param total number 总兵力（用于显示占比）
local function fillUnitMix(detail, total)
    if not refs.unitMixRows then return end
    local Units = require("data.Units")
    local shown = 0
    for _, u in ipairs(Units.all()) do
        local cell = refs.unitMixRows[u.id]
        if cell then
            local n = math.floor((detail and detail[u.id]) or 0)
            if n > 0 then
                local pct = (total and total > 0) and math.floor(n / total * 100 + 0.5) or 0
                cell.name:SetText(u.name)
                cell.count:SetText(string.format("%d（%d%%）", n, pct))
                cell.row:Show()
                shown = shown + 1
            else
                cell.row:Hide()
            end
        end
    end
    -- 一个兵种都没有（兵力 0）→ 给一行提示，别让这块空着
    if shown == 0 and refs.unitMixTitle then
        refs.unitMixTitle:SetText("兵种构成（无兵力）")
    elseif refs.unitMixTitle then
        refs.unitMixTitle:SetText("兵种构成")
    end
end

--- 刷新军队面板（行军进度/兵力会随时间变 → 由 Update 定时调）
---@param gs table|nil
refreshUnitPanel = function(gs)
    if not refs.unitPanel or not refs.unitPanel:IsVisible() then return end
    local t = refs.unitTarget
    if not t then return end
    gs = gs or refs.gameState
    if not gs then return end

    local UnitsM = require("data.Units")

    local function nameOf(pid)
        local p = gs.provinces and pid and gs.provinces[pid]
        return (p and p.name) or tostring(pid or "?")
    end

    if refs.unitBattleRow then
        if refs.unitMode == "battle" then refs.unitBattleRow:Show() else refs.unitBattleRow:Hide() end
    end
    -- 调军数量行默认藏起来：只有"自己的驻军"分支会重新打开（2026-10-04）
    if refs.unitMoveCountRow then refs.unitMoveCountRow:Hide() end
    -- 兵种构成区只在"行军/驻军"形态显示（交战形态已在上面单独隐藏）
    if refs.unitMode ~= "battle" then
        if refs.unitMixTitle then refs.unitMixTitle:Show() end
        if refs.unitMixList then refs.unitMixList:Show() end
    end

    if refs.unitMode == "battle" then
        -- 🔴 2026-10-11（M04）：先确认这场战斗**还在进行**。
        --   战斗结束（MilitarySystem 清 gs.battles）后 refs.unitTarget 仍指着旧对象，
        --   不检查的话面板会继续显示"交战中"的旧数据（HOI4 同款 bug）。
        --   按 P 社做法：战斗窗口随战斗结束关闭（战报由消息条接管）。
        local b = t
        local bpid = t.provId
        if not bpid and gs.battles then
            for pid2, b2 in pairs(gs.battles) do
                if b2 == b then bpid = pid2; break end
            end
        end
        if not bpid or not (gs.battles and gs.battles[bpid] == b) then
            hideUnitPanel()   -- 战斗已结束：关面板（消息条已有战报）
            return
        end
        -- 双方对照 —— 旗色 + 兵力 + **各自的士气**
        local att, def = b.att or {}, b.def or {}
        local attFac = gs.factions and gs.factions[att.factionId]
        local defFac = gs.factions and gs.factions[def.factionId]
        local attName = (attFac and attFac.name) or "?"
        local defName = (defFac and defFac.name) or "?"
        refs.unitTitleLabel:SetText("交战中 · " .. nameOf(bpid))
        refs.unitBattleAttName:SetText("⚔ " .. attName)
        refs.unitBattleDefName:SetText(defName .. " ⚔")
        refs.unitBattleAttSize:SetText(string.format("%d", math.floor(att.size or 0)))
        refs.unitBattleDefSize:SetText(string.format("%d", math.floor(def.size or 0)))
        -- 士气：低于溃逃线（20）标红，提醒"快崩了"
        local function moraleTxt(m)
            m = math.floor(m or 0)
            return string.format("士气 %d", m)
        end
        refs.unitBattleAttMorale:SetText(moraleTxt(att.morale))
        refs.unitBattleDefMorale:SetText(moraleTxt(def.morale))
        local rout = require("config.GameConfig").Military.ROUT_MORALE or 20
        refs.unitBattleAttMorale.props.fontColor =
            ((att.morale or 0) <= rout + 10) and { 255, 130, 120, 255 } or { 200, 170, 170, 255 }
        refs.unitBattleDefMorale.props.fontColor =
            ((def.morale or 0) <= rout + 10) and { 255, 130, 120, 255 } or { 170, 185, 210, 255 }
        -- 顶部"兵力"栏在交战形态下不重复显示（双方数字已在对照行里）
        refs.unitTroopsLabel:SetText("—")
        refs.unitMoraleLabel:SetText("—")
        refs.unitRouteLabel:SetText("")
        refs.unitCommanderLabel:SetText("")
        refs.unitHintLabel:SetText("士气 ≤ " .. tostring(rout) .. " 时该方溃退")
        -- 交战形态不显示"兵种构成"（那是驻军面板的东西；这里双方数字已在对照行）
        if refs.unitMixTitle then refs.unitMixTitle:Hide() end
        if refs.unitMixList then refs.unitMixList:Hide() end
    elseif refs.unitMode == "army" then
        -- 🔴 2026-10-11（M05）：先确认这支军队**还在 gs.armies 里**。
        --   到达 / 并入战斗 / 溃散后 MilitarySystem 会 table.remove 掉它，
        --   面板持有的 refs.unitTarget 成了旧对象；不校验就会一直显示
        --   「行军中 · 还需 0.0 天」的假数据（与 M04 战斗面板同型）。
        if not armyAlive(gs, t) then
            hideUnitPanel()
            return
        end
        local fromId = t.from or t.fromProvinceId
        local toId   = t.to or t.toProvinceId
        local total  = t.totalHours or 72
        local prog   = math.min(1, math.max(0, (t.progress or 0) / (total > 0 and total or 1)))
        local leftDays = math.max(0, (total - (t.progress or 0)) / 24)
        local f = gs.factions and gs.factions[t.factionId]

        -- 状态分层（2026-10-11 M05）：不再一律写「行军中／还需 0.0 天」。
        --   照 EU4（撤退打斜线标记）/ HOI4（行进中 vs 受阻分开）：
        --   把"在动"与"没在动"分开，玩家一眼能看出军队到底什么状况。
        --   · 流亡（和谈残兵，只回本土归营）      → 流亡中
        --   · 溃退（士气崩了撤往己方省）          → 溃退中
        --   · 受阻（到达却无落脚点，原地等）      → 受阻
        --   · 现实等待（游戏进度已满，等现实秒数）→ 途中·等待到达
        --   · 急行军（主动加速、伤士气）          → 急行军中
        --   · 其余                                → 行军中
        local state
        if t.exiled then
            state = "流亡中"
        elseif t.retreating then
            state = "溃退中"
        elseif t._blocked then
            state = "受阻"
        else
            local minReal = require("config.GameConfig").Military.MIN_MARCH_REAL_SEC or 0
            local realReady = (minReal <= 0) or ((t.realElapsed or 0) >= minReal)
            if prog >= 1 and not realReady then
                state = "途中 · 等待到达"
            elseif t.forced then
                state = "急行军中"
            else
                state = "行军中"
            end
        end
        refs.unitTitleLabel:SetText((f and f.name or "?") .. "军 · " .. state)
        refs.unitTroopsLabel:SetText(string.format("%d", math.floor(t.size or 0)))
        refs.unitMoraleLabel:SetText(string.format("%d / 100", math.floor(t.morale or 0)))
        refs.unitRouteLabel:SetText(string.format("%s → %s", nameOf(fromId), nameOf(toId)))
        -- 提示按状态给，不再一律"还需 N 天"（受阻/流亡时"还需 0 天"是误导）
        if state == "流亡中" then
            refs.unitHintLabel:SetText("和谈残兵 · 正在返回本土归营")
        elseif state == "溃退中" then
            refs.unitHintLabel:SetText(string.format("士气崩溃，撤往己方省份 · 还需 %.1f 天", leftDays))
        elseif state == "受阻" then
            refs.unitHintLabel:SetText("目标无安全落脚点 · 原地待命（可停止就地驻防）")
        elseif state == "途中 · 等待到达" then
            refs.unitHintLabel:SetText("已走完游戏时间 · 等待现实时间到达（极速档可见移动过程）")
        else
            refs.unitHintLabel:SetText(string.format("还需 %.1f 天（%.0f%%）%s",
                leftDays, prog * 100, state == "急行军中" and "　·　急行军中" or ""))
        end
        -- 行军部队的兵种构成（部队自带 unitMix；老存档没有 → 按势力主力兵种兜底）
        local size = math.floor(t.size or 0)
        local mix = UnitsM.normalizeMix(t.unitMix, UnitsM.mainOf(f).id)
        local detail = {}
        for id, r in pairs(mix) do detail[id] = math.floor(size * r) end
        fillUnitMix(detail, size)
    else
        local p = gs.provinces and t.provId and gs.provinces[t.provId]
        if not p then return end
        local MIL2 = require("systems.MilitarySystem")
        local controllerId = MIL2.controller(p)
        local f = gs.factions and gs.factions[controllerId]
        -- 占领状态可能在面板打开后变化，操作权跟随当前驻军，不跟随领土名义主人。
        refs.unitIsOwn = gs.playerFactionId ~= nil and controllerId == gs.playerFactionId
            and not (gs.battles and gs.battles[p.id])
        if refs.unitGarrisonBtns then refs.unitGarrisonBtns:SetVisible(refs.unitIsOwn) end
        refs.unitTitleLabel:SetText((p.name or "?") .. " · 驻军")
        -- 兵力显示"当前 / 统兵上限"（2026-09-23 用户："数字太大"+要有上限可看）
        --   有将军 → 上限 = 将军军事属性 × 500（补员目标）；没将军 → 不显示上限
        local cap = f and MIL2.commanderCapacity(gs, f, p.id) or nil
        if cap then
            refs.unitTroopsLabel:SetText(string.format("%d / %d", math.floor(p.garrison or 0), cap))
        else
            refs.unitTroopsLabel:SetText(string.format("%d", math.floor(p.garrison or 0)))
        end
        refs.unitMoraleLabel:SetText(string.format("%d / 100", math.floor(p.morale or 100)))
        -- 归属 / 地形（兵种改由下面的「兵种构成」明细负责，2026-09-24）
        refs.unitRouteLabel:SetText(string.format("归属：%s　　地形：%s",
            (f and f.name) or "无主", p.terrain or "平原"))
        -- 兵种构成明细（真实比例，不再是"势力主力兵种"一行字）
        fillUnitMix(UnitsM.detailOf(p, f), math.floor(p.garrison or 0))
        -- 将军行：有 → "统帅：姓名（军事 4 · 每月自动补员）"；没有 → 提示不会自动补员
        if refs.unitCommanderLabel then
            local cmd = f and MIL2.getProvinceCommander(gs, f.id, p.id) or nil
            if cmd then
                refs.unitCommanderLabel:SetText(string.format("统帅：%s（军事 %d%s）",
                    tostring(cmd.name), cmd.military or 3,
                    refs.unitIsOwn and MIL2.canRecruitIn(gs, f.id, p.id)
                        and " · 每月自动补员" or ""))
            elseif refs.unitIsOwn then
                refs.unitCommanderLabel:SetText("统帅：未指派（不自动补员）")
            else
                refs.unitCommanderLabel:SetText("统帅：未知")
            end
        end
        -- 提示语取消（2026-09-23 用户："在自家省份内可征募补员解散会永久损失这些兵，这些取消"）
        --   别人的军队：给一行说明"只能看不能操作"（2026-09-24）
        refs.unitHintLabel:SetText(refs.unitIsOwn and "" or "别国军队 · 只能查看")
        -- 调军数量行：只在"自己的驻军"时显示（2026-10-04）
        --   别人的省不能调军；行军/交战形态也没有"调军"这个动作
        if refs.unitMoveCountRow then
            local show = refs.unitIsOwn and true or false
            refs.unitMoveCountRow:SetVisible(show)
            if show and refs.unitMoveCountField then
                local cap = math.floor(p.garrison or 0)
                local cur = tonumber(refs.unitMoveCountField:GetValue()) or 0
                -- 驻军变了（补员/战斗）时把默认值跟到"一半"，但不覆盖玩家已填的合法值
                if cur < 1 or cur > cap then
                    refs.unitMoveCountField:SetValue(tostring(math.max(1, math.floor(cap * 0.5))))
                end
            end
        end
    end
end


--- 把本模块的方法挂回 GameUI 主表
---@param gameUI table GameUI 主表
function M.install(gameUI)
    gameUI.moveWanted          = moveWanted
    gameUI.beginArmyMoveCount  = beginArmyMoveCount
    gameUI.bumpMoveCount       = bumpMoveCount
    gameUI.setMoveCountMax     = setMoveCountMax
    gameUI.showUnitPanel       = showUnitPanel
    gameUI.hideUnitPanel       = hideUnitPanel
    gameUI.refreshUnitPanel    = refreshUnitPanel
end

--- 创建军队详情面板
---@param ctx table 共享上下文
---@return Widget unitPanel
function M.create(ctx)
    UI          = ctx.UI
    GameUI      = ctx.GameUI
    refs        = ctx.refs
    COLORS      = ctx.COLORS
    SmallButton = ctx.SmallButton
    return createUnitPanel()
end

return M
