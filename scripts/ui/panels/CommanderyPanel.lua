-- ============================================================================
-- CommanderyPanel.lua — 郡守 / 刺史 任免（2026-10-22）
--
-- 背景：CommanderySystem 早已实现完整的郡/州分组、任免、考课升降，
--   但 **scripts/ui/ 里零引用** —— 玩家只能看 AI 任命，自己无法任命地方官。
--   本面板把这块补齐，是"地方官阶梯"里唯一的玩家操作入口。
--
-- 数据模型（CommanderySystem）：
--   郡 = 3 省一组（地理连片），州 = 3 郡一组
--   appointments[factionId][rankId][groupIdx] = actorId
--
-- 界面：
--   顶部切换「郡守 / 刺史」
--   中间是分组列表：每个郡/州一行，显示"下辖省份 + 现任 + 任命按钮"
--   点「任命」弹出候选人（本国存活成年人，按管理/谋略排序）
-- ============================================================================

local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Commandery = require("systems.CommanderySystem")
local Ranks = require("data.Ranks")
local M = {}

---@class CommanderyPanelWidgets
---@field panel Panel
---@field box Panel
---@field body Panel
---@field scroll ScrollView
---@field summary Label
---@field feedback Label
---@field rankButtons table<string, Button>
---@field rankId string
---@field pendingGroup number|nil 正在选人的组号
---@field lastRefresh number

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param w CommanderyPanelWidgets
---@param text string
---@param warn boolean|nil
local function say(w, text, warn)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warn and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[CommanderyPanel] " .. text)
end

--- 取本国开局的势力对象
---@param gs table
---@return table|nil
local function playerFaction(gs)
    if not gs or not gs.playerFactionId then return nil end
    return gs.factions and gs.factions[gs.playerFactionId]
end

--- 组内省份名串（"陈城、胡、苦"）
---@param gs table
---@param pids number[]
---@return string
local function provinceNames(gs, pids)
    local Provinces = require("data.Provinces")
    local out = {}
    for i = 1, math.min(#pids, 4) do
        local p = Provinces.byId[pids[i]]
        out[#out + 1] = (p and p.name) or tostring(pids[i])
    end
    if #pids > 4 then out[#out + 1] = "…" end
    return table.concat(out, "、")
end

--- 候选人列表（本国存活成年人，按该官阶要求的属性排序）
---@param gs table
---@param factionId number
---@param attr string
---@return table[]
local function candidates(gs, factionId, attr)
    local CS = require("systems.CharacterSystem")
    local out = {}
    for _, c in ipairs(CS.listOf(gs, factionId) or {}) do
        if c.alive and (c.age or 0) >= 16 then
            out[#out + 1] = c
        end
    end
    table.sort(out, function(a, b)
        local av = (a[attr] or 0) * 10 + (a.loyalty or 0) * 0.1
        local bv = (b[attr] or 0) * 10 + (b.loyalty or 0) * 0.1
        if av ~= bv then return av > bv end
        return (a.id or 0) < (b.id or 0)   -- 确定性 tie-break
    end)
    return out
end

--- 重建分组列表
---@param w CommanderyPanelWidgets
---@param gs table
local function rebuild(w, gs)
    w.body:ClearChildren()
    local f = playerFaction(gs)
    if not f then
        w.body:AddChild(label("未开局或无玩家势力"))
        return
    end

    local g = Commandery.grouping(gs, f.id)
    local rank = Ranks.get(w.rankId)
    if not rank then return end

    local groups = (w.rankId == "junshou") and g.commanderies or g.prefectures
    if not groups or #groups == 0 then
        w.body:AddChild(label("尚无" .. rank.name .. "辖区（需先拥有足够相邻省份）"))
        return
    end

    local touch = HUD.touchSize(40)
    for gi, pids in ipairs(groups) do
        local holder = Commandery.holderOf(gs, f.id, w.rankId, gi)
        local holderText = holder and ("现任：" .. tostring(holder.name)) or "现任：空缺"

        local function appoint()
            w.pendingGroup = gi
            w.pendingActor = nil
            M.refreshWidget(w, gs, true)
        end

        w.body:AddChild(UI.Panel {
            width = "100%", flexDirection = "row", alignItems = "center", gap = 8,
            paddingHorizontal = 8, paddingVertical = 6,
            backgroundColor = Skin.color("panelBgSoft"), borderRadius = 6,
            children = {
                UI.Label {
                    text = string.format("%s %d", rank.name == "郡守" and "郡" or "州", gi),
                    fontSize = 12, fontColor = Skin.color("gold"), width = 90, flexShrink = 0,
                },
                UI.Label {
                    text = provinceNames(gs, pids), fontSize = 11,
                    fontColor = Skin.color("text"), flexGrow = 1, flexShrink = 1, whiteSpace = "normal",
                },
                UI.Label {
                    text = holderText, fontSize = 11,
                    fontColor = holder and Skin.color("text") or Skin.color("textWarn"),
                    width = 110, flexShrink = 0,
                },
                UI.Button {
                    text = "任命", width = 60, height = touch, fontSize = 12,
                    onClick = appoint,
                },
                UI.Button {
                    text = "罢免", width = 60, height = touch, fontSize = 12,
                    onClick = function()
                        if not holder then
                            say(w, "该职空缺，无需罢免", true)
                            return
                        end
                        Commandery.clearHolder(gs, f.id, w.rankId, gi)
                        say(w, string.format("已罢免 %s 的%s", tostring(holder.name), rank.name))
                        M.refreshWidget(w, gs, true)
                    end,
                },
            },
        })

        -- 展开选人区（点了「任命」才出现）
        if w.pendingGroup == gi then
            local list = candidates(gs, f.id, rank.attr)
            local opts = {}
            for i = 1, math.min(#list, 10) do
                local c = list[i]
                opts[#opts + 1] = {
                    id = tostring(c.id),
                    label = string.format("%s（%s %d，忠 %d）",
                        tostring(c.name),
                        rank.attr == "intrigue" and "谋" or "管",
                        math.floor(c[rank.attr] or 0),
                        math.floor(c.loyalty or 50)),
                }
            end
            if #opts == 0 then
                w.body:AddChild(label("  没有可选的本国成年人"))
            else
                w.body:AddChild(UI.Panel {
                    width = "100%", paddingLeft = 24, paddingBottom = 6,
                    children = {
                        UI.Dropdown {
                            id = "cmdPick_" .. gi, width = "100%", height = HUD.touchSize(44),
                            itemHeight = HUD.touchSize(44), maxVisibleItems = 6,
                            options = opts, placeholder = "选择任命对象",
                            onChange = function(_, id)
                                local actorId = tonumber(id)
                                if not actorId then return end
                                Commandery.setHolder(gs, f.id, w.rankId, gi, actorId)
                                local Context = require("core.PlayerContext")
                                local picked = Context.find(gs, actorId)
                                -- 2026-10-22 人物移动：郡守/刺史赴任 → 搬到辖区首省
                                if picked and pids and pids[1] then
                                    Context.relocate(gs, picked, pids[1])
                                end
                                say(w, string.format("已任命 %s 为%s（赴 %s 上任）",
                                    tostring(picked and picked.name or actorId), rank.name,
                                    provinceNames(gs, { pids[1] })))
                                w.pendingGroup = nil
                                M.refreshWidget(w, gs, true)
                            end,
                        },
                    },
                })
            end
        end
    end
end

--- 刷新（对外入口：面板可见时由 GameUI.update 调）
---@param w CommanderyPanelWidgets
---@param gs table
---@param force boolean|nil
function M.refreshWidget(w, gs, force)
    if not w or not w.panel:IsVisible() then return end
    local now = os.clock()
    if not force and (now - (w.lastRefresh or 0)) < 0.5 then return end
    w.lastRefresh = now

    local f = playerFaction(gs)
    if not f then return end
    local g = Commandery.grouping(gs, f.id)
    local cmdN = #(g.commanderies or {})
    local prefN = #(g.prefectures or {})
    w.summary:SetText(string.format(
        "本国 %s：共 %d 郡、%d 州（郡 = 3 省，州 = 3 郡）",
        tostring(f.name), cmdN, prefN))

    -- 高亮当前页签（Button 没有 SetVariant，直接改 props.variant）
    for rid, btn in pairs(w.rankButtons) do
        local want = (rid == w.rankId) and "primary" or "secondary"
        if btn.props.variant ~= want then
            btn.props.variant = want
        end
    end
    rebuild(w, gs)
end

--- 创建面板
---@param ctx table { refs, GameUI }
---@return Panel
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local summary = label("", "commanderySummary")
    local feedback = label("", "commanderyFeedback")

    -- ⚠️ w 必须**先声明**再创建按钮：页签按钮的 onClick 闭包要读 w.rankId
    ---@type CommanderyPanelWidgets
    local w = { rankId = "junshou", pendingGroup = nil, lastRefresh = 0, rankButtons = {} }

    local rankButtons = {}
    local rankRow = UI.Panel { flexDirection = "row", gap = 8, width = "100%" }
    for _, rid in ipairs({ "junshou", "cishi" }) do
        local r = Ranks.get(rid)
        local btn = UI.Button {
            text = r.name, width = 100, height = HUD.touchSize(40), fontSize = 13,
            onClick = function()
                w.rankId = rid
                w.pendingGroup = nil
                M.refreshWidget(w, refs.gameState, true)
            end,
        }
        rankButtons[rid] = btn
        rankRow:AddChild(btn)
    end

    local body = UI.Panel { width = "100%", gap = 6 }
    -- ⚠️ 2026-10-22：ScrollView 从 flexGrow=1 改成 maxHeight。
    --   面板高度改成自适应后，flexGrow=1 会让列表区域塌成 0；maxHeight 才能"内容少自然撑开、内容多才滚动"。
    local scroll = UI.ScrollView { width = "100%", maxHeight = 420,
        scrollY = true, scrollX = false, children = { body } }

    local box = UI.Panel {
        id = "commanderyPanelBox", width = "96%", maxWidth = 720, maxHeight = "88%",
        padding = 12, gap = 8,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 8,
        pointerEvents = "auto", onClick = function() end,
    }
    local panel = UI.Panel {
        id = "commanderyPanel", position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto",
        justifyContent = "center", alignItems = "center",
        children = { box },
        onClick = function() gameUI.hideCommanderyPanel() end,
    }

    -- ⚠️ 2026-10-22 修布局（用户截图：右上角"关闭"被裁掉只露半个圆角）：
    --   title 用了 label() 的 width="100%"，在 row 里会把关闭按钮挤出去。
    --   这里改成 flexGrow=1 + flexShrink=1（占剩余空间，不抢满宽）。
    box:AddChild(UI.Panel {
        flexDirection = "row", alignItems = "center", justifyContent = "space-between",
        width = "100%", gap = 8,
        children = {
            UI.Label {
                text = "地方官 · 郡守与刺史", fontSize = 12,
                fontColor = Skin.color("text"), flexGrow = 1, flexShrink = 1,
                whiteSpace = "normal",
            },
            UI.Button {
                text = "关闭", width = 70, height = HUD.touchSize(40), fontSize = 13,
                flexShrink = 0,
                onClick = function() gameUI.hideCommanderyPanel() end,
            },
        },
    })
    box:AddChild(UI.Divider { color = Skin.color("panelBorder"), thickness = 1 })
    box:AddChild(summary)
    box:AddChild(rankRow)
    box:AddChild(feedback)
    box:AddChild(scroll)

    -- 补齐 w 的其余字段（w 本身已在前面声明，供按钮闭包引用）
    w.panel = panel
    w.box = box
    w.body = body
    w.scroll = scroll
    w.summary = summary
    w.feedback = feedback
    w.rankButtons = rankButtons
    refs.commanderyWidgets, refs.commanderyPanel = w, panel
    -- ⚠️ 2026-10-24 修：原先漏了这句 → 面板创建后**默认可见**，
    --   一进游戏就糊在屏幕中间（侠客开局截图时发现）。
    panel:Hide()
    return panel
end

--- 打开面板
---@param refs table
function M.show(refs)
    local w = refs.commanderyWidgets
    if not w then return end
    w.panel:Show()
    w.pendingGroup = nil
    M.refreshWidget(w, refs.gameState, true)
end

--- 关闭面板
---@param refs table
function M.hide(refs)
    local w = refs.commanderyWidgets
    if w then w.panel:Hide() end
end

--- 是否可见
---@param refs table
---@return boolean
function M.isVisible(refs)
    local w = refs.commanderyWidgets
    return w and w.panel:IsVisible() or false
end

return M
