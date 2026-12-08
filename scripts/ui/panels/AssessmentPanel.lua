-- ============================================================================
-- AssessmentPanel.lua — 考课面板（2026-10-20，考课制 · 批 5b）
--
-- 两块内容：
--   ① 全国县令考课记录（上一轮结果：升/降/黜/致仕 + 原因）
--   ② 玩家自己当县令时的「税收处置」操作（上缴定额 / 私吞 / 打赏上级）
--
-- 拆分模式：注入 ctx（UI/GameUI/refs），**不 require 上层 GameUI**（防循环依赖）。
-- 见 ui/panels/NoticePanel.lua 头部说明。
-- ============================================================================

local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Context = require("core.PlayerContext")
local Assess = require("systems/AssessmentSystem")
local Finance = require("systems.LocalFinance")
local Tax = require("systems/TaxDisposal")
local Order = require("systems/ProvinceOrderSystem")
local M = {}

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

local VERDICT_TEXT = {
    promote = "优等", demote = "劣等", greed = "贪墨", cruel = "酷吏", retire = "致仕",
}

---@param ctx table
---@return Widget
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local touch = HUD.touchSize(44)

    local title = label("考课", "assessmentTitle")
    local hint = label("", "assessmentHint")
    local feedback = label("", "assessmentFeedback")

    -- 玩家当县令时的操作区
    local selfTitle = label("我的辖区", "assessmentSelfTitle")
    local selfInfo = label("", "assessmentSelfInfo")
    local upBtn = UI.Button { id = "assessmentUpBtn", text = "上缴定额", width = "32%", height = touch,
        backgroundColor = Skin.color("panelBgSoft"), borderColor = Skin.color("panelBorder"),
        onClick = function() end }
    local sipBtn = UI.Button { id = "assessmentSipBtn", text = "私吞", width = "32%", height = touch,
        backgroundColor = Skin.color("panelBgSoft"), borderColor = Skin.color("panelBorder"),
        onClick = function() end }
    local giftBtn = UI.Button { id = "assessmentGiftBtn", text = "打赏上级", width = "32%", height = touch,
        backgroundColor = Skin.color("panelBgSoft"), borderColor = Skin.color("panelBorder"),
        onClick = function() end }
    local selfRow = UI.Panel { width = "100%", flexDirection = "row", gap = 8,
        justifyContent = "space-between", children = { upBtn, sipBtn, giftBtn } }

    -- 全国考课记录
    local listTitle = label("各地考课（上一轮）", "assessmentListTitle")
    local body = UI.Panel { width = "100%", gap = 6 }
    local scroll = UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0, flexShrink = 1,
        scrollY = true, scrollX = false, children = { body } }

    local closeBtn = UI.Button { id = "assessmentCloseBtn", text = "关闭", width = "30%", height = touch,
        backgroundColor = Skin.color("panelBgSoft"), borderColor = Skin.color("panelBorder"),
        onClick = function() gameUI.hideAssessmentPanel() end }

    local box = UI.Panel { id = "assessmentPanelBox", width = "92%", height = "88%", padding = 14, gap = 10,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1, borderColor = Skin.color("panelBorder"),
        borderRadius = 8, pointerEvents = "auto", onClick = function() end,
        children = {
            title, hint, UI.Divider { color = Skin.color("panelBorder"), thickness = 1 },
            selfTitle, selfInfo, selfRow, feedback,
            UI.Divider { color = Skin.color("panelBorder"), thickness = 1 },
            listTitle, scroll, closeBtn,
        } }

    local panel = UI.Panel { id = "assessmentPanel", position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto", justifyContent = "center", alignItems = "center",
        children = { box }, onClick = function() gameUI.hideAssessmentPanel() end }

    ---@type table
    local w = { panel = panel, box = box, body = body, scroll = scroll, title = title, hint = hint,
        selfTitle = selfTitle, selfInfo = selfInfo, feedback = feedback, listTitle = listTitle,
        upBtn = upBtn, sipBtn = sipBtn, giftBtn = giftBtn, rows = {} }
    refs.assessmentWidgets, refs.assessmentPanel = w, panel
    -- ⚠️ 必须默认隐藏：面板是满屏遮罩，不隐藏则**开局就糊在屏幕上**
    --   （2026-10-20 用户截图反馈"为什么开局就有"）。
    panel:Hide()

    --- 玩家自己的县令辖区（没有则 nil）
    ---@return number|nil
    local function myProvince()
        local gs = refs.gameState
        if not gs or not gs.playerCharacterId then return nil end
        for _, ap in pairs(gs.localFinanceState and gs.localFinanceState.appointments or {}) do
            if ap.active ~= false and ap.actorId == gs.playerCharacterId then return ap.provinceId end
        end
        return nil
    end

    --- 反馈
    ---@param text string
    ---@param bad boolean|nil
    local function say(text, bad)
        w.feedback.props.text = tostring(text)
        w.feedback.props.fontColor = bad and { 235, 120, 110, 255 } or Skin.color("text")
    end

    -- ① 上缴定额：从私库拿出钱上缴国库，并记入本期定额实缴
    upBtn.props.onClick = function()
        local gs = refs.gameState
        local pid = myProvince()
        if not gs or not pid then return say("你不是任何辖区的县令", true) end
        local p = gs.provinces[pid]
        local who = Context.find(gs, gs.playerCharacterId)
        if not who or not who.personal then return say("人物不存在", true) end
        -- 默认上缴「缺口」与私库的较小值
        local Quota = require("systems.QuotaSystem")
        local gap = math.max(0, (p.quotaTarget or 0) - (p.quotaPaid or 0))
        local amt = math.min(gap, who.personal.gold or 0)
        if amt <= 0 then
            if gap <= 0 then return say("本期定额已完成", true) end
            return say("私库不足，无法上缴", true)
        end
        who.personal.gold = who.personal.gold - amt
        local f = gs.factions[who.factionId]
        if f then f.gold = (f.gold or 0) + amt end
        Quota.pay(gs, pid, amt)
        p.taxSiphon = 0
        say(string.format("已上缴 %.1f 金入国库（%s）", amt, Quota.progressText(gs, pid)))
        M.refresh(refs, gs, true)
    end

    -- ② 私吞：把本应上缴的部分留给自己（把本月私吞额记入累计，钱已在私库）
    sipBtn.props.onClick = function()
        local gs = refs.gameState
        local pid = myProvince()
        if not gs or not pid then return say("你不是任何辖区的县令", true) end
        local p = gs.provinces[pid]
        local who = Context.find(gs, gs.playerCharacterId)
        if not who then return say("人物不存在", true) end
        -- 手动私吞：按性格私吞率一次性截留本月基础税
        local season = require("core.TimeSystem").getSeason and require("core.TimeSystem").getSeason() or "春"
        local baseGold = require("systems.EconomySystem").getProvinceIncome(p, season, nil)
        local amt = Tax.siphonAmount(gs, pid, baseGold)
        if amt <= 0 then return say("本月无可私吞（性格清廉或产出为零）", true) end
        who.personal = who.personal or {}
        who.personal.gold = (who.personal.gold or 0) + amt
        p.taxSiphon = (p.taxSiphon or 0) + amt
        p.taxSiphonTotal = (p.taxSiphonTotal or 0) + amt
        say(string.format("已私吞 %.1f 金（民心不受影响；考课可能被查出）", amt))
        M.refresh(refs, gs, true)
    end

    -- ③ 打赏上级：花钱买好（降暴露风险 + 抬忠诚；代价是私库钱）
    giftBtn.props.onClick = function()
        local gs = refs.gameState
        local pid = myProvince()
        if not gs or not pid then return say("你不是任何辖区的县令", true) end
        local who = Context.find(gs, gs.playerCharacterId)
        if not who or not who.personal then return say("人物不存在", true) end
        local amount = math.min(20, who.personal.gold or 0)
        if amount < 1 then return say("私库不足 1 金，无法打赏", true) end
        who.personal.gold = who.personal.gold - amount
        -- 打赏的对象是本国国政代理：抬其忠诚观感（用忠诚字段模拟"关系"）
        local ruler = Context.actualGovernor(gs, who.factionId)
        if ruler then ruler.loyalty = math.min(100, (ruler.loyalty or 50) + 2) end
        -- 打赏降低被查风险（本省巡查标记清掉）
        local p = gs.provinces[pid]
        p.inspected = false
        say(string.format("已打赏上级 %.1f 金，风头暂时压下去了", amount))
        M.refresh(refs, gs, true)
    end

    return panel
end

--- 刷新面板内容
---@param refs table
---@param gs table|nil
---@param force boolean|nil
function M.refresh(refs, gs, force)
    local w = refs.assessmentWidgets
    if not w or not w.panel then return end
    if not force and not w.panel:IsVisible() then return end
    if not gs then return end

    local s = Assess.ensure(gs)

    -- 玩家自己的辖区
    ---@type number|nil
    local myPid = nil
    if gs.playerCharacterId then
        for _, ap in pairs(gs.localFinanceState and gs.localFinanceState.appointments or {}) do
            if ap.active ~= false and ap.actorId == gs.playerCharacterId then myPid = ap.provinceId break end
        end
    end
    if myPid then
        local p = gs.provinces[myPid]
        local who = Context.find(gs, gs.playerCharacterId)
        w.selfTitle.props.text = string.format("我的辖区：%s（县令）", tostring(p and p.name or myPid))
        w.selfInfo.props.text = string.format(
            "%s｜本月已私吞 %.1f｜累计私吞 %.1f｜民心 %.0f｜驻军 %d｜私库 %.1f",
            require("systems.QuotaSystem").progressText(gs, myPid),
            Tax.siphonOf(gs, myPid), p and (p.taxSiphonTotal or 0) or 0,
            Order.getMood(gs, myPid), math.floor((p and p.garrison or 0)),
            who and who.personal and (who.personal.gold or 0) or 0)
        w.upBtn:Show(); w.sipBtn:Show(); w.giftBtn:Show()
    else
        w.selfTitle.props.text = "我的辖区：无"
        w.selfInfo.props.text = "（你不是任何辖区的县令；下方可查看本国各地考课）"
        w.upBtn:Hide(); w.sipBtn:Hide(); w.giftBtn:Hide()
    end

    -- 全国考课记录
    local n = 0
    for _ in pairs(s.records or {}) do n = n + 1 end
    if (require("config.GameConfig").Assessment or {}).RATING_ENABLED == false then
        w.hint.props.text = "考课评分已停用（定额与上缴照常）"
    else
        w.hint.props.text = string.format("考课周期：两年一考｜最近一次：%s｜共 %d 条记录",
            s.lastYear and (tostring(s.lastYear) .. " 年") or "尚未考课", n)
    end

    for _, row in ipairs(w.rows) do row:Hide() end

    -- ⚠️ 2026-10-22 记录分类（用户："考课面板把中央和地方记录混在一起，显示原始 key"）：
    --   s.records 的 key 有三种形态：
    --     数字（省 id）           → 县令考课
    --     "mid:<rank>:<groupIdx>" → 郡守/刺史考课
    --     "court:<postId>"        → 朝官考课
    --   原来一律当省 id 查 → 显示 "mid:junshou:3：..." 这种原始 key。
    --   现在分组显示，标题用记录里自带的 name（考课时已写入）。
    local buckets = {
        { title = "县令",   keys = {} },
        { title = "郡守刺史", keys = {} },
        { title = "朝官",   keys = {} },
    }
    local Ranks = require("data.Ranks")
    local CS = require("systems.CharacterSystem")

    for key in pairs(s.records or {}) do
        ---@type integer
        local kind = 1
        if type(key) == "string" then
            if key:sub(1, 4) == "mid:" then
                kind = 2
            elseif key:sub(1, 6) == "court:" then
                kind = 3
            end
        end
        buckets[kind].keys[#buckets[kind].keys + 1] = key
    end
    for _, b in ipairs(buckets) do table.sort(b.keys, function(x, y)
        return tostring(x) < tostring(y)
    end) end

    local idx = 0
    local function ensureRow(text)
        idx = idx + 1
        local row = w.rows[idx]
        if not row then
            row = label("", nil)
            w.rows[idx] = row
            w.body:AddChild(row)
        end
        row.props.text = text
        row:Show()
    end

    for bi, b in ipairs(buckets) do
        if #b.keys == 0 then
            -- 空分组不显示（避免三个空标题占屏）
        else
            ensureRow("◆ " .. b.title)
            for _, key in ipairs(b.keys) do
                ---@type table
                local r = s.records[key]
                local name = tostring(r.name or "?")
                local subject
                if bi == 1 then
                    local p = gs.provinces[key]
                    subject = tostring(p and p.name or key)
                elseif bi == 2 then
                    -- "mid:junshou:3" → 抬头的"郡守 3" / "刺史 1"
                    local rankId, gi = tostring(key):match("^mid:([^:]+):(.+)$")
                    local rank = rankId and Ranks.get(rankId)
                    subject = string.format("%s %s", rank and rank.name or "地方官", tostring(gi or "?"))
                else
                    -- "court:hubu" → 官职名
                    local postId = tostring(key):match("^court:(.+)$")
                    local postName = postId
                    for _, p in ipairs(CS.POSTS or {}) do
                        if p.id == postId then postName = p.name end
                    end
                    subject = tostring(postName or postId)
                end
                ensureRow(string.format("    %s：%s（%s）— %s",
                    subject, name,
                    VERDICT_TEXT[r.verdict] or tostring(r.verdict), tostring(r.reason or "")))
            end
        end
    end

    if idx == 0 then
        ensureRow("（还没有考课记录；两年一考，届时自动结算）")
    end
end

---@param refs table
---@param gs table|nil
function M.show(refs, gs)
    local w = refs.assessmentWidgets
    if not w then return end
    w.feedback.props.text = ""
    w.panel:Show()
    M.refresh(refs, gs or refs.gameState, true)
end

---@param refs table
function M.hide(refs)
    local w = refs.assessmentWidgets
    if w then w.panel:Hide() end
end

return M
