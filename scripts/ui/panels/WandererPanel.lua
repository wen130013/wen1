-- ============================================================================
-- WandererPanel.lua — 侠客面板（2026-10-24，侠客批 2）
--
-- 玩家扮演侠客时的主界面。当前提供：
--   ① 个人状态：姓名 / 所在地 / 盘缠 / 五维
--   ② 游历：选一个省 → 逐省走过去（不是瞬移），途中显示进度
--   ③ 中止行程
--
-- 后续批次会往这里加：
--   批 3 接活（护送/授业/巡查赚钱）
--   批 4 投效某国当官
--   批 5 占据一省自立
--
-- 拆分模式：注入 ctx（refs/GameUI），不 require 上层 GameUI。
-- ============================================================================

local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Context = require("core.PlayerContext")
local Travel = require("systems.WandererTravel")
local Work = require("systems.WandererWork")
local Service = require("systems.WandererService")
local Found = require("systems.WandererFound")
local Host = require("systems.WandererHost")
local Trade = require("systems.WandererTrade")
local Raid = require("systems.WandererRaid")
local M = {}

---@class WandererPanelWidgets
---@field panel Panel
---@field body Panel
---@field box Panel
---@field scroll ScrollView
---@field info Label
---@field feedback Label
---@field lastRefresh number
---@field signature string|nil 上次渲染的内容签名（相同就不重建）
---@field _gameUI table|nil GameUI 主表（回调里要用 hideWandererPanel）
---@field raidConfirm table|nil 待确认人物与省份；不进入存档

---@param text string
---@param id string|nil
---@return Label
local function label(text, id)
    return UI.Label { id = id, text = text, width = "100%", fontSize = 12,
        fontColor = Skin.color("text"), whiteSpace = "normal", flexShrink = 0 }
end

---@param w WandererPanelWidgets
---@param text string
---@param warn boolean|nil
local function say(w, text, warn)
    w.feedback:SetText(text)
    w.feedback:SetFontColor(Skin.color(warn and "textWarn" or "gold") or { 232, 226, 210, 255 })
    print("[WandererPanel] " .. text)
end

--- 收集可去的省（有主/无主陆地省，按国名分组排序）
---@param gs table
---@param fromPid number
---@return table[] opts { id, label }
function M.destinations(gs, fromPid)
    local out = {}
    local seen = {}
    for pid, p in pairs(gs.provinces or {}) do
        if not p.isOcean and pid ~= fromPid and not seen[pid] then
            seen[pid] = true
            local owner = p.occupiedBy or p.ownerId
            local fname = owner and (gs.factions[owner] or {}).name or "无主"
            local pname = p.name or ("省" .. tostring(pid))
            out[#out + 1] = { id = pid, label = string.format("%s（%s）", pname, fname) }
        end
    end
    table.sort(out, function(a, b) return a.label < b.label end)
    return out
end

--- 重建面板内容
---@param w WandererPanelWidgets
---@param gs table
local function rebuild(w, gs, gameUI)
    w.body:ClearChildren()
    local me = Context.getPerson(gs)
    if not me or not me.isWanderer then
        w.info:SetText("当前不是侠客身份")
        return
    end

    Context.ensurePerson(gs, me)
    local where = Context.locationNameOf(gs, me)
    local gold = math.floor(me.personal.gold or 0)
    local prestige = math.floor(Service.getPrestige(me))
    w.info:SetText(string.format("%s · 所在地：%s · 盘缠：%d · 名声：%d",
        tostring(me.name), tostring(where), gold, prestige))

    -- ① 行程中：显示进度 + 中止
    if me.personal.travel then
        w.raidConfirm = nil
        local t = me.personal.travel
        local dest = gs.provinces[t.to]
        w.body:AddChild(UI.Panel {
            width = "100%", padding = 8, gap = 4, borderRadius = 4,
            backgroundColor = { 30, 44, 60, 230 },
            children = {
                UI.Label { text = "行程中", fontSize = 13,
                    fontColor = Skin.color("gold"), fontWeight = "bold" },
                UI.Label {
                    text = string.format("前往 %s · %s",
                        tostring(dest and dest.name or t.to),
                        Travel.progressText(me) or ""),
                    fontSize = 12, fontColor = Skin.color("text"), whiteSpace = "normal",
                },
                UI.Button {
                    id = "wandererCancelBtn", text = "中止行程", width = 110,
                    height = HUD.touchSize(40), fontSize = 12,
                    backgroundColor = { 92, 46, 46, 240 },
                    onClick = function()
                        Travel.cancel(gs, me)
                        say(w, "已中止行程")
                        rebuild(w, gs, w._gameUI)
                    end,
                },
            },
        })
        return
    end

    -- ② 未在行程中：选目的地
    local opts = M.destinations(gs, me.personal.provinceId)
    local items = {}
    for i = 1, math.min(#opts, 400) do
        items[#items + 1] = { id = tostring(opts[i].id), label = opts[i].label }
    end
    -- Dropdown 选项过多会很卡 → 只给前 400 个（大包 2457 省）
    w.body:AddChild(UI.Label {
        text = string.format("选择目的地（共 %d 处，下拉只列前 %d）", #opts, #items),
        fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
    })
    w.body:AddChild(UI.Dropdown {
        id = "wandererDestPick", width = "100%", height = HUD.touchSize(44),
        itemHeight = HUD.touchSize(44), maxVisibleItems = 8,
        options = items, placeholder = "选择要去的省",
        onChange = function(_, id)
            local pid = tonumber(id)
            if not pid then return end
            local ok, msg = Travel.startTravel(gs, me, pid)
            say(w, msg, not ok)
            if ok then rebuild(w, gs, w._gameUI) end
        end,
    })

    -- ② 手头的活（批 3）
    if me.personal.wanderJob then
        local job = me.personal.wanderJob
        local def = Work.JOBS[job.kind]
        w.body:AddChild(UI.Panel {
            width = "100%", padding = 8, gap = 4, borderRadius = 4,
            backgroundColor = { 34, 50, 40, 230 },
            children = {
                UI.Label { text = "营生中", fontSize = 13,
                    fontColor = Skin.color("gold"), fontWeight = "bold" },
                UI.Label { text = Work.progressText(me) or "",
                    fontSize = 12, fontColor = Skin.color("text") },
                UI.Label { text = (def and def.desc) or "",
                    fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal" },
                UI.Button {
                    id = "wandererJobCancel", text = "撂下这活", width = 110,
                    height = HUD.touchSize(40), fontSize = 12,
                    backgroundColor = { 92, 46, 46, 240 },
                    onClick = function()
                        Work.cancelJob(gs, me)
                        say(w, "已撂下活计")
                        rebuild(w, gs, w._gameUI)
                    end,
                },
            },
        })
        w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    else
        -- 能接活时才显示（在有主的省、不在旅途）
        local okHere, whyHere = Work.canWorkHere(gs, me)
        if okHere then
            w.body:AddChild(UI.Label {
                text = "找点营生（每月结算，干完拿钱）", fontSize = 12,
                fontColor = Skin.color("gold"), fontWeight = "bold",
            })
            local row = UI.Panel { width = "100%", flexDirection = "row",
                flexWrap = "wrap", gap = 8 }
            for _, kind in ipairs({ "escort", "teach", "patrol" }) do
                local def = Work.JOBS[kind]
                local wage = Work.wageOf(me, kind)
                row:AddChild(UI.Button {
                    id = "wandererJob_" .. kind,
                    text = string.format("%s\n%.1f金/月", def.name, wage),
                    width = 104, height = HUD.touchSize(56), fontSize = 12,
                    onClick = function()
                        local ok, msg = Work.startJob(gs, me, kind)
                        say(w, msg, not ok)
                        if ok then rebuild(w, gs, w._gameUI) end
                    end,
                })
            end
            w.body:AddChild(row)
            w.body:AddChild(UI.Label {
                text = "护送看军事 · 授业看学识 · 巡查看谋略（完工还给当地治安 +3）",
                fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
            })
            w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
        elseif whyHere and not me.personal.travel then
            w.body:AddChild(UI.Label {
                text = "（" .. tostring(whyHere) .. "）",
                fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
            })
        end
    end

    -- ②.5 部曲（私人武装，2026-10-24）
    do
        local total = Host.totalOf(me)
        local cap = Host.capacityOf(me)
        local upkeep = Host.upkeepTotal(me)
        w.body:AddChild(UI.Label {
            text = string.format("部曲：%d / %d 人 · 月饷 %.1f 金", total, cap, upkeep),
            fontSize = 12,
            fontColor = total > 0 and Skin.color("gold") or Skin.color("textDim"),
            fontWeight = total > 0 and "bold" or "normal",
        })

        if total > 0 then
            -- 现有编制：每个兵种一行，可遣散
            local host = me.personal.host or {}
            local Units = require("data.Units")
            for _, def in ipairs(Units.defs) do
                local cnt = host[def.id]
                if cnt and cnt > 0 then
                    w.body:AddChild(UI.Panel {
                        width = "100%", flexDirection = "row", alignItems = "center", gap = 8,
                        children = {
                            UI.Label { text = def.name, width = 80, fontSize = 12,
                                fontColor = Skin.color("text") },
                            UI.Label { text = string.format("%g 团 · %d 人", cnt,
                                Host.detailOf(me)[def.id] or 0),
                                flexGrow = 1, flexBasis = 0, fontSize = 11,
                                fontColor = Skin.color("textDim") },
                            UI.Button {
                                id = "hostDismiss_" .. def.id, text = "遣散一团",
                                width = 92, height = HUD.touchSize(34), fontSize = 11,
                                onClick = function()
                                    Host.dismiss(gs, me, def.id)
                                    rebuild(w, gs, w._gameUI)
                                end,
                            },
                        },
                    })
                end
            end
        end

        -- 募兵按钮（部曲未满时）
        if total < cap then
            local row = UI.Panel { width = "100%", flexDirection = "row",
                flexWrap = "wrap", gap = 6 }
            local shown = 0
            for _, o in ipairs(Host.recruitOptions(me)) do
                if shown < 4 then
                    shown = shown + 1
                    row:AddChild(UI.Button {
                        id = "hostRecruit_" .. o.id,
                        text = string.format("募 %s\n%d金/团", o.name, o.cost),
                        width = 108, height = HUD.touchSize(52), fontSize = 11,
                        onClick = function()
                            local ok, msg = Host.recruit(gs, me, o.id)
                            say(w, msg, not ok)
                            if ok then rebuild(w, gs, w._gameUI) end
                        end,
                    })
                end
            end
            w.body:AddChild(row)
            w.body:AddChild(UI.Label {
                text = "发不出月饷会逃兵（每月每兵种走一团）",
                fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
            })
        end
        w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    end

    -- ②.6 倒卖（2026-10-24 批 5B）：本地买 → 运到贵处卖
    do
        local cap = Trade.capacityOf(me)
        local load = Trade.loadOf(me)
        w.body:AddChild(UI.Label {
            text = string.format("买卖（载重 %d / %d）", load, cap),
            fontSize = 12, fontColor = Skin.color("gold"), fontWeight = "bold",
        })
        for _, row in ipairs(Trade.localMarket(gs, me)) do
            local holding = row.holding
            local avg = row.avgCost
            local costText = avg and string.format(" 本钱%.2f", avg) or ""
            w.body:AddChild(UI.Panel {
                width = "100%", flexDirection = "row", alignItems = "center", gap = 6,
                children = {
                    UI.Label { text = row.name, width = 34, fontSize = 12,
                        fontColor = Skin.color("text") },
                    UI.Label {
                        text = string.format("买 %.2f · 存 %d%s", row.buy, holding, costText),
                        flexGrow = 1, flexBasis = 0, fontSize = 11,
                        fontColor = Skin.color("textDim"),
                    },
                    UI.Button {
                        id = "tradeBuy_" .. row.id, text = "买10",
                        width = 58, height = HUD.touchSize(32), fontSize = 11,
                        onClick = function()
                            local ok, msg = Trade.buy(gs, me, row.id, 10)
                            say(w, msg, not ok)
                            if ok then rebuild(w, gs, w._gameUI) end
                        end,
                    },
                    UI.Button {
                        id = "tradeSell_" .. row.id,
                        text = "卖10", width = 58, height = HUD.touchSize(32), fontSize = 11,
                        onClick = function()
                            local qty = math.min(10, holding)
                            if qty <= 0 then say(w, "没有可卖的" .. row.name, true) return end
                            local ok, msg = Trade.sell(gs, me, row.id, qty)
                            say(w, msg, not ok)
                            if ok then rebuild(w, gs, w._gameUI) end
                        end,
                    },
                },
            })
        end
        w.body:AddChild(UI.Label {
            text = "产地便宜、缺地贵。走到别处再卖才能赚差价（本地卖只回收六成）",
            fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
        })
        w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    end

    -- ②.7 劫掠：现有驻军反制，独立结算，不占领也不新增军令。
    do
        local view = Raid.preview(gs, me)
        local section = UI.Panel { id = "wandererRaidSection", width = "100%", gap = 6,
            padding = 8, borderRadius = 4, backgroundColor = { 58, 35, 31, 225 } }
        section:AddChild(label("劫掠与守备", "wandererRaidTitle"))
        section:AddChild(label(string.format("%s · 驻军 %d 人%s · 部曲 %d 人",
            tostring(view.factionName), view.garrison, view.inBattle and "（交战中）" or "", view.men),
            "wandererRaidGarrison"))
        section:AddChild(label(string.format("预计成功率 %.0f%% · 最多 %.1f 金、%d 粮（实际受残兵载重限制）",
            view.chance * 100, view.gold, view.food), "wandererRaidEstimate"))
        section:AddChild(label("得手：治安−20、民心−15、名声+3；败退：损失过半部曲及25%盘缠。发动即遭该国通缉。",
            "wandererRaidConsequences"))
        if not view.canRaid then section:AddChild(label(view.reason, "wandererRaidReason")) end
        local wantedNames = {}
        for _, faction in pairs(gs.factions or {}) do
            if Raid.isWanted(faction, me.id) then wantedNames[#wantedNames + 1] = faction.name or "未知" end
        end
        table.sort(wantedNames)
        if #wantedNames > 0 then
            section:AddChild(label("通缉：" .. table.concat(wantedNames, "、") .. "（不能普通投靠这些国家；追剿与招安留5D）",
                "wandererRaidWanted"))
        end
        local pending = w.raidConfirm
        if pending and (pending.person ~= me or pending.charId ~= me.id or pending.provinceId ~= me.personal.provinceId) then
            w.raidConfirm = nil
            pending = nil
        end
        if pending then
            section:AddChild(label("确认劫掠此地？即使失败也会被通缉。", "wandererRaidConfirmText"))
            section:AddChild(UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 8,
                children = {
                    UI.Button { id = "wandererRaidConfirm", text = "确认劫掠", width = 120,
                        height = HUD.touchSize(40), disabled = not view.canRaid, fontSize = 12,
                        backgroundColor = { 104, 42, 35, 245 },
                        onClick = function()
                            -- 已摘树的旧按钮不得消费后来新建的确认票据，也不能清掉它。
                            if w.raidConfirm ~= pending or not w.panel:IsVisible() then return end
                            local ticket = pending
                            w.raidConfirm = nil
                            local current = Context.getPerson(gs)
                            if not ticket or not current or current ~= ticket.person or current.id ~= ticket.charId
                                or current.personal.provinceId ~= ticket.provinceId then
                                say(w, "人物或所在地已变化，请重新确认", true)
                                rebuild(w, gs, w._gameUI)
                                return
                            end
                            local ok, msg = Raid.raid(gs, current, ticket.provinceId)
                            say(w, msg, not ok)
                            rebuild(w, gs, w._gameUI)
                        end },
                    UI.Button { id = "wandererRaidCancel", text = "不劫掠", width = 110,
                        height = HUD.touchSize(40), fontSize = 12,
                        onClick = function()
                            if w.raidConfirm ~= pending or not w.panel:IsVisible() then return end
                            w.raidConfirm = nil
                            rebuild(w, gs, w._gameUI)
                        end },
                } })
        else
            section:AddChild(UI.Button { id = "wandererRaidBtn", text = "劫掠此地", width = 130,
                height = HUD.touchSize(40), fontSize = 12, disabled = not view.canRaid,
                backgroundColor = { 104, 42, 35, 245 },
                onClick = function()
                    local current = Context.getPerson(gs)
                    if not current or current.id ~= me.id or current.personal.provinceId ~= view.provinceId then
                        say(w, "人物或所在地已变化，请重新打开面板", true)
                        rebuild(w, gs, w._gameUI)
                        return
                    end
                    local latest = Raid.preview(gs, current)
                    if not latest.canRaid then say(w, latest.reason, true) return end
                    w.raidConfirm = { charId = current.id, provinceId = current.personal.provinceId, person = current }
                    rebuild(w, gs, w._gameUI)
                end })
        end
        local report = me.personal.raidLastReport
        if report then
            section:AddChild(label(string.format("上次%s：部曲损失%d人／守军损失%d人；所得%.1f金、%d粮；盘缠损失%.1f金。",
                report.won and "得手" or "败退", report.attLoss or 0, report.defLoss or 0,
                report.gold or 0, report.food or 0, report.goldLost or 0), "wandererRaidReport"))
        end
        w.body:AddChild(section)
        w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
    end

    -- ③ 投效（批 4）：名声够了就能入仕
    do
        local opts = Service.availableFactions(gs, me)
        local joinable = {}
        for _, o in ipairs(opts) do
            if o.canJoin then joinable[#joinable + 1] = o end
        end
        if #joinable > 0 then
            w.body:AddChild(UI.Label {
                text = string.format("可以投效（名声 %d）", prestige), fontSize = 12,
                fontColor = Skin.color("gold"), fontWeight = "bold",
            })
            local row = UI.Panel { width = "100%", flexDirection = "row",
                flexWrap = "wrap", gap = 6 }
            for i = 1, math.min(#joinable, 8) do
                local o = joinable[i]
                row:AddChild(UI.Button {
                    id = "wandererJoin_" .. tostring(o.factionId),
                    text = string.format("投效 %s\n缺 %d 职", o.name, o.vacancies),
                    width = 120, height = HUD.touchSize(56), fontSize = 12,
                    onClick = function()
                        local ok, msg = Service.join(gs, me, o.factionId)
                        say(w, msg, not ok)
                        if ok then
                            -- 入仕后不再是侠客 → 关掉面板，回到国家界面
                            if gameUI and gameUI.hideWandererPanel then gameUI.hideWandererPanel() end
                        end
                    end,
                })
            end
            w.body:AddChild(row)
            w.body:AddChild(UI.Label {
                text = "投效后即为该国臣子，可走考课升迁；名声清零（不可反复横跳）",
                fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
            })
            w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
        elseif prestige > 0 then
            -- 有名字但不够：给个进度提示
            local best = opts[1]
            if best and not best.wanted and best.need ~= math.huge then
                w.body:AddChild(UI.Label {
                    text = string.format("名声 %d / %d —— 再多接几趟活才能投效 %s",
                        prestige, math.floor(best.need), best.name),
                    fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
                })
                w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
            end
        end
    end

    -- ④ 据地自立（批 5A）：在无主之地立国
    do
        local pid = me.personal.provinceId
        local canHere, hereMsg = Found.canFoundAt(gs, pid)
        local canSelf, selfMsg = Found.canFoundWith(me)
        if canHere and canSelf then
            w.body:AddChild(UI.Label {
                text = "此乃无主之地", fontSize = 12,
                fontColor = Skin.color("gold"), fontWeight = "bold",
            })
            w.body:AddChild(UI.Button {
                id = "wandererFoundBtn",
                text = string.format("据地立国\n名声 %d / 盘缠 %d",
                    math.floor(me.prestige or 0), math.floor(me.personal.gold or 0)),
                width = 160, height = HUD.touchSize(60), fontSize = 12,
                backgroundColor = { 96, 44, 40, 245 },
                onClick = function()
                    local ok, msg = Found.found(gs, me)
                    say(w, msg, not ok)
                    if ok then
                        if gameUI and gameUI.hideWandererPanel then gameUI.hideWandererPanel() end
                    end
                end,
            })
            w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
        elseif canHere and not canSelf and selfMsg then
            -- 站在无主之地上，但条件不够
            w.body:AddChild(UI.Label {
                text = "（此乃无主之地，但" .. tostring(selfMsg) .. "）",
                fontSize = 11, fontColor = Skin.color("textDim"), whiteSpace = "normal",
            })
            w.body:AddChild(UI.Divider { color = Skin.color("divider"), thickness = 1 })
        end
    end

    -- ③ 附近可去（相邻省，方便快速走一步）
    local nb = {}
    local cur = me.personal.provinceId
    local p = cur and gs.provinces[cur]
    for _, nid in ipairs((p and p.neighbors) or {}) do
        local np = gs.provinces[nid]
        if np and not np.isOcean then nb[#nb + 1] = { id = nid, name = np.name or tostring(nid) } end
    end
    if #nb > 0 then
        w.body:AddChild(UI.Label {
            text = "邻近的省（点一下就走过去）", fontSize = 11,
            fontColor = Skin.color("textDim"),
        })
        local row = UI.Panel { width = "100%", flexDirection = "row", flexWrap = "wrap", gap = 6 }
        for i = 1, math.min(#nb, 12) do
            local item = nb[i]
            row:AddChild(UI.Button {
                id = "wandererNb_" .. tostring(item.id),
                text = item.name, height = HUD.touchSize(38), paddingHorizontal = 10,
                fontSize = 12,
                onClick = function()
                    local ok, msg = Travel.startTravel(gs, me, item.id)
                    say(w, msg, not ok)
                    if ok then rebuild(w, gs, w._gameUI) end
                end,
            })
        end
        w.body:AddChild(row)
    end
end

--- 刷新
---   ⚠️ 不能每次定时都 rebuild —— 重建会把用户正在操作的下拉框拆掉。
---   只在"行程状态变了"（有没有行程 / 走到第几跳 / 所在地变了）时才重建。
---@param w WandererPanelWidgets
---@param gs table
---@param force boolean|nil
function M.refreshWidget(w, gs, force)
    if not w or not w.panel:IsVisible() then return end
    local now = os.clock()
    if not force and (now - (w.lastRefresh or 0)) < 0.5 then return end
    w.lastRefresh = now

    local me = Context.getPerson(gs)
    if not me or not me.isWanderer or me.alive == false then
        w.raidConfirm = nil
        rebuild(w, gs, w._gameUI)
        return
    end
    Context.ensurePerson(gs, me)
    local t = me.personal.travel
    local job = me.personal.wanderJob
    local view = Raid.preview(gs, me)
    local details = {}
    for _, def in ipairs(require("data.Units").defs) do
        details[#details + 1] = def.id .. "=" .. tostring((me.personal.host or {})[def.id] or 0)
    end
    local wanted = {}
    for fid, faction in pairs(gs.factions or {}) do
        if Raid.isWanted(faction, me.id) then wanted[#wanted + 1] = tostring(fid) end
    end
    table.sort(wanted)
    local sig = table.concat({
        tostring(me.id),
        tostring(me.personal.provinceId),
        math.floor(me.personal.gold or 0),
        t and tostring(t.nextIdx) or "none",
        t and tostring(t.to) or "-",
        job and (tostring(job.kind) .. ":" .. tostring(job.progress)) or "nojob",
        tostring(math.floor(me.prestige or 0)),
        tostring(require("systems.WandererHost").totalOf(me)),
        tostring(require("systems.WandererTrade").loadOf(me)),
        tostring(me.personal.hostMorale), table.concat(details, ","), table.concat(wanted, ","),
        tostring(view.garrison), tostring(view.factionId), tostring(view.inBattle),
        tostring(view.attackPower), tostring(view.defensePower), tostring(view.gold), tostring(view.food),
        tostring(view.personWait), tostring(view.provinceWait),
        tostring(Trade.holding(me, "food")), tostring(Trade.holding(me, "gold")),
        tostring(me.personal.raidLastDay),
    }, ":")
    if not force and w.signature == sig then return end
    w.signature = sig
    rebuild(w, gs, w._gameUI)
end

--- 创建面板
---@param ctx table { refs, GameUI }
---@return Panel
function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    local info = label("", "wandererInfo")
    local feedback = label("", "wandererFeedback")
    local body = UI.Panel { width = "100%", gap = 8 }
    local scroll = UI.ScrollView { width = "100%", maxHeight = 460,
        flexShrink = 1, minHeight = 80,
        scrollY = true, scrollX = false, children = { body } }

    local box = UI.Panel {
        id = "wandererPanelBox", width = "96%", maxWidth = 700, maxHeight = "88%",
        padding = 12, gap = 8,
        backgroundColor = Skin.color("panelBg"), borderWidth = 1,
        borderColor = Skin.color("panelBorder"), borderRadius = 8,
        pointerEvents = "auto", onClick = function() end,
    }
    local panel = UI.Panel {
        id = "wandererPanel", position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 70 }, pointerEvents = "auto",
        justifyContent = "center", alignItems = "center",
        children = { box },
        onClick = function() gameUI.hideWandererPanel() end,
    }

    box:AddChild(UI.Panel {
        flexDirection = "row", alignItems = "center", justifyContent = "space-between",
        width = "100%", gap = 8,
        children = {
            UI.Label { text = "侠客", fontSize = 15, fontFamily = "gufeng",
                fontColor = Skin.color("gold"), flexGrow = 1, flexShrink = 1 },
            UI.Button { text = "关闭", width = 70, height = HUD.touchSize(40), fontSize = 13,
                flexShrink = 0,
                onClick = function() gameUI.hideWandererPanel() end },
        },
    })
    box:AddChild(UI.Divider { color = Skin.color("panelBorder"), thickness = 1 })
    box:AddChild(info)
    box:AddChild(feedback)
    box:AddChild(scroll)

    ---@type WandererPanelWidgets
    local w = { panel = panel, box = box, scroll = scroll, body = body, info = info, feedback = feedback,
        lastRefresh = 0, _gameUI = gameUI }
    refs.wandererWidgets, refs.wandererPanel = w, panel
    panel:Hide()
    return panel
end

--- 打开
---@param refs table
function M.show(refs)
    local w = refs.wandererWidgets
    if not w then return end
    w.panel:Show()
    M.refreshWidget(w, refs.gameState, true)
end

--- 关闭
---@param refs table
function M.hide(refs)
    local w = refs.wandererWidgets
    if w then
        w.raidConfirm = nil
        w.panel:Hide()
    end
end

return M
