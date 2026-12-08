-- ============================================================================
-- VassalPanel.lua — 附庸（封国）管理（2026-10-24）
--
-- 背景：附庸系统**数据层早就完整**，但玩家看不到也管不了：
--   · 和约里能要求附庸（PeaceDialog，花 30 战争分）
--   · 附庸每月上缴 10% 金/粮（EconomySystem.processMonth / getBreakdown）
--   · 宗主与附庸不能互宣战（DiplomacySystem.canDeclareWar）
--   ⚠️ 但全项目**没有任何位置能解除附庸关系** —— 一旦附庸就永远是附庸，
--      只有灭国才消失。本面板补上「看」和「解除」这两块。
--
-- 数据模型：faction.vassalOf = 宗主 factionId（存档已保存）
--
-- 界面：
--   ① 我的附庸列表（本国作为宗主）：国名 / 省份数 / 兵力 / 每月进贡 / 解除按钮
--   ② 我的宗主（如果本国本身是附庸）：显示宗主 + 进贡额
--
-- 解除规则（照 EU4「Release vassal」）：
--   解除后对方立刻独立 → 双方关系压到 -35（与议和后同口径）→ 进入和平冷却
--   这不是"白送"：你会损失每月的进贡。
-- ============================================================================

local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local M = {}

--- 附庸进贡比例（与 EconomySystem 保持一致；改这里要同步改那边）
M.TRIBUTE_RATE = 0.10

--- 解除附庸后的关系值（与 PeaceSettlement.PEACE_RELATION 同口径）
M.BREAK_RELATION = -35

---@class VassalPanelWidgets
---@field panel Panel
---@field box Panel
---@field body Panel
---@field summary Label
---@field feedback Label
---@field lastRefresh number

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param w VassalPanelWidgets
---@param text string
---@param warn boolean|nil
local function say(w, text, warn)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warn and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[VassalPanel] " .. text)
end

---@param gs table
---@return table|nil
local function playerFaction(gs)
    if not gs or not gs.playerFactionId then return nil end
    return gs.factions and gs.factions[gs.playerFactionId]
end

--- 收集某国的直接附庸（不含附庸的附庸）
---@param gs table
---@param factionId number
---@return table[]
function M.vassalsOf(gs, factionId)
    local out = {}
    for _, f in pairs(gs.factions or {}) do
        if f.alive ~= false and f.vassalOf == factionId and f.id ~= factionId then
            out[#out + 1] = f
        end
    end
    table.sort(out, function(a, b)
        local pa, pb = #(a.provinces or {}), #(b.provinces or {})
        if pa ~= pb then return pa > pb end
        return (a.id or 0) < (b.id or 0)
    end)
    return out
end

--- 世界时间（月序），用于关系冷却
---@return number
local function nowMonth()
    local ok, TimeSystem = pcall(require, "core.TimeSystem")
    if ok and TimeSystem and TimeSystem.getState then
        local st = TimeSystem.getState()
        if st then return math.floor((st.year or 0) * 12 + (st.month or 0)) end
    end
    return 0
end

--- 解除附庸关系
---   前置：factionId 确实是 suzerainId 的附庸
---@param gs table
---@param factionId number 要释放的附庸
---@param suzerainId number 宗主
---@return boolean ok
---@return string msg
function M.breakVassal(gs, factionId, suzerainId)
    local v = gs.factions and gs.factions[factionId]
    local s = gs.factions and gs.factions[suzerainId]
    if not v or not s then return false, "势力不存在" end
    if v.vassalOf ~= suzerainId then return false, "该国不是你的附庸" end

    v.vassalOf = nil

    -- 关系压到 -35 并进入和平冷却（与议和后同口径：释放不等于结好）
    local rel = gs.relations
    local thisMonth = nowMonth()
    for _, pair in ipairs({ { factionId, suzerainId }, { suzerainId, factionId } }) do
        local a, b = pair[1], pair[2]
        if rel and rel[a] and rel[a][b] then
            rel[a][b].value = M.BREAK_RELATION
            rel[a][b].atWar = false
            rel[a][b].peaceCooldown = 60   -- 与 PeaceSettlement.PEACE_COOLDOWN_MONTHS 同值
            rel[a][b].brokenAt = thisMonth
        end
    end

    if gs.addMessage then
        gs.addMessage(string.format("%s 脱离 %s 的臣属，重获独立。",
            tostring(v.name), tostring(s.name)), "diplomacy",
            factionId == gs.playerFactionId or suzerainId == gs.playerFactionId)
    end
    print(string.format("[Vassal] %s 脱离 %s（关系 → %d，冷却 60 月）",
        tostring(v.name), tostring(s.name), M.BREAK_RELATION))
    return true, string.format("%s 已独立（关系 %d，60 月内不可再战）",
        tostring(v.name), M.BREAK_RELATION)
end

--- 月度进贡估算（与 EconomySystem.processMonth 的口径一致）
---@param v table 附庸势力
---@return number gold
---@return number food
function M.tributeOf(v)
    if not v then return 0, 0 end
    return math.floor((v.gold or 0) * M.TRIBUTE_RATE),
           math.floor((v.food or 0) * M.TRIBUTE_RATE)
end

--- 重建列表
---@param w VassalPanelWidgets
---@param gs table
local function rebuild(w, gs)
    w.body:ClearChildren()
    local f = playerFaction(gs)
    if not f then
        w.body:AddChild(label("未开局或无玩家势力"))
        return
    end

    local touch = HUD.touchSize(44) * 0.85
    local vassals = M.vassalsOf(gs, f.id)

    -- ① 我的宗主（如果自己是附庸）
    if f.vassalOf then
        local s = gs.factions[f.vassalOf]
        local tg, tf = M.tributeOf(f)
        w.body:AddChild(UI.Panel {
            width = "100%", padding = 8, gap = 4, borderRadius = 4,
            backgroundColor = { 60, 44, 34, 220 },
            children = {
                UI.Label { text = "本国现状：附庸", fontSize = 13,
                    fontColor = Skin.color("textWarn"), fontWeight = "bold" },
                UI.Label {
                    text = string.format("宗主：%s · 每月上缴 %d 金 / %d 粮",
                        tostring(s and s.name or "?"), tg, tf),
                    fontSize = 12, fontColor = Skin.color("textDim"), whiteSpace = "normal",
                },
                UI.Label {
                    text = "（附庸不能与宗主宣战；宗主会收到你的进贡）",
                    fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
                },
            },
        })
        w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    end

    -- ② 附庸列表
    w.body:AddChild(UI.Label {
        text = string.format("我的附庸（%d）", #vassals),
        fontSize = 13, fontColor = Skin.color("gold"), fontWeight = "bold",
    })

    if #vassals == 0 then
        w.body:AddChild(label(
            "尚无附庸。打赢一场战争后，在和约里选择「要求附庸」（花 30 战争分）即可。"))
        return
    end

    local totalG, totalF = 0, 0
    for _, v in ipairs(vassals) do
        local tg, tf = M.tributeOf(v)
        totalG, totalF = totalG + tg, totalF + tf
        local provN = #(v.provinces or {})

        w.body:AddChild(UI.Panel {
            width = "100%", padding = 7, gap = 6, borderRadius = 4,
            backgroundColor = Skin.color("rowBg"),
            children = {
                UI.Panel {
                    width = "100%", flexDirection = "row", alignItems = "center", gap = 8,
                    children = {
                        UI.Label { text = tostring(v.name or "?"), flexGrow = 1, flexBasis = 0,
                            fontSize = 13, fontColor = Skin.color("text"), maxLines = 1 },
                        UI.Label { text = string.format("%d 省", provN), width = 52,
                            fontSize = 11, fontColor = Skin.color("textDim") },
                        UI.Label { text = string.format("兵 %d", math.floor(v.armySize or 0)),
                            width = 76, fontSize = 11, fontColor = Skin.color("textDim") },
                        UI.Label { text = string.format("贡 %d金/%d粮", tg, tf),
                            width = 104, fontSize = 11, fontColor = Skin.color("gold") },
                    },
                },
                UI.Panel {
                    width = "100%", flexDirection = "row", gap = 8, justifyContent = "flex-end",
                    children = {
                        UI.Button {
                            id = "vassalBreak_" .. tostring(v.id),
                            text = "释放独立", width = 96, height = touch, fontSize = 12,
                            backgroundColor = { 92, 46, 46, 240 },
                            onClick = function()
                                local Context = require("core.PlayerContext")
                                if not Context.requireAction(gs, "释放附庸", f.id) then
                                    say(w, "没有该国国政授权", true)
                                    return
                                end
                                local ok, msg = M.breakVassal(gs, v.id, f.id)
                                say(w, msg, not ok)
                                if ok then M.refreshWidget(w, gs, true) end
                            end,
                        },
                    },
                },
            },
        })
    end

    w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    w.body:AddChild(UI.Label {
        text = string.format("合计每月进贡：%d 金 / %d 粮", totalG, totalF),
        fontSize = 12, fontColor = Skin.color("gold"),
    })
end

--- 刷新（对外入口：面板可见时由 GameUI.update 调）
---@param w VassalPanelWidgets
---@param gs table
---@param force boolean|nil
function M.refreshWidget(w, gs, force)
    if not w or not w.panel:IsVisible() then return end
    local now = os.clock()
    if not force and (now - (w.lastRefresh or 0)) < 0.5 then return end
    w.lastRefresh = now

    local f = playerFaction(gs)
    if not f then return end
    local vassals = M.vassalsOf(gs, f.id)
    local role = f.vassalOf
        and string.format("附庸于 %s", tostring((gs.factions[f.vassalOf] or {}).name or "?"))
        or "独立"
    w.summary:SetText(string.format("%s（%s）· 附庸 %d 国 · 每月进贡 10%% 金粮",
        tostring(f.name), role, #vassals))
    rebuild(w, gs)
end

--- 创建面板
---@param ctx table { refs, GameUI }
---@return Panel
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local summary = label("", "vassalSummary")
    local feedback = label("", "vassalFeedback")
    local body = UI.Panel { width = "100%", gap = 6 }
    local scroll = UI.ScrollView { width = "100%", maxHeight = 440,
        scrollY = true, scrollX = false, children = { body } }

    local box = UI.Panel {
        id = "vassalPanelBox", width = "96%", maxWidth = 720, maxHeight = "88%",
        padding = 12, gap = 8,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 8,
        pointerEvents = "auto", onClick = function() end,
    }
    local panel = UI.Panel {
        id = "vassalPanel", position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto",
        justifyContent = "center", alignItems = "center",
        children = { box },
        onClick = function() gameUI.hideVassalPanel() end,
    }

    box:AddChild(UI.Panel {
        flexDirection = "row", alignItems = "center", justifyContent = "space-between",
        width = "100%", gap = 8,
        children = {
            UI.Label {
                text = "封国 · 附庸", fontSize = 12,
                fontColor = Skin.color("text"), flexGrow = 1, flexShrink = 1,
            },
            UI.Button {
                text = "关闭", width = 70, height = HUD.touchSize(40), fontSize = 13,
                flexShrink = 0,
                onClick = function() gameUI.hideVassalPanel() end,
            },
        },
    })
    box:AddChild(UI.Divider { color = Skin.color("panelBorder"), thickness = 1 })
    box:AddChild(summary)
    box:AddChild(feedback)
    box:AddChild(scroll)

    ---@type VassalPanelWidgets
    local w = { panel = panel, box = box, body = body,
        summary = summary, feedback = feedback, lastRefresh = 0 }
    refs.vassalWidgets, refs.vassalPanel = w, panel
    -- ⚠️ 必须默认隐藏：满屏遮罩不隐藏会糊在开局画面上
    panel:Hide()
    return panel
end

--- 打开面板
---@param refs table
function M.show(refs)
    local w = refs.vassalWidgets
    if not w then return end
    w.panel:Show()
    M.refreshWidget(w, refs.gameState, true)
end

--- 关闭面板
---@param refs table
function M.hide(refs)
    local w = refs.vassalWidgets
    if w then w.panel:Hide() end
end

return M
