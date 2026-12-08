-- MissingDepsDialog.lua —— 进游戏前的缺依赖提示（2026-10-29）
--
-- 用户要求：进游戏时如果缺前置模组 / 地图，要弹提示，三个按钮：
--   ① 下载（自动补齐）
--   ② 强行进入（不管缺失，直接开局）
--   ③ 退出（回主菜单）
--
-- 检查两类：
--   - 地图包：当前激活的地图被「载入界面 → 删除」禁用了
--   - 模组前置：已启用模组的 dependencies 里有缺失的

local UI = require("urhox-libs/UI")

local M = {}

local BG     = { 22, 26, 38, 250 }
local BORDER = { 150, 120, 70, 220 }
local GOLD   = { 255, 200, 50, 255 }
local TEXT   = { 235, 232, 225, 255 }
local DIM    = { 170, 178, 195, 210 }

--- 收集当前缺失项
--- @return table { maps = table[], mods = table[], isEmpty = boolean }
function M.collect()
    local out = { maps = {}, mods = {} }

    -- ① 地图：当前激活的包被禁用了
    local okMP, MapPack = pcall(require, "data.MapPack")
    if okMP and MapPack then
        local id = MapPack.activeId
        if id and MapPack.isDisabled and MapPack.isDisabled(id) then
            local name = id
            local p = MapPack.registry and MapPack.registry[id]
            if p and p.name then name = tostring(p.name) end
            out.maps[#out.maps + 1] = { id = id, name = name }
        end
    end

    -- ② 模组前置：只看**已启用**的模组
    local okMM, MM = pcall(require, "mods.ModManager")
    if okMM and MM then
        for _, m in ipairs(MM.listMods()) do
            if MM.isEnabled(m.id) then
                for _, miss in ipairs(MM.missingDeps(m) or {}) do
                    out.mods[#out.mods + 1] = miss
                end
            end
        end
    end

    out.isEmpty = (#out.maps == 0 and #out.mods == 0)
    return out
end

--- 尝试补齐（下载/恢复）
--- @param missing table collect() 的返回值
--- @return integer fixed 成功补上的数量
function M.tryFix(missing)
    local fixed = 0
    local okMP, MapPack = pcall(require, "data.MapPack")
    if okMP and MapPack then
        for _, m in ipairs(missing.maps or {}) do
            if MapPack.enable(m.id) then fixed = fixed + 1 end
        end
    end
    -- 模组本体没有"下载"能力（没有远程源），这里只能提示玩家去模组面板手动启用。
    -- 外部模组文件缺失时，无法凭空造出来。
    return fixed
end

--- 通用二次确认框（2026-10-29）
--- @param cfg table { root=Widget, title=string, body=string,
---                     primaryText=string, primaryDanger=boolean, onPrimary=function() }
function M.confirm(cfg)
    cfg = cfg or {}
    local root = cfg.root
    if not root then
        if cfg.onPrimary then cfg.onPrimary() end
        return
    end

    local dialog
    local function dismiss()
        if dialog and dialog.parent then dialog.parent:RemoveChild(dialog) end
        dialog = nil
    end

    local function btn(text, danger, primary, fn)
        local bg, hov
        if danger then
            bg, hov = { 146, 58, 40, 235 }, { 176, 70, 48, 245 }
        elseif primary then
            bg, hov = { 62, 110, 84, 235 }, { 78, 132, 100, 245 }
        else
            bg, hov = { 62, 66, 84, 230 }, { 84, 90, 112, 240 }
        end
        return UI.Button {
            text = text, width = 120, height = 40, fontSize = 13,
            fontFamily = "gufeng", fontWeight = "bold",
            textColor = { 250, 234, 214, 255 },
            backgroundColor = bg, hoverBackgroundColor = hov,
            borderRadius = 8,
            onClick = function() dismiss(); fn() end,
        }
    end

    local box = UI.Panel {
        width = 480, padding = 20, gap = 14,
        backgroundColor = BG,
        borderRadius = 12, borderWidth = 1, borderColor = BORDER,
        children = {
            UI.Label { text = cfg.title or "确认", fontSize = 17, fontWeight = "bold", fontColor = GOLD },
            UI.Label {
                text = cfg.body or "", fontSize = 12, fontColor = TEXT, whiteSpace = "normal",
            },
            UI.Panel {
                flexDirection = "row", gap = 10, justifyContent = "flex-end", width = "100%",
                children = {
                    btn("取消", false, false, function() end),
                    btn(cfg.primaryText or "确定", cfg.primaryDanger == true, cfg.primaryDanger ~= true,
                        function() if cfg.onPrimary then cfg.onPrimary() end end),
                },
            },
        },
    }

    dialog = UI.Panel {
        position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 190 },
        alignItems = "center", justifyContent = "center",
        pointerEvents = "auto",
        children = { box },
    }
    root:AddChild(dialog)
end

--- 弹提示框
--- @param opts table { root = Widget, missing = table, onProceed = function(), onExit = function() }
function M.show(opts)
    opts = opts or {}
    local root = opts.root
    local missing = opts.missing or M.collect()
    if missing.isEmpty then
        -- 没缺东西：正常放行
        if opts.onProceed then opts.onProceed() end
        return
    end
    if not root then
        -- ⚠️ 缺东西但 UI 根还没建好（主菜单尚未组装）→ 不能静默放行！
        --    2026-10-29 实测踩到：之前这里直接 onProceed，导致缺地图却直接进了游戏。
        --    做法：存进待处理队列，由 mark 每次 Update 检查一次。
        print("[MissingDeps] ⚠️ UI 根未就绪，已排队等待")
        M._pending = M._pending or {}
        M._pending[#M._pending + 1] = { missing = missing, opts = opts }
        return
    end
    M._showNow(root, missing, opts)
end

--- 每帧检查待处理队列（由主循环调用）
--- @param getRoot fun(): Widget|nil
function M.tick(getRoot)
    local pending = M._pending
    if not pending or #pending == 0 then return end
    local root = getRoot and getRoot() or nil
    if not root then return end
    local item = pending[1]
    table.remove(pending, 1)
    M._showNow(root, item.missing, item.opts)
end

--- 立即弹框（root 已就绪时走这里）
--- @param root Widget
--- @param missing table
--- @param opts table
function M._showNow(root, missing, opts)

    local lines = {}
    for _, m in ipairs(missing.maps or {}) do
        lines[#lines + 1] = string.format("· 缺少地图「%s」", m.name or m.id)
    end
    for _, m in ipairs(missing.mods or {}) do
        lines[#lines + 1] = string.format("· 「%s」缺少前置模组 %s",
            tostring(m.forName or "?"), tostring(m.id))
    end

    local bodyText = table.concat(lines, "\n")
    local canAuto = #(missing.maps or {}) > 0   -- 只有地图能自动恢复

    local dialog
    local function dismiss()
        if dialog and dialog.parent then dialog.parent:RemoveChild(dialog) end
        dialog = nil
    end

    local function mkBtn(text, isPrimary, danger, fn)
        local bg, hov
        if danger then
            bg, hov = { 146, 58, 40, 235 }, { 176, 70, 48, 245 }
        elseif isPrimary then
            bg, hov = { 62, 110, 84, 235 }, { 78, 132, 100, 245 }
        else
            bg, hov = { 62, 66, 84, 230 }, { 84, 90, 112, 240 }
        end
        return UI.Button {
            text = text, flexGrow = 1, height = 42, fontSize = 13,
            fontFamily = "gufeng", fontWeight = "bold",
            textColor = { 250, 234, 214, 255 },
            backgroundColor = bg, hoverBackgroundColor = hov,
            borderRadius = 8,
            onClick = function()
                dismiss()
                fn()
            end,
        }
    end

    -- 按钮顺序（2026-10-29 用户要求）：强行进入在左，下载补齐在右，退出居中
    local btns = {}
    btns[#btns + 1] = mkBtn("强行进入", false, false, function()
        -- 二次确认（用户要求：强行进入也要确认）
        M.confirm({
            root = root,
            title = "确定强行进入？",
            body = "缺少的前置内容不会自动补齐。\n"
                .. "地图可能显示不全，依赖它的模组也可能出错。\n"
                .. "确定要跳过检查直接进入游戏吗？",
            primaryText = "仍然进入",
            primaryDanger = true,
            onPrimary = function()
                if opts.onProceed then opts.onProceed() end
            end,
        })
    end)
    btns[#btns + 1] = mkBtn("退出", false, true, function()
        if opts.onExit then opts.onExit() end
    end)
    btns[#btns + 1] = mkBtn("下载补齐", true, false, function()
        -- 二次确认（用户要求：补全模组也要确认）
        local bodyLines = {}
        if #(missing.maps or {}) > 0 then
            bodyLines[#bodyLines + 1] = "将自动恢复 " .. #missing.maps .. " 张地图。"
        end
        if #(missing.mods or {}) > 0 then
            bodyLines[#bodyLines + 1] =
                "有 " .. #missing.mods .. " 个模组缺少前置，需要你到「模组」面板手动启用（不能自动下载）。"
        end
        M.confirm({
            root = root,
            title = "确定下载补齐？",
            body = table.concat(bodyLines, "\n"),
            primaryText = "开始补齐",
            primaryDanger = false,
            onPrimary = function()
                if canAuto then M.tryFix(missing) end
                -- 补齐后重新检查；还有缺就再提示，没了就继续
                local again = M.collect()
                if again.isEmpty then
                    if opts.onProceed then opts.onProceed() end
                else
                    M.show({ root = root, missing = again,
                             onProceed = opts.onProceed, onExit = opts.onExit })
                end
            end,
        })
    end)

    local box = UI.Panel {
        width = 520, padding = 20, gap = 14,
        backgroundColor = BG,
        borderRadius = 12, borderWidth = 1, borderColor = BORDER,
        children = {
            UI.Label { text = "缺少前置内容", fontSize = 19, fontWeight = "bold", fontColor = GOLD },
            UI.Label {
                text = bodyText, fontSize = 12, fontColor = TEXT, whiteSpace = "normal",
            },
            UI.Label {
                text = canAuto
                    and "「下载补齐」会自动恢复缺少的地图；缺少的模组仍需到「模组」面板手动启用。\n"
                        .. "「强行进入」会跳过检查直接开局，可能导致地图显示不全或模组出错。"
                    or  "缺少的模组需要到「模组」面板手动启用，游戏内无法自动下载。\n"
                        .. "「强行进入」会跳过检查直接开局，可能导致模组出错。",
                fontSize = 10, fontColor = DIM, whiteSpace = "normal",
            },
            UI.Panel {
                flexDirection = "row", gap = 10, width = "100%",
                children = btns,
            },
        },
    }

    dialog = UI.Panel {
        position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 190 },
        alignItems = "center", justifyContent = "center",
        pointerEvents = "auto",
        children = { box },
    }
    root:AddChild(dialog)
end

return M
