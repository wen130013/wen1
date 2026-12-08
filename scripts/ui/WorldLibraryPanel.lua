-- WorldLibraryPanel.lua —— 世界库格子墙（2026-10-29）
--
-- 用户需求：
--   载入世界分三栏：全部 / 世界 / 地图
--   内容是一个个格子（像世界盒子），每格显示封面 + 名字 + 简介 + 大小 + 势力数 + 省份数
--   保存模式：点空白格新建，点已有格覆盖
--
-- 与「游戏存档」的区别见 WorldLibrary.lua 顶部注释。
--
-- ⚠️ 布局教训（2026-10-29 用户截图反馈"一堆空白"）：
--   初版用 UI.SimpleGrid + 直接在 ScrollView 里放网格 → 格子完全不渲染。
--   项目里没有别的 SimpleGrid 用法可参考（全仓只有这一处），
--   改用「ScrollView 里包一层定宽 Panel + flexWrap=wrap + 子项百分比宽度」，
--   这是 flexbox 的经典换行写法，不依赖 SimpleGrid 的测量逻辑。

local UI = require("urhox-libs/UI")
local WorldLibrary = require("save.WorldLibrary")
local MapPack = require("data.MapPack")

local Panel = {}

local BG     = { 18, 22, 34, 245 }
local BORDER = { 150, 120, 70, 220 }
local GOLD   = { 255, 200, 50, 255 }
local TEXT   = { 235, 232, 225, 255 }
local DIM    = { 170, 178, 195, 210 }
local CARD   = { 34, 40, 56, 235 }
local CARD_H = { 52, 62, 84, 245 }

--- 格子总数（用户要求固定 12 格：已用的显示数据，剩下补空位）
local SLOT_COUNT = 12

local current = nil

local function close()
    if current and current.parent then
        current.parent:RemoveChild(current)
    end
    current = nil
end
Panel.close = close

--- 三栏过滤
---   all    = 全部
---   world  = 世界（有地形 + 省份，即运行时生成的世界）
---   map    = 地图（基于内置地图包，如 eu4/world）
---@param e table
---@param tab string
---@return boolean
local function matchTab(e, tab)
    if tab == "all" then return true end
    return (e.kind or "world") == tab
end

--- 打开世界库
--- @param opts table {
---   root = Widget, mode = "load"|"save",
---   onPick = function(id) end, onSave = function() end, onOverwrite = function(id) end
--- }
function Panel.show(opts)
    if current then return end
    opts = opts or {}
    local root = opts.root
    if not root then return end
    local mode = opts.mode or "load"
    local isSave = (mode == "save")

    -- ⚠️ 每次 rebuild 都要重新读，否则删除后列表还是旧的（2026-10-29 用户反馈"删了没用"）
    local allEntries = WorldLibrary.list()
    local activeTab = "all"

    -- 内容区容器（切 tab 时只重建它）
    -- ⚠️ 必须给固定像素宽度：ScrollView 内百分比宽度没有参照物，
    --    子项会按内容撑开 → 每行只能塞 2 个。见文件顶部布局教训。
    local CARD_W = 232
    local CONTENT_W = CARD_W * 3 + 10 * 2   -- 3 列 + 2 个 gap
    local contentHolder = UI.Panel {
        width = CONTENT_W, flexDirection = "column", gap = 10,
    }

    --- 通用弹框（手画遮罩，不用 UI.Modal/UI.Alert —— 项目里没有使用先例）
    --- 入参决定标题、正文和按钮。返回 dismiss 供调用方提前关闭。
    ---@param cfg table {
    ---  title string, body string,
    ---  primary table {text, danger?}, secondary table|nil {text},
    ---  onPrimary function, onSecondary function|nil, width number|nil
    --- }
    local function showDialog(cfg)
        local dialog
        local function dismiss()
            if dialog and dialog.parent then dialog.parent:RemoveChild(dialog) end
            dialog = nil
        end

        local function mkBtn(spec, isPrimary)
            -- danger 无论主次都是红色（用户要求：删除按钮要红）
            local bg, hov
            if spec.danger then
                bg = { 146, 58, 40, 235 }
                hov = { 176, 70, 48, 245 }
            elseif isPrimary then
                bg = { 62, 110, 84, 235 }
                hov = { 78, 132, 100, 245 }
            else
                bg = { 62, 66, 84, 230 }
                hov = { 84, 90, 112, 240 }
            end
            return UI.Button {
                text = spec.text, width = 96, height = 38, fontSize = 13,
                fontFamily = isPrimary and "gufeng" or nil,
                fontWeight = isPrimary and "bold" or nil,
                textColor = isPrimary and { 250, 234, 214, 255 } or TEXT,
                backgroundColor = bg,
                hoverBackgroundColor = hov,
                borderRadius = 8,
                onClick = function()
                    dismiss()
                    if isPrimary then
                        if cfg.onPrimary then cfg.onPrimary() end
                    elseif cfg.onSecondary then
                        cfg.onSecondary()
                    end
                end,
            }
        end

        local btns = {}
        if cfg.primary then btns[#btns + 1] = mkBtn(cfg.primary, true) end
        if cfg.secondary then btns[#btns + 1] = mkBtn(cfg.secondary, false) end

        local box = UI.Panel {
            width = cfg.width or 380, padding = 18, gap = 12,
            backgroundColor = { 28, 32, 46, 250 },
            borderRadius = 12, borderWidth = 1, borderColor = BORDER,
            children = {
                UI.Label { text = cfg.title, fontSize = 17, fontWeight = "bold", fontColor = GOLD },
                UI.Label {
                    text = cfg.body, fontSize = 12, fontColor = TEXT, whiteSpace = "normal",
                },
                UI.Panel {
                    flexDirection = "row", gap = 10, justifyContent = "flex-end", width = "100%",
                    children = btns,
                },
            },
        }

        dialog = UI.Panel {
            position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
            backgroundColor = { 0, 0, 0, 170 },
            alignItems = "center", justifyContent = "center",
            pointerEvents = "auto",
            children = { box },
        }
        root:AddChild(dialog)
        -- 2026-11-21：同 WorldGenPanel —— 立刻算布局，避免第一帧弹窗很小再撑开
        if UI.Layout then UI.Layout() end
        return dismiss
    end

    --- 覆盖确认框（保存模式下点已有格子）
    local function confirmOverwrite(entry, onYes)
        showDialog {
            title = "覆盖这个世界？",
            body = string.format("「%s」原来的地图和势力布局会被当前世界替换，无法撤销。",
                entry.name or entry.id),
            primary = { text = "覆盖", danger = true },
            secondary = { text = "取消" },
            onPrimary = onYes,
        }
    end

    -- 前向声明：showEntryMenu 里删完要重建列表，但 rebuild 定义在后面
    ---@type fun()|nil
    local rebuild

    --- 格子操作框（载入模式下点已有格子）：左「载入」右「删除」
    local function showEntryMenu(entry, onLoad)
        showDialog {
            title = entry.name or entry.id,
            body = string.format("%d×%d · %d 势力 · %d 省",
                entry.width or 0, entry.height or 0,
                entry.factionCount or 0, entry.provinceCount or 0),
            primary = { text = "载入" },
            secondary = { text = "删除", danger = true },
            onPrimary = onLoad,
            onSecondary = function()
                -- 删除前再确认一次
                showDialog {
                    title = "确认删除？",
                    body = string.format("「%s」会被永久删除，无法恢复。",
                        entry.name or entry.id),
                    primary = { text = "确认删除", danger = true },
                    secondary = { text = "取消" },
                    onPrimary = function()
                        WorldLibrary.delete(entry.id)
                        rebuild()
                    end,
                }
            end,
        }
    end

    --- 内置地图卡（2026-10-29）：地图栏前两格，显示名 + 尺寸 + 省份数
    --- 点它 = 切换到这张地图（载入模式）；保存模式不显示这张卡
    ---@param mm table { id, name, entry }
    local function makeBuiltinCard(mm)
        local e = mm.entry or {}
        local metaText = string.format("%d×%d · 内置",
            e.MAP_W or 0, e.MAP_H or 0)

        -- ⚠️ 2026-11-21：不要给内置地图卡加封面。
        --   试过直接引用地图包的整图底图（map_neutral.png / map_terrain.jpg），
        --   结果点「载入世界」时四张全尺寸底图（5640×3840 / 9600×3840 / 5600×4160）
        --   一起进内存，浏览器直接 OOM 并重载页面（日志：连续 3 次 OOM + Start() 重启）。
        --   用户拍板：干脆不要封面，保持原样。
        return UI.Button {
            width = CARD_W, height = 150,
            padding = 8, borderRadius = 10,
            flexDirection = "column", alignItems = "flex-start", justifyContent = "flex-start", gap = 2,
            backgroundColor = { 40, 48, 66, 240 },
            hoverBackgroundColor = { 56, 68, 92, 250 },
            borderWidth = 1, borderColor = BORDER,
            children = {
                UI.Label { text = mm.name, fontSize = 13, fontWeight = "bold",
                           fontColor = GOLD, whiteSpace = "normal" },
                UI.Label { text = "游戏内置地图", fontSize = 10, fontColor = DIM,
                           whiteSpace = "normal" },
                UI.Panel { flexGrow = 1 },
                UI.Label { text = metaText, fontSize = 10, fontColor = TEXT },
            },
            onClick = function()
                if isSave then return end       -- 保存模式不处理内置地图
                showDialog {
                    title = mm.name,
                    body = string.format("%d×%d · 游戏内置地图\n切换到这张地图会清空当前未保存的编辑。",
                        e.MAP_W or 0, e.MAP_H or 0),
                    primary = { text = "切换" },
                    secondary = { text = "删除", danger = true },
                    onPrimary = function()
                        close()
                        if opts.onPickBuiltin then opts.onPickBuiltin(mm.id) end
                    end,
                    onSecondary = function()
                        showDialog {
                            title = "确认删除这张地图？",
                            body = string.format(
                                "「%s」会从列表里移除。\n之后可以在「模组」里重新下载回来。", mm.name),
                            primary = { text = "确认删除", danger = true },
                            secondary = { text = "取消" },
                            onPrimary = function()
                                local okD, reason = MapPack.disable(mm.id)
                                if okD then
                                    rebuild()
                                else
                                    showDialog {
                                        title = "无法删除",
                                        body = tostring(reason or "未知原因"),
                                        primary = { text = "知道了" },
                                    }
                                end
                            end,
                        }
                    end,
                }
            end,
        }
    end

    --- 造一张卡片
    ---@param e table|nil
    local function makeCard(e)
        local title, desc, metaText
        if e then
            title = e.name or ("世界 " .. tostring(e.id))
            -- 用户明确要求：格子里不要「世界·旧大陆」这种字样，
            -- 只显示玩家自己写的简介（没写就留空）
            desc = (e.desc and e.desc ~= "") and e.desc or ""
            metaText = string.format("%d×%d · %d 势力 · %d 省",
                e.width or 0, e.height or 0, e.factionCount or 0, e.provinceCount or 0)
        else
            -- 空位：保存模式可点新建，载入模式不可点
            if isSave then
                title = "＋ 存到新格子"
                desc = "点这里新建一个世界存档"
            else
                title = "空"
                desc = ""
            end
            metaText = ""
        end

        -- 空位在载入模式下是灰的、不可点
        local isEmpty = (e == nil)
        local dimEmpty = isEmpty and not isSave
        local bgColor = dimEmpty and { 26, 30, 42, 200 } or CARD
        local hoverColor = dimEmpty and { 26, 30, 42, 200 } or CARD_H
        local titleColor = dimEmpty and { 110, 118, 136, 255 } or GOLD

        -- 固定像素宽度（ScrollView 内百分比无参照物）
        -- ⚠️ 2026-11-21 用户要求：**不要封面**（保存的世界也不要）。
        --   之前保存世界会生成 240×120 缩略图并在这里当背景画，
        --   现在整个去掉，格子只显示文字。
        return UI.Button {
            width = CARD_W, height = 150,
            padding = 8, borderRadius = 10,
            flexDirection = "column", alignItems = "flex-start", justifyContent = "flex-start", gap = 2,
            backgroundColor = bgColor,
            hoverBackgroundColor = hoverColor,
            borderWidth = 1, borderColor = BORDER,
            children = {
                UI.Label { text = title, fontSize = 13, fontWeight = "bold",
                           fontColor = titleColor, whiteSpace = "normal" },
                UI.Label { text = desc, fontSize = 10, fontColor = DIM,
                           whiteSpace = "normal", maxLines = 2 },
                UI.Panel { flexGrow = 1 },
                UI.Label { text = metaText, fontSize = 10, fontColor = TEXT },
            },
            onClick = function()
                if isSave then
                    if e then
                        -- 已有格子：先确认，避免误覆盖
                        confirmOverwrite(e, function()
                            if opts.onOverwrite then opts.onOverwrite(e.id) end
                        end)
                    elseif opts.onSave then
                        opts.onSave()
                    end
                else
                    -- 载入模式：空位不可点；已有格子先弹操作框（载入 / 删除），
                    -- 不直接载入（2026-10-29 用户要求）
                    if not e then return end
                    showEntryMenu(e, function()
                        close()
                        if opts.onPick then opts.onPick(e.id) end
                    end)
                end
            end,
        }
    end


    --- 重建内容区
    rebuild = function()
        -- 重新拉一次数据，删/存之后列表才会更新
        allEntries = WorldLibrary.list()
        -- 清空
        local kids = contentHolder.children or contentHolder:GetChildren()
        if kids then
            for i = #kids, 1, -1 do
                contentHolder:RemoveChild(kids[i])
            end
        end

        -- 固定 12 格（2026-10-29 用户要求）：
        --   已用的格子显示数据，剩下的补空位。
        --   空位在「保存」模式下可点 = 新建；
        --   在「载入」模式下不可点（灰掉），因为载入不能凭空造一个世界。
        local cards = {}
        local used = 0

        -- 「地图」栏 / 「全部」栏的前排：先放游戏内置的地图
        -- （2026-10-29 用户要求：内置地图就放地图栏前几个格子，可以删除）
        -- 2026-11-14：地图已改成**数据模组**（100010 旧大陆 / 100011 新世界），
        --   这里不再写死 id 列表 —— 直接取 MapPack 的可用列表，
        --   模组里关掉的地图天然不会出现（isDisabled 已接模组开关）。
        if activeTab == "all" or activeTab == "map" then
            for _, mm in ipairs(MapPack.listAvailable()) do
                cards[#cards + 1] = makeBuiltinCard(mm)
                used = used + 1
            end
        end

        for _, e in ipairs(allEntries) do
            if matchTab(e, activeTab) then
                cards[#cards + 1] = makeCard(e)
                used = used + 1
            end
        end
        -- 补空位到 12 格。若已用超过 12，不再补（多出来的照常显示）
        local empties = math.max(0, SLOT_COUNT - used)
        for _ = 1, empties do
            cards[#cards + 1] = makeCard(nil)
        end

        -- flexbox 换行容器（不依赖 SimpleGrid）
        local wrap = UI.Panel {
            width = CONTENT_W,
            flexDirection = "row",
            flexWrap = "wrap",
            gap = 10,
            children = cards,
        }
        contentHolder:AddChild(wrap)
    end

    -- 三个标签（2026-10-29 用户明确）：
    --   全部 / 世界 / 地图 是**分栏**；
    --   「旧大陆 / 新世界」是**格子里的内容属性**，不是分栏。
    local tabs = UI.Tabs {
        tabs = {
            { id = "all",   label = "全部" },
            { id = "world", label = "世界" },
            { id = "map",   label = "地图" },
        },
        activeTab = "all",
        variant = "line",
        tabHeight = 36,
        width = "100%",
        onChange = function(_, id)
            activeTab = tostring(id)
            rebuild()
        end,
    }

    local titleText = isSave and "保存世界" or "载入世界"
    local hintText = isSave
        and "点「＋ 存到新格子」新建；点已有格子会覆盖它。"
        or  "点格子载入（地图 + 势力布局）。这是世界模板，不是游戏进度存档。"

    local closeBtn = UI.Button {
        text = "×", width = 30, height = 30, fontSize = 16,
        textColor = TEXT, backgroundColor = { 0, 0, 0, 0 },
        hoverBackgroundColor = { 90, 50, 45, 200 },
        borderRadius = 6,
        onClick = function() close() end,
    }

    local body = UI.Panel {
        width = CONTENT_W + 60, height = 520,
        backgroundColor = BG,
        borderRadius = 12, borderWidth = 1, borderColor = BORDER,
        padding = 14, gap = 8,
        children = {
            UI.Panel {
                flexDirection = "row", alignItems = "center", width = "100%",
                children = {
                    UI.Label { text = titleText, fontSize = 20, flexGrow = 1,
                               fontFamily = "gufeng", fontWeight = "bold", fontColor = GOLD },
                    closeBtn,
                },
            },
            UI.Divider { color = { 110, 82, 50, 160 }, thickness = 1 },
            tabs,
            UI.ScrollView {
                width = "100%", flexGrow = 1, flexBasis = 0,
                scrollY = true, scrollX = false, showScrollbar = true,
                children = { contentHolder },
            },
            UI.Label {
                text = hintText, fontSize = 10, width = "100%",
                whiteSpace = "normal", fontColor = DIM,
            },
        },
    }

    rebuild()

    local overlay = UI.Panel {
        id = "worldLibOverlay",
        position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 150 },
        alignItems = "center", justifyContent = "center",
        pointerEvents = "auto",
        children = { body },
    }
    root:AddChild(overlay)
    current = overlay

end

return Panel
