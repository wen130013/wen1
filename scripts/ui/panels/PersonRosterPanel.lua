-- ============================================================================
-- PersonRosterPanel.lua — 人物总览（2026-10-23）
--
-- 为什么要有这个面板：
--   现有入口是**按职位组织**的 —— 中央官在朝廷面板、县令在地方财政、
--   郡守刺史在另一个面板、驻军统帅在朝廷"将军"页。
--   玩家想"找某个人"必须先知道他是哪个职位/哪个省，绕一大圈。
--   本面板反过来：**先给所有人，你自己挑**。
--
-- 内容：
--   本国全部在世人物（含后宫），一行一个，带身份/所在地/最强属性/忠诚。
--   顶部一排排序按钮：身份 · 外交 · 军事 · 管理 · 谋略 · 学识 · 综合 · 忠诚。
--   点同一按钮第二次 = 反向。
--
-- 边界：
--   * 只显示本国人物（用户 2026-10-23 拍板），不显示他国游方士人
--   * 不显示亡故人物
--   * 不新增玩法、不改存档、不改任何现有面板逻辑
--   * 点一行 → 打开现有的朝廷人物详情（复用 CourtPanel 的 openCharDetail）
--
-- 拆分模式：注入 ctx（UI/GameUI/refs），**不 require 上层 GameUI**（防循环依赖）。
-- 见 ui/panels/NoticePanel.lua 头部说明。
-- ============================================================================

local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Context = require("core.PlayerContext")
local CharacterSystem = require("systems.CharacterSystem")
local M = {}

-- ---------------------------------------------------------------------------
-- 身份分类（纯函数，可单独测试）
-- ---------------------------------------------------------------------------

--- 身份优先级（数字越小越靠前）
M.RANK_ORDER = {
    ruler = 1, central = 2, junshou = 3, cishi = 4,
    county = 5, commander = 6, househead = 7, consort = 8, idle = 9,
}

--- 身份显示名
M.RANK_LABEL = {
    ruler = "国君", central = "中央官", junshou = "郡守", cishi = "刺史",
    county = "县令", commander = "统帅", househead = "族长", consort = "后宫", idle = "在野",
}

--- 把可能来自 JSON 的 id（数字 "2.0" / 字符串 "2" / 数字 2）统一成整数
---   ⚠️ 存档里的数字键可能变成 "2.0"，不归一化会和人物的数字 id 对不上。
---@param v any
---@return number|nil
local function toId(v)
    local n = tonumber(v)
    if not n or n ~= n or n <= 0 then return nil end
    return math.floor(n)
end

--- 建反向索引：actorId → 该人担任的地方职/军职
---   一次性建好，避免对每个人做全表扫描（人物多时会很慢）。
---@param gs table
---@param factionId number
---@return table maps { county=table, commander=table, rank=table, houseHead=table }
function M.buildMaps(gs, factionId)
    local maps = { county = {}, commander = {}, rank = {}, houseHead = {} }
    factionId = toId(factionId)

    -- 县令：localFinanceState.appointments[key(pid)] = { actorId, provinceId, active }
    for _, ap in pairs(gs.localFinanceState and gs.localFinanceState.appointments or {}) do
        if ap.active ~= false and ap.actorId and toId(ap.factionId) == factionId then
            local id = toId(ap.actorId)
            if id and maps.county[id] == nil then maps.county[id] = toId(ap.provinceId) end
        end
    end

    -- 郡守/刺史：commanderyState.appointments[factionId][rankId][groupIdx] = actorId
    -- ⚠️ commanderyState.appointments 的键可能是数字（存档恢复后），也可能是 "2.0"
    local cmdAppts = gs.commanderyState and gs.commanderyState.appointments
    local byFaction = nil
    if cmdAppts then
        byFaction = cmdAppts[factionId]
        if not byFaction then
            for k, v in pairs(cmdAppts) do
                if toId(k) == factionId then byFaction = v; break end
            end
        end
    end
    if byFaction then
        for rankId, byGroup in pairs(byFaction) do
            for _, actorId in pairs(byGroup) do
                local id = toId(actorId)
                if id then
                    -- 郡守优先于刺史（同一人兼任两者时按更高的算）
                    local cur = maps.rank[id]
                    if cur == nil or (rankId == "junshou" and cur ~= "junshou") then
                        maps.rank[id] = rankId
                    end
                end
            end
        end
    end

    -- 驻军统帅：faction.provinceCommanders[pid] = charId
    local f = gs.factions and gs.factions[factionId]
    for pid, cid in pairs(f and f.provinceCommanders or {}) do
        local id = toId(cid)
        if id and maps.commander[id] == nil then maps.commander[id] = toId(pid) end
    end

    -- 家族族长：familyState.houses[hid].headId
    --   ⚠️ 2026-10-23 实测：FamilySystem 会给**每个没有父母的人**建一个新家族并把自己设为族长
    --   （清单里已记为「家族是否该默认创建」）。若照单全收，所有人都会被标成「族长」，
    --   这个身份就失去区分度。→ 只有**该家族另有在世成员**时才算真族长。
    local houseMembers = {}
    for _, c in ipairs((gs.factions and gs.factions[factionId] or {}).characters or {}) do
        if c.alive ~= false and c.houseId then
            houseMembers[c.houseId] = (houseMembers[c.houseId] or 0) + 1
        end
    end
    for hid, house in pairs(gs.familyState and gs.familyState.houses or {}) do
        local id = house.headId and toId(house.headId) or nil
        -- 族长本人在册 → 成员数至少 1；>1 说明族中还有别人，才是有意义的族长身份
        if id and (houseMembers[hid] or 0) > 1 then maps.houseHead[id] = house end
    end

    return maps
end

--- 判断某人的**主身份**（一人多职时取优先级最高的那个）
---@param gs table
---@param c table
---@param maps table M.buildMaps 的返回
---@param isConsort boolean
---@return string key, table|nil detail
function M.identityOf(gs, c, maps, isConsort)
    local id = toId(c.id)
    if c.isRuler then return "ruler", nil end

    -- 中央官：posts 里有任一中央职位，取其中层级最高的
    if c.posts then
        local bestPost = nil
        for _, def in ipairs(CharacterSystem.POSTS) do
            if c.posts[def.id] then
                if not bestPost
                    or (def.tier or 0) > (bestPost.tier or 0)
                    or ((def.tier or 0) == (bestPost.tier or 0) and (def.order or 0) > (bestPost.order or 0)) then
                    bestPost = def
                end
            end
        end
        if bestPost then return "central", bestPost end
    end

    local rankId = id and maps.rank[id] or nil
    if rankId == "junshou" then return "junshou", nil end
    if rankId == "cishi" then return "cishi", nil end

    if id and maps.county[id] then return "county", nil end
    if id and maps.commander[id] then return "commander", nil end
    if id and maps.houseHead[id] then return "househead", maps.houseHead[id] end
    if isConsort then return "consort", nil end
    return "idle", nil
end

--- 五维总和
---@param c table
---@return number
function M.totalAttr(c)
    local sum = 0
    for _, a in ipairs(CharacterSystem.ATTRS) do
        sum = sum + (c[a.id] or 0)
    end
    return sum
end

--- 最强的一维（名字 + 数值）
---@param c table
---@return string name, number value
function M.bestAttr(c)
    local bestName, bestVal = "—", -1
    for _, a in ipairs(CharacterSystem.ATTRS) do
        local v = c[a.id] or 0
        if v > bestVal then bestName, bestVal = a.name, v end
    end
    return bestName, bestVal
end

--- 收集本国在世人物（含后宫），按 id 去重
---@param gs table
---@param factionId number
---@return table[] entries { char, identity, detail, location, isConsort }
function M.collect(gs, factionId)
    local maps = M.buildMaps(gs, factionId)
    local out, seen = {}, {}

    local function push(c, isConsort)
        if not c or seen[c.id] then return end
        if c.alive == false then return end
        seen[c.id] = true
        local key, detail = M.identityOf(gs, c, maps, isConsort)
        out[#out + 1] = {
            char = c,
            identity = key,
            detail = detail,
            location = Context.locationNameOf(gs, c),
            isConsort = isConsort,
        }
    end

    for _, c in ipairs(CharacterSystem.listOf(gs, factionId) or {}) do push(c, false) end
    -- ⚠️ 直接读 f.consorts，**不要**调 consortsOf（那个在空表时会自动生成后宫）
    local f = gs.factions and gs.factions[factionId]
    for _, c in ipairs(f and f.consorts or {}) do push(c, true) end

    return out
end

--- 比较两个 entry 的"基础顺序"：返回 -1 / 0 / 1
---   ⚠️ 必须是**真正的三值比较**，不能只返回布尔。
---   原因：反向若写成 `not r`，两个相等元素会同时满足 a<b 与 b<a →
---   table.sort 报 "invalid order function for sorting"（本文件 2026-10-23 实测踩到）。
---@param a table
---@param b table
---@param mode string
---@return integer -1|0|1
function M.compare(a, b, mode)
    local ca, cb = a.char or {}, b.char or {}

    if mode == "identity" then
        local ra = M.RANK_ORDER[a.identity] or 99
        local rb = M.RANK_ORDER[b.identity] or 99
        if ra ~= rb then
            return ra < rb and -1 or 1
        end
        -- 同是中央官：层级高的在前（tier 大 → 前；同 tier 比 order）
        if a.identity == "central" and b.identity == "central"
            and a.detail and b.detail then
            local ta, tb = a.detail.tier or 0, b.detail.tier or 0
            if ta ~= tb then return ta > tb and -1 or 1 end
            local oa, ob = a.detail.order or 0, b.detail.order or 0
            if oa ~= ob then return oa > ob and -1 or 1 end
        end
        -- 同一身份内：忠诚低的排前面（最该处理的人先出现）
        local la, lb = ca.loyalty or 50, cb.loyalty or 50
        if la ~= lb then return la < lb and -1 or 1 end
    elseif mode == "loyalty" then
        local la, lb = ca.loyalty or 50, cb.loyalty or 50
        if la ~= lb then return la > lb and -1 or 1 end
    else
        local va, vb
        if mode == "total" then
            va, vb = M.totalAttr(ca), M.totalAttr(cb)
        else
            va, vb = ca[mode] or 0, cb[mode] or 0
        end
        if va ~= vb then return va > vb and -1 or 1 end
    end

    -- 平局：按 id 升序，保证顺序确定
    local ia, ib = ca.id or 0, cb.id or 0
    if ia ~= ib then return ia < ib and -1 or 1 end
    return 0
end

--- 排序（不修改传入的表）
---@param entries table[]
---@param mode string "identity"|"diplomacy"|"military"|"management"|"intrigue"|"learning"|"total"|"loyalty"
---@param reverse boolean 反向
---@return table[]
function M.sortEntries(entries, mode, reverse)
    local sorted = {}
    for i = 1, #entries do sorted[i] = entries[i] end
    table.sort(sorted, function(a, b)
        local c = M.compare(a, b, mode)
        if reverse then return c > 0 end
        return c < 0
    end)
    return sorted
end

-- ---------------------------------------------------------------------------
-- 面板
-- ---------------------------------------------------------------------------

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

local ATTR_IDS = { "diplomacy", "military", "management", "intrigue", "learning" }

--- 忠诚配色（与 CourtPanel 现有口径一致）
---@param loy number
---@return RGBAColor color
local function loyaltyColor(loy)
    if loy >= 60 then
        ---@type RGBAColor
        local c = { 150, 220, 150, 255 }
        return c
    end
    if loy >= 30 then
        ---@type RGBAColor
        local c = { 230, 210, 130, 255 }
        return c
    end
    ---@type RGBAColor
    local c = { 235, 130, 120, 255 }
    return c
end

---@param ctx table
---@return Widget
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local touch = HUD.touchSize(40)

    local title = label("人物总览", "personRosterTitle")
    title.props.fontSize = 16
    title.props.fontColor = Skin.color("gold")
    local hint = label("", "personRosterHint")

    -- 排序按钮：点击切换，再点一次反向
    local sortBtn = {}
    local sortRow = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 6 }
    local modes = {
        { key = "identity", text = "身份" },
        { key = "diplomacy", text = "外交" },
        { key = "military", text = "军事" },
        { key = "management", text = "管理" },
        { key = "intrigue", text = "谋略" },
        { key = "learning", text = "学识" },
        { key = "total", text = "综合" },
        { key = "loyalty", text = "忠诚" },
    }
    for _, m in ipairs(modes) do
        local b = UI.Button {
            id = "personRosterSort_" .. m.key, text = m.text,
            height = touch, paddingHorizontal = 10,
            backgroundColor = Skin.color("panelBgSoft"), borderWidth = 1,
            borderColor = Skin.color("panelBorder"),
            fontSize = 12, fontColor = Skin.color("text"),
            onClick = function() end,
        }
        sortBtn[m.key] = { btn = b, base = m.text }
        sortRow:AddChild(b)
    end

    local body = UI.Panel { width = "100%", gap = 4 }
    local scroll = UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0, flexShrink = 1,
        scrollY = true, scrollX = false, children = { body } }

    local closeBtn = UI.Button { id = "personRosterCloseBtn", text = "关闭", width = "30%", height = touch,
        backgroundColor = Skin.color("panelBgSoft"), borderColor = Skin.color("panelBorder"),
        onClick = function() gameUI.hidePersonRoster() end }

    local box = UI.Panel {
        id = "personRosterBox", width = "94%", height = "90%", padding = 14, gap = 10,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 8,
        pointerEvents = "auto", onClick = function() end,
        children = {
            title, hint,
            UI.Divider { color = Skin.color("panelBorder"), thickness = 1 },
            sortRow,
            scroll,
            closeBtn,
        },
    }

    local panel = UI.Panel {
        id = "personRosterPanel", position = "absolute",
        top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto",
        justifyContent = "center", alignItems = "center",
        children = { box },
        onClick = function() gameUI.hidePersonRoster() end,
    }
    -- ⚠️ 必须默认隐藏：满屏遮罩不隐藏会糊在开局画面上（AssessmentPanel 踩过同样的坑）
    panel:Hide()

    ---@type table
    local w = { panel = panel, box = box, body = body, hint = hint,
        sortBtn = sortBtn, mode = "identity", reverse = false, count = 0 }
    refs.personRosterWidgets, refs.personRosterPanel = w, panel

    --- 重建列表
    ---@param gs table
    local function rebuild(gs)
        body:ClearChildren()
        if not gs then w.hint:SetText("未开局"); return end
        local fid = gs.playerFactionId
        if not fid then w.hint:SetText("旁观模式：没有本国人物可列"); return end

        local entries = M.collect(gs, fid)
        entries = M.sortEntries(entries, w.mode, w.reverse)
        w.count = #entries

        local arrow = w.reverse and " ▼" or " ▲"
        for key, s in pairs(sortBtn) do
            local active = (key == w.mode)
            s.btn:SetText(s.base .. (active and arrow or ""))
            s.btn:SetStyle({ borderColor = active and Skin.color("gold") or Skin.color("panelBorder") })
        end

        local f = gs.factions and gs.factions[fid]
        w.hint:SetText(string.format("%s · 共 %d 人（只含在世本国人物）",
            tostring(f and f.name or "本国"), #entries))

        if #entries == 0 then
            body:AddChild(label("没有可显示的人物"))
            return
        end

        for _, e in ipairs(entries) do
            local c = e.char
            local identityText = M.RANK_LABEL[e.identity] or "其他"
            if e.identity == "central" and e.detail then
                identityText = tostring(e.detail.name)
            end

            local bestName, bestVal = M.bestAttr(c)
            local loy = c.loyalty or 50

            body:AddChild(UI.Button {
                id = "personRosterRow_" .. tostring(c.id),
                width = "100%", height = touch, paddingHorizontal = 8,
                backgroundColor = Skin.color("rowBg"),
                hoverBackgroundColor = Skin.color("rowHover"),
                borderRadius = 4, borderWidth = 1,
                borderColor = Skin.color("divider"),
                flexDirection = "row", alignItems = "center", gap = 8,
                onClick = function() gameUI.openCharDetail(gs, c) end,
                children = {
                    UI.Label { text = identityText, width = 62, fontSize = 12,
                        fontColor = Skin.color("gold"), maxLines = 1 },
                    UI.Label { text = tostring(c.name or "?"), flexGrow = 1, flexBasis = 0,
                        fontSize = 13, fontColor = Skin.color("text"), maxLines = 1 },
                    UI.Label { text = tostring(e.location or "—"), width = 76, fontSize = 11,
                        fontColor = Skin.color("textDim"), maxLines = 1 },
                    UI.Label { text = string.format("%s %d", bestName, bestVal), width = 70,
                        fontSize = 11, fontColor = Skin.color("textDim"), maxLines = 1 },
                    UI.Label { text = string.format("忠 %d", loy), width = 52, fontSize = 12,
                        fontColor = loyaltyColor(loy), maxLines = 1 },
                },
            })
        end
    end

    for key, s in pairs(sortBtn) do
        s.btn.props.onClick = function()
            if w.mode == key then
                w.reverse = not w.reverse
            else
                w.mode, w.reverse = key, false
            end
            rebuild(refs.gameState)
        end
    end

    w.rebuild = rebuild
    return panel
end

--- 显示
---@param refs table
---@param gs table
function M.show(refs, gs)
    local w = refs.personRosterWidgets
    if not w then return end
    w.rebuild(gs)
    w.panel:Show()
end

--- 隐藏
---@param refs table
function M.hide(refs)
    local w = refs.personRosterWidgets
    if w then w.panel:Hide() end
end

return M
