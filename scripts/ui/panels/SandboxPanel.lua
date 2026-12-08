-- ============================================================================
-- SandboxPanel.lua — 沙盒模式面板（2026-10-24，照 Age of History 3）
--
-- 用户口径（原话）："点完这个沙盒出这个框不能太大不能让人会挡住我，
--   然后点击省份里...我可以把它放到我旁边，然后点选...再去点我选那个的领土，
--   然后把它选择要把他们给谁"
--
-- 所以本面板的设计约束：
--   ① **小窗**，不铺满屏，默认贴在右侧，玩家可拖到别处
--   ② **改归属时自动收起**，回地图点省，选完再回来
--   ③ 只做四件事：加资源 / 改归属 / 强制开战停战 / 改关系结盟
--
-- 数据操作全在 systems/Sandbox.lua；本文件只做界面。
-- ============================================================================

local UI = require("urhox-libs/UI")
local Skin = require("ui.UISkin")
local HUD = require("ui.NavigationHUD")
local Sandbox = require("systems.Sandbox")

local M = {}

--- 面板默认尺寸（小窗，不挡地图）
M.PANEL_W = 300
M.PANEL_H = 460

--- 待选的省份（改归属/召唤兵种的两步流程：先选省，再选国家/兵种）
local pickProvinceId_ = nil
--- 当前操作的目标国（nil = 玩家自己）。照 AoH3：沙盒是高权限，能给任何国家操作。
local targetFactionId_ = nil

---@class SandboxPanelWidgets
---@field panel Widget
---@field box Widget
---@field body Widget
---@field feedback Label
---@field provinceLabel Label

-- ---------------------------------------------------------------------------
-- 工具
-- ---------------------------------------------------------------------------

local function factionName(gs, fid)
    local f = gs and gs.factions and gs.factions[fid]
    return f and (f.name or ("国家" .. tostring(fid))) or ("#" .. tostring(fid))
end

local function playerId(gs)
    return gs and gs.playerFactionId
end

local function say(w, text, isError)
    if not w or not w.feedback then return end
    w.feedback:SetText(text)
    w.feedback:SetStyle({ fontColor = isError and { 236, 132, 120, 255 } or { 170, 214, 160, 255 } })
end

-- ---------------------------------------------------------------------------
-- 构建
-- ---------------------------------------------------------------------------

--- 建面板（只建一次，挂在 refs.sandboxPanel）
---@param refs table
---@param gameUI table
---@return Widget
function M.create(refs, gameUI)
    local feedback = UI.Label {
        id = "sandboxFeedback",
        text = "", fontSize = 11, whiteSpace = "normal", maxLines = 2,
        fontColor = { 170, 214, 160, 255 },
    }
    local provinceLabel = UI.Label {
        id = "sandboxProvinceLabel",
        text = "未选省份", fontSize = 11, fontColor = { 220, 200, 150, 255 },
        whiteSpace = "normal", maxLines = 1,
    }

    local body = UI.Panel {
        width = "100%", flexDirection = "column", gap = 6,
    }

    -- 内容整体可滚动：战争/关系列表会随国家数变长，不能把面板撑出屏幕。
    local bodyScroll = UI.ScrollView {
        width = "100%", flexGrow = 1, flexBasis = 0, maxHeight = M.PANEL_H - 110,
        scrollY = true, children = { body },
    }

    local box = UI.Panel {
        width = M.PANEL_W, maxHeight = M.PANEL_H,
        backgroundColor = { 20, 24, 32, 240 },
        borderRadius = 10, padding = 10, gap = 6,
        borderWidth = 1, borderColor = { 120, 100, 66, 200 },
        children = {
            -- 标题行（带拖动把手）
            UI.Panel {
                width = "100%", flexDirection = "row", alignItems = "center", gap = 6,
                children = {
                    UI.Label { text = "≡", fontSize = 16, fontColor = { 200, 180, 120, 255 } },
                    UI.Label { text = "沙盒", fontSize = 14, fontGrow = nil,
                        fontColor = { 245, 226, 170, 255 }, flexGrow = 1, flexShrink = 1 },
                    UI.Button {
                        text = "×", width = 30, height = 30, fontSize = 15,
                        onClick = function() gameUI.hideSandboxPanel() end,
                    },
                },
            },
            UI.Divider { color = Skin.color("panelBorder"), thickness = 1 },
            bodyScroll,
            provinceLabel,
            feedback,
            UI.Label {
                text = "沙盒模式：改动立即生效，不进事件、不改存档规则",
                fontSize = 9, whiteSpace = "normal", maxLines = 2,
                fontColor = { 150, 150, 150, 200 },
            },
        },
    }

    -- 面板本身是一个小的可定位容器（不铺满屏，所以不挡地图）。
    --   默认贴在右侧偏上：右下角已有「国家/地区/战争」那组按钮，贴太下会压住它们。
    local panel = UI.Panel {
        position = "absolute",
        right = 12, top = 42,
        pointerEvents = "auto",
        children = { box },
    }
    panel:Hide()

    ---@type SandboxPanelWidgets
    local w = {
        panel = panel, box = box, body = body,
        feedback = feedback, provinceLabel = provinceLabel,
    }
    refs.sandboxPanel = panel
    refs.sandboxWidgets = w
    refs.sandboxCreate_ = function() return w end
    return panel
end

-- ---------------------------------------------------------------------------
-- 四个区块的渲染
-- ---------------------------------------------------------------------------

local function sectionTitle(text)
    return UI.Label { text = text, fontSize = 13, fontColor = { 235, 210, 150, 255 } }
end

local function row(children, gap)
    return UI.Panel { width = "100%", flexDirection = "row", gap = gap or 4,
        alignItems = "center", flexWrap = "wrap", children = children }
end

local function btn(text, onClick, opts)
    local props = { text = text, height = HUD.touchSize(34), fontSize = 11,
        variant = "secondary", onClick = onClick }
    if opts then
        for k, v in pairs(opts) do props[k] = v end
    end
    return UI.Button(props)
end

--- 重建面板内容（沙盒操作频繁，重建最省心；面板小，重建开销可忽略）
local function rebuild(w, gs, gameUI)
    if not w or not gs then return end
    local body = w.body
    body:ClearChildren()

    local me = playerId(gs)
    -- 目标国：默认玩家自己，可在顶部切到任意国家（沙盒是高权限）
    local target = targetFactionId_ or me
    if not (gs.factions and gs.factions[target]) then target = me end

    -- ⓪ 目标国选择（照 AoH3 的「玩家：选择文明」） -------------------------
    body:AddChild(sectionTitle("操作目标"))
    local targetRow = UI.Panel { width = "100%", flexDirection = "row",
        flexWrap = "wrap", gap = 3 }
    local listBody = UI.Panel { width = "100%", flexDirection = "column", gap = 3 }
    for _, item in ipairs(Sandbox.listFactions(gs)) do
        local mark = (item.id == target) and "●" or ""
        listBody:AddChild(btn(mark .. item.name, function()
            targetFactionId_ = item.id
            rebuild(w, gs, gameUI)
        end))
    end
    targetRow:AddChild(UI.Label { text = "当前：" .. factionName(gs, target), fontSize = 11,
        fontColor = { 235, 210, 150, 255 }, flexGrow = 1 })
    body:AddChild(targetRow)
    body:AddChild(UI.ScrollView { width = "100%", maxHeight = 110, children = { listBody } })

    -- ① 加资源（照 AoH3：正负四档，作用于目标国） --------------------------
    body:AddChild(sectionTitle("资源 · " .. factionName(gs, target)))
    local function resBtn(id, label, gold, food, garrison)
        -- 构造时就定死宽度：props 建好后再改无效（UI.Button 在创建时已读走）
        return btn(label, function()
            local parts = {}
            if gold ~= 0 then
                Sandbox.addResources(gs, target, gold, 0)
                parts[#parts + 1] = string.format("金%+d", gold)
            end
            if food ~= 0 then
                Sandbox.addResources(gs, target, 0, food)
                parts[#parts + 1] = string.format("粮%+d", food)
            end
            if garrison ~= 0 then
                Sandbox.addGarrison(gs, target, garrison)
                parts[#parts + 1] = string.format("兵%+d", garrison)
            end
            say(w, table.concat(parts, " "))
            rebuild(w, gs, gameUI)
        end, { id = id, width = 60, flexGrow = 0, flexShrink = 0,
            paddingHorizontal = 1, fontSize = 10 })
    end
    -- 面板内宽约 280（300 - padding 20），四档 60×4 + gap 4×3 = 252，能排一行
    body:AddChild(row({
        resBtn("sbGold-1000", "-1000金", -1000, 0, 0),
        resBtn("sbGold-100", "-100金", -100, 0, 0),
        resBtn("sbGold+100", "+100金", 100, 0, 0),
        resBtn("sbGold+1000", "+1000金", 1000, 0, 0),
    }))
    body:AddChild(row({
        resBtn("sbFood-1000", "-1000粮", 0, -1000, 0),
        resBtn("sbFood-100", "-100粮", 0, -100, 0),
        resBtn("sbFood+100", "+100粮", 0, 100, 0),
        resBtn("sbFood+1000", "+1000粮", 0, 1000, 0),
    }))
    body:AddChild(row({
        resBtn("sbTroop-500", "兵-500", 0, 0, -500),
        resBtn("sbTroop-100", "兵-100", 0, 0, -100),
        resBtn("sbTroop+100", "兵+100", 0, 0, 100),
        resBtn("sbTroop+500", "兵+500", 0, 0, 500),
    }))
    -- 反馈文字也加 id，交互测试要读它
    -- （feedback 在 create 时已建，这里只保证面板重建后仍能按 id 找到）


    body:AddChild(sectionTitle("选省份"))
    w.provinceLabel:SetText(pickProvinceId_
        and ("已选：省 " .. tostring(pickProvinceId_))
        or "未选省份（点下面按钮后去地图点一个省）")
    body:AddChild(row({
        btn("去地图选省", function()
            -- 收起面板，让玩家去地图点省（照用户要求：不能挡地图）
            gameUI.beginSandboxProvincePick()
        end),
        btn("清除选择", function()
            pickProvinceId_ = nil
            w.provinceLabel:SetText("未选省份（点下面按钮后去地图点一个省）")
            rebuild(w, gs, gameUI)
        end, { width = 72, fontSize = 10, flexGrow = 0, flexShrink = 0 }),
    }))

    body:AddChild(sectionTitle("召唤兵种 · " .. factionName(gs, target)))
    if pickProvinceId_ then
        -- 先显示该省现有编成（照 AoH3 的军队面板：能看到现在有什么兵）
        local detail = Sandbox.provinceDetail(gs, pickProvinceId_)
        local cur = {}
        local nameOf = {}
        for _, u in ipairs(Sandbox.listUnits()) do nameOf[u.id] = u.name end
        for id, n in pairs(detail) do
            cur[#cur + 1] = string.format("%s %d", nameOf[id] or id, n)
        end
        table.sort(cur)
        body:AddChild(UI.Label {
            text = "省" .. pickProvinceId_ .. " 现有：" ..
                (#cur > 0 and table.concat(cur, "、") or "无兵"),
            fontSize = 10, whiteSpace = "normal", maxLines = 2,
            fontColor = { 190, 190, 190, 255 },
        })

        local unitRow = UI.Panel { width = "100%", flexDirection = "column", gap = 3 }
        for _, u in ipairs(Sandbox.listUnits()) do
            unitRow:AddChild(row({
                UI.Label { text = u.name, fontSize = 11, flexGrow = 1,
                    fontColor = { 210, 210, 210, 255 } },
                btn("+100", function()
                    local ok, reason = Sandbox.summonTroops(gs, target, pickProvinceId_, u.id, 100)
                    if ok then
                        say(w, string.format("%s +100 → 省%d", u.name, pickProvinceId_))
                        rebuild(w, gs, gameUI)
                    else
                        say(w, tostring(reason), true)
                    end
                end),
                btn("-100", function()
                    local ok, reason = Sandbox.removeTroops(gs, target, pickProvinceId_, u.id, 100)
                    if ok then
                        say(w, string.format("%s -100 ← 省%d", u.name, pickProvinceId_))
                        rebuild(w, gs, gameUI)
                    else
                        say(w, tostring(reason), true)
                    end
                end),
            }))
        end
        body:AddChild(unitRow)
        body:AddChild(UI.Label { text = "不扣钱粮、不看解锁；兵属于上面的目标国",
            fontSize = 9, whiteSpace = "normal", maxLines = 2,
            fontColor = { 150, 150, 150, 200 } })
    else
        body:AddChild(UI.Label { text = "先在下面「省份归属」里选一个省", fontSize = 10,
            whiteSpace = "normal", maxLines = 2, fontColor = { 150, 150, 150, 200 } })
    end

    body:AddChild(sectionTitle("建筑 · " .. factionName(gs, target)))
    if pickProvinceId_ then
        local built = Sandbox.provinceBuildings(gs, pickProvinceId_)
        local bRow = UI.Panel { width = "100%", flexDirection = "column", gap = 3 }
        for _, def in ipairs(Sandbox.listBuildings()) do
            local has = built[def.id] ~= nil
            bRow:AddChild(row({
                UI.Label { text = def.name, fontSize = 11, flexGrow = 1,
                    fontColor = has and { 150, 210, 150, 255 } or { 190, 190, 190, 255 } },
                UI.Label { text = has and "已建" or "", fontSize = 9,
                    fontColor = { 150, 210, 150, 255 } },
                btn(has and "拆除" or "建成", function()
                    local ok, reason
                    if has then
                        ok, reason = Sandbox.removeBuilding(gs, pickProvinceId_, def.id)
                    else
                        ok, reason = Sandbox.buildInstant(gs, pickProvinceId_, def.id)
                    end
                    if ok then
                        say(w, (has and "拆除 " or "建成 ") .. def.name)
                        rebuild(w, gs, gameUI)
                    else
                        say(w, tostring(reason), true)
                    end
                end, { width = 54, fontSize = 10, flexGrow = 0, flexShrink = 0 }),
            }))
        end
        body:AddChild(bRow)
        body:AddChild(UI.Label { text = "瞬间建成，不扣钱粮、不占施工位",
            fontSize = 9, whiteSpace = "normal", maxLines = 2,
            fontColor = { 150, 150, 150, 200 } })
    else
        body:AddChild(UI.Label { text = "先在下面「省份归属」里选一个省", fontSize = 10,
            whiteSpace = "normal", maxLines = 2, fontColor = { 150, 150, 150, 200 } })
    end

    body:AddChild(sectionTitle("省份归属"))
    if pickProvinceId_ then
        -- 选完省后列出所有国家，点哪个就划给哪个
        local list = UI.Panel { width = "100%", flexDirection = "column", gap = 3, maxHeight = 150 }
        local scroll = UI.ScrollView { width = "100%", maxHeight = 150, children = { list } }
        for _, f in pairs(gs.factions or {}) do
            if f.alive ~= false and f.id ~= nil then
                list:AddChild(btn(factionName(gs, f.id), function()
                    local ok, reason = Sandbox.setProvinceOwner(gs, pickProvinceId_, f.id)
                    if ok then
                        say(w, "省 " .. tostring(pickProvinceId_) .. " → " .. factionName(gs, f.id))
                        pickProvinceId_ = nil
                        rebuild(w, gs, gameUI)
                    else
                        say(w, tostring(reason), true)
                    end
                end))
            end
        end
        body:AddChild(btn("改成无主", function()
            local ok = Sandbox.setProvinceOwner(gs, pickProvinceId_, nil)
            if ok then
                say(w, "省 " .. tostring(pickProvinceId_) .. " → 无主")
                pickProvinceId_ = nil
                rebuild(w, gs, gameUI)
            end
        end))
        body:AddChild(scroll)
    else
        body:AddChild(UI.Label { text = "先在上面选一个省", fontSize = 10,
            fontColor = { 150, 150, 150, 200 } })
    end

    -- ③ 强制开战 / 停战 ----------------------------------------------------
    body:AddChild(sectionTitle("战争"))
    local warRow = UI.Panel { width = "100%", flexDirection = "column", gap = 3 }
    local anyWar = false
    for _, f in pairs(gs.factions or {}) do
        if f.alive ~= false and f.id ~= me then
            anyWar = true
            local atWar = false
            local lo, hi = math.min(me, f.id), math.max(me, f.id)
            local rel = gs.relations and gs.relations[lo] and gs.relations[lo][hi]
            atWar = rel and rel.atWar == true
            warRow:AddChild(row({
                UI.Label { text = factionName(gs, f.id), fontSize = 11, flexGrow = 1,
                    fontColor = { 210, 210, 210, 255 } },
                btn(atWar and "停战" or "开战", function()
                    local ok, reason
                    if atWar then
                        ok, reason = Sandbox.forcePeace(gs, me, f.id)
                    else
                        ok, reason = Sandbox.forceWar(gs, me, f.id)
                    end
                    if ok then
                        say(w, (atWar and "已停战：" or "已开战：") .. factionName(gs, f.id))
                        rebuild(w, gs, gameUI)
                    else
                        say(w, tostring(reason), true)
                    end
                end),
            }))
        end
    end
    if anyWar then
        body:AddChild(UI.ScrollView { width = "100%", maxHeight = 120, children = { warRow } })
    else
        body:AddChild(UI.Label { text = "无可操作国家", fontSize = 10,
            fontColor = { 150, 150, 150, 200 } })
    end

    -- ④ 关系 / 结盟 --------------------------------------------------------
    body:AddChild(sectionTitle("关系"))
    local relRow = UI.Panel { width = "100%", flexDirection = "column", gap = 3 }
    for _, f in pairs(gs.factions or {}) do
        if f.alive ~= false and f.id ~= me then
            local lo, hi = math.min(me, f.id), math.max(me, f.id)
            local rel = gs.relations and gs.relations[lo] and gs.relations[lo][hi]
            local value = rel and rel.value or 0
            local ally = rel and rel.ally == true
            relRow:AddChild(row({
                UI.Label { text = factionName(gs, f.id), fontSize = 11, flexGrow = 1,
                    fontColor = { 210, 210, 210, 255 } },
                UI.Label { text = tostring(math.floor(value)), fontSize = 10,
                    fontColor = { 180, 180, 180, 255 } },
                btn(ally and "解盟" or "结盟", function()
                    local ok = Sandbox.setAlliance(gs, me, f.id, not ally)
                    if ok then
                        say(w, (ally and "已解盟：" or "已结盟：") .. factionName(gs, f.id))
                        rebuild(w, gs, gameUI)
                    else
                        say(w, "操作失败", true)
                    end
                end),
                btn("关系+50", function()
                    Sandbox.setRelation(gs, me, f.id, value + 50)
                    rebuild(w, gs, gameUI)
                end),
                btn("关系-50", function()
                    Sandbox.setRelation(gs, me, f.id, value - 50)
                    rebuild(w, gs, gameUI)
                end),
            }))
        end
    end
    body:AddChild(UI.ScrollView { width = "100%", maxHeight = 120, children = { relRow } })

    -- ⑤ 科技（对当前玩家国） -------------------------------------------------
    body:AddChild(sectionTitle("科技"))
    body:AddChild(row({
        btn("全部解锁", function()
            local n = Sandbox.unlockAllTechs(gs, me)
            say(w, "解锁科技 " .. n .. " 条")
            rebuild(w, gs, gameUI)
        end),
        btn("全部清空", function()
            local n = Sandbox.clearAllTechs(gs, me)
            say(w, "清空科技 " .. n .. " 条")
            rebuild(w, gs, gameUI)
        end),
    }))

    -- ⑥ 政策（对当前玩家国） -------------------------------------------------
    body:AddChild(sectionTitle("政策"))
    local axisPanel = UI.Panel { width = "100%", flexDirection = "column", gap = 4 }
    for _, axis in ipairs(Sandbox.listPolicyAxes()) do
        local Policy = require("systems.PolicySystem")
        local cur = Policy.getAxisIndex(gs.factions[me], axis.id)
        local optRow = UI.Panel { width = "100%", flexDirection = "row",
            flexWrap = "wrap", gap = 3, alignItems = "center" }
        optRow:AddChild(UI.Label { text = tostring(axis.name or axis.id), fontSize = 10,
            fontColor = { 200, 200, 200, 255 } })
        for i, opt in ipairs(axis.options or {}) do
            local label = tostring(opt.name or opt)
            if i == cur then label = "●" .. label end
            optRow:AddChild(btn(label, function()
                if Sandbox.setPolicy(gs, me, axis.id, i - 1) then
                    say(w, string.format("政策 %s → %s", tostring(axis.name or axis.id), label))
                    rebuild(w, gs, gameUI)
                end
            end))
        end
        axisPanel:AddChild(optRow)
    end
    body:AddChild(UI.ScrollView { width = "100%", maxHeight = 140, children = { axisPanel } })

    -- ⑦ 掌控国家 / 游侠 -----------------------------------------------------
    body:AddChild(sectionTitle("掌控"))
    local factionRow = UI.Panel { width = "100%", flexDirection = "column", gap = 3 }
    for _, item in ipairs(Sandbox.listFactions(gs)) do
        if item.id ~= me then
            factionRow:AddChild(row({
                UI.Label { text = item.name, fontSize = 11, flexGrow = 1,
                    fontColor = { 210, 210, 210, 255 } },
                UI.Label { text = item.provinces .. "省", fontSize = 10,
                    fontColor = { 170, 170, 170, 255 } },
                btn("切过去", function()
                    gameUI.callbacks.sandbox.switchFaction(item.id)
                end),
            }))
        end
    end
    body:AddChild(UI.ScrollView { width = "100%", maxHeight = 120, children = { factionRow } })
    body:AddChild(btn("变成游侠（布衣）", function()
        gameUI.callbacks.sandbox.becomeWanderer()
    end))
end

-- ---------------------------------------------------------------------------
-- 对外接口
-- ---------------------------------------------------------------------------

--- 打开面板
---@param refs table
function M.show(refs)
    local w = refs.sandboxWidgets
    if not w then return end
    w.panel:Show()
    rebuild(w, refs.gameState, refs.callbacks and refs.callbacks.sandbox or {})
end

--- 关闭面板
---@param refs table
function M.hide(refs)
    local w = refs.sandboxWidgets
    if w then w.panel:Hide() end
end

--- 是否可见
---@param refs table
---@return boolean
function M.isVisible(refs)
    local w = refs.sandboxWidgets
    return w ~= nil and w.panel:IsVisible()
end

--- 记录玩家在地图上点选的省份（由 ProvinceClickHandler 转进来）
---@param refs table
---@param gameUI table
---@param provinceId number
function M.onProvincePicked(refs, gameUI, provinceId)
    pickProvinceId_ = provinceId
    gameUI.showSandboxPanel()
    local w = refs.sandboxWidgets
    if w then
        local p = refs.gameState and refs.gameState.provinces and refs.gameState.provinces[provinceId]
        w.provinceLabel:SetText(string.format("已选：%s（省 %d）",
            p and (p.name or "无名") or "?", provinceId))
        rebuild(w, refs.gameState, gameUI)
    end
end

--- 清掉待选状态（关闭沙盒模式时调用）
function M.reset()
    pickProvinceId_ = nil
end

return M
