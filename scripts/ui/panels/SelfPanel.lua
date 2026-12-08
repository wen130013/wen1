-- 君主个人面板：固定大关闭入口、可滚动内容；不显示头像（2026-11-29 用户要求删除头像素材，只留文字资料）。
local UI = require("urhox-libs/UI")
local FamilyPanel = require("ui.panels.FamilyPanel")
local ProfessionPanel = require("ui.panels.ProfessionPanel")
local PersonSuccessionPanel = require("ui.panels.PersonSuccessionPanel")
local M = {}

function M.create(ctx)
    local refs, gameUI = ctx.refs, ctx.GameUI
    refs.selfChoiceWorld, refs.selfChoiceActorId, refs.selfChoiceSignature = nil, nil, nil
    refs.selfUpdatingChoices = false
    refs.selfNationName = UI.Label { text = "君主", fontSize = 18, fontFamily = "gufeng", fontColor = { 230, 199, 137, 255 }, flexShrink = 1 }
    refs.selfLeaderLine = UI.Label { text = "", fontSize = 15, fontColor = { 240, 232, 211, 255 }, whiteSpace = "normal", maxLines = 2 }
    refs.selfAttrLine = UI.Label { text = "", fontSize = 13, fontColor = { 209, 198, 177, 255 }, whiteSpace = "normal", maxLines = 4 }
    refs.selfTraitLine = UI.Label { text = "", fontSize = 12, fontColor = { 185, 174, 154, 255 }, whiteSpace = "normal", maxLines = 4 }
    refs.selfPersonalLine = UI.Label { text = "", fontSize = 12, fontColor = { 209, 198, 177, 255 }, whiteSpace = "normal", maxLines = 5 }
    refs.selfCharacterChoice = UI.Dropdown {
        id = "selfCharacterChoice", width = "100%", height = 48, options = {},
        placeholder = "切换扮演人物（不是求仕或任命）", maxVisibleItems = 6,
        onChange = function(_, id)
            if refs.selfUpdatingChoices then return end
            local gs = refs.gameState
            M.closeChoices(refs)
            local ok, reason = gs.setPlayerCharacter(id)
            if not ok then gs.addMessage(reason, "warning"); return end
            if gameUI.hideCourtPanel then gameUI.hideCourtPanel() end
            if gameUI.hideUnitPanel then gameUI.hideUnitPanel() end
            if gameUI.hidePeaceDialog then gameUI.hidePeaceDialog() end
            refs.selfChoiceSignature = nil
        end,
    }
    refs.selfViewChoice = UI.Dropdown {
        id = "selfViewChoice", width = "100%", height = 48, options = {},
        placeholder = "仅查看国家（不获得操作权）", maxVisibleItems = 6,
        onChange = function(_, fid)
            if refs.selfUpdatingChoices then return end
            refs.gameState.inspectFaction(fid)
        end,
    }
    refs.selfCloseBtn = ctx.SmallButton("X", function() gameUI.hideSelfPanel() end, { id = "selfCloseBtn" })
    refs.selfInfo = UI.Panel { width = "100%", gap = 10,
        children = { refs.selfLeaderLine, refs.selfAttrLine, refs.selfTraitLine, refs.selfPersonalLine } }
    refs.selfScroll = UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0, flexShrink = 1, scrollY = true,
        children = { UI.Panel { width = "100%", gap = 12,
            children = { refs.selfInfo, PersonSuccessionPanel.create(ctx), ProfessionPanel.create(ctx), FamilyPanel.create(ctx),
                UI.Label { text = "显式切换扮演人物（不是求仕、任命或继承）", fontSize = 12,
                    fontColor = { 185, 174, 154, 255 }, whiteSpace = "normal" }, refs.selfCharacterChoice,
                UI.Label { text = "仅查看国家的盟友地图视角，不获得操作权", fontSize = 12,
                    fontColor = { 185, 174, 154, 255 }, whiteSpace = "normal" }, refs.selfViewChoice } } } }
    refs.selfPanelBox = UI.Panel {
        width = "92%", maxWidth = 600, height = "96%", padding = 12, gap = 8,
        backgroundColor = { 29, 27, 24, 255 }, borderWidth = 1, borderColor = { 121, 101, 65, 230 }, borderRadius = 8,
        pointerEvents = "auto", onClick = function() end,
        children = {
            UI.Panel { width = "100%", flexDirection = "row", justifyContent = "space-between", alignItems = "center",
                children = { refs.selfNationName, refs.selfCloseBtn } },
            UI.Divider { color = { 121, 101, 65, 180 }, thickness = 1 },
            refs.selfScroll,
        },
    }
    refs.selfPanel = UI.Panel {
        position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        justifyContent = "center", alignItems = "center", backgroundColor = { 0, 0, 0, 70 },
        pointerEvents = "auto", onClick = function() gameUI.hideSelfPanel() end,
        children = { refs.selfPanelBox },
    }
    refs.selfPanel:Hide()
    return refs.selfPanel
end

function M.closeChoices(refs)
    if refs.selfCharacterChoice then refs.selfCharacterChoice:Close() end
    if refs.selfViewChoice then refs.selfViewChoice:Close() end
    if refs.familyWidgets and refs.familyWidgets.target then refs.familyWidgets.target:Close() end
    ProfessionPanel.closeChoices(refs)
    PersonSuccessionPanel.closeChoices(refs)
end

function M.refreshChoices(refs, gs)
    -- 读档/换人先清浮层，不能因旧下拉Open提前返回而保留上个人的选项。
    if refs.selfChoiceWorld ~= gs or refs.selfChoiceActorId ~= gs.playerCharacterId then
        M.closeChoices(refs)
        refs.selfChoiceWorld, refs.selfChoiceActorId = gs, gs.playerCharacterId
        refs.selfChoiceSignature = nil
    end
    -- 同人展开下拉不回填选项，不重置浮层滚动；关闭后才节流更新。
    if refs.selfCharacterChoice:IsOpen() or refs.selfViewChoice:IsOpen()
        or (refs.familyWidgets and refs.familyWidgets.target:IsOpen())
        or ProfessionPanel.isChoiceOpen(refs) or PersonSuccessionPanel.isChoiceOpen(refs) then return end
    local now = os.clock()
    if refs.selfChoiceSignature and now - refs.selfChoiceSignature < 1 then return end
    refs.selfChoiceSignature = now
    local people, countries = {}, {}
    for fid, f in pairs(gs.factions or {}) do
        countries[#countries + 1] = { value = fid, label = "仅查看：" .. (f.fullName or f.name or tostring(fid)) }
        for _, list in ipairs({ f.characters or {}, f.consorts or {} }) do
            for _, c in ipairs(list) do
                if c.alive ~= false then
                    people[#people + 1] = { value = c.id, label = (c.name or "?") .. " · " .. (f.name or "?") }
                end
            end
        end
    end
    table.sort(people, function(a, b) return a.value < b.value end)
    table.sort(countries, function(a, b) return a.value < b.value end)
    refs.selfUpdatingChoices = true
    refs.selfCharacterChoice:SetOptions(people)
    refs.selfCharacterChoice:SetValue(gs.playerCharacterId)
    refs.selfViewChoice:SetOptions(countries)
    refs.selfViewChoice:SetValue(gs.viewFactionId)
    refs.selfUpdatingChoices = false
end

function M.layout(refs, m)
    local f = m.factor
    refs.selfPanelBox:SetStyle({ maxWidth = m.contentW - 12 * f, padding = 12 * f, gap = 8 * f })
    refs.selfCloseBtn:SetStyle({ width = 72 * f, height = 48 * f, fontSize = 12 * f })
    refs.selfLeaderLine:SetFontSize(13 * f)
    refs.selfAttrLine:SetFontSize(11 * f)
    refs.selfTraitLine:SetFontSize(10 * f)
    ProfessionPanel.layout(refs, m)
    PersonSuccessionPanel.layout(refs, m)
end

return M
