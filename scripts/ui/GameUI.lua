-- ============================================================================
-- GameUI.lua — 春秋霸业 游戏 UI 覆盖层（手机版 v2）
--
-- 布局（手机优先，2026-08-29 定稿；2026-08-31 时间区改为大筐+中文档名，排行/日志按钮暂移除）：
--   顶部    ：资源条（国家名、金/粟/兵力/名声、时间大筐、速度档、设置）
--   右侧    ：省份面板（信息 + 操作按钮：征兵/调军/宣战）
--   右下角  ：战争列表（每场战争一条：敌方名 + 战争分数条，绿=优 红=劣）
--   弹窗    ：排行榜、外交、日志（半透明遮罩 + 居中窗口）
--   消息    ：不再常驻屏幕（解决挡地图问题），全部进日志面板
-- ============================================================================

local UI = require("urhox-libs/UI")
local WarSystem = require("systems.WarSystem")
local GameConfig = require("config.GameConfig")
local PolicySystem = require("systems.PolicySystem")
local EconomySystem = require("systems.EconomySystem")
local MusicManager = require("audio.MusicManager")
local Emblem = require("ui.Emblem")
local NavigationHUD = require("ui.NavigationHUD")
local BuildingsPanel = require("ui.panels.BuildingsPanel")
local LocalFinancePanel = require("ui.panels.LocalFinancePanel")
-- 郡守/刺史面板（2026-10-22）：模块级引用，供 show/hide 用
local commanderyPanelModule = require("ui.panels.CommanderyPanel")
local LocalFinance = require("systems.LocalFinance")
local PlayerContext = require("core.PlayerContext")
local StartPreparation = require("core.StartPreparation")

local GameUI = {}

-- ============================================================
-- Style Constants
-- ============================================================
-- 游戏内主界面调色板（2026-10-25 换肤）
--   取值与 ui/UISkin.lua 的同一套参考图一致：深墨青底 + 暗金线 + 亮金字。
--   ⚠️ 这里和 UISkin 是两份，因为主界面面板用 refs 直接取色（不走 UISkin.button）；
--      换色时两处都要改，否则主菜单变了、局内没变（这次就是这么发现的）。
local COLORS = {
    bgDark          = { 33, 42, 50, 230 },      -- 深墨青（同 UISkin.panelBg）
    bgPanel         = { 33, 42, 50, 240 },
    border          = { 125, 110, 84, 190 },    -- 暗金线（同 UISkin.panelBorder）
    textPrimary     = { 235, 228, 212, 255 },   -- 骨白（比纯白柔和）
    textSecondary   = { 168, 174, 180, 205 },
    gold            = { 244, 205, 135, 255 },   -- 亮金字（同 UISkin.gold）
    food            = { 132, 190, 108, 255 },   -- 粮草绿（降饱和，融入墨青）
    population      = { 126, 186, 178, 255 },   -- 人口青
    army            = { 198, 122, 112, 255 },   -- 兵力红（降饱和）
    prestige        = { 198, 172, 214, 255 },   -- 威望紫（降饱和）
    stability       = { 116, 162, 200, 255 },   -- 稳定蓝
    btnDefault      = { 36, 45, 52, 235 },      -- 按钮底（同 UISkin.lacquer）
    btnHover        = { 45, 55, 62, 245 },      -- 同 UISkin.lacquerHover
    btnDanger       = { 138, 62, 54, 235 },     -- 危险（降饱和朱）
    btnDangerHover  = { 162, 76, 66, 245 },
    btnSuccess      = { 62, 118, 82, 235 },     -- 成功（降饱和）
    btnSuccessHover = { 76, 140, 98, 245 },
    relEnemy        = { 198, 92, 82, 255 },
    relNeutral      = { 198, 178, 106, 255 },
    relFriendly     = { 108, 168, 108, 255 },
    stabilityFill   = { 116, 162, 200, 255 },
    transparent     = { 0, 0, 0, 0 },
    msgBg           = { 28, 36, 43, 185 },      -- 消息底（同面板深一档）
    warGood         = { 108, 190, 118, 255 },
    warBad          = { 212, 96, 82, 255 },
}

-- 速度档位按钮配色（2026-10-25 换肤：跟随深墨青 + 暗金）
local SPEED_BTN_NORMAL = {
    bg      = { 36, 45, 52, 255 },
    hover   = { 48, 58, 66, 255 },
    pressed = { 28, 36, 43, 255 },
    border  = { 125, 110, 84, 180 },
}
local SPEED_BTN_ACTIVE = {
    bg       = { 244, 205, 135, 255 },
    hover    = { 252, 218, 158, 255 },
    pressed  = { 220, 182, 116, 255 },
    textColor = { 26, 35, 43, 255 },
}
-- 页签（朝廷的「官员/后宫」这种）用的是木牌底图，只能靠**字色**区分选中：
--   选中 = 金色字，未选中 = 灰字（2026-09-16）
local TAB_TEXT_ACTIVE = { 244, 205, 135, 255 }
local TAB_TEXT_IDLE   = { 150, 146, 138, 255 }

local SEASON_ICONS = {
    ["春"] = "🌸",
    ["夏"] = "☀️",
    ["秋"] = "🍂",
    ["冬"] = "❄️",
}

-- ============================================================
-- Internal widget references (populated in create)
-- ============================================================
local refs = {}

-- ============================================================
-- Helper: styled button（手机触控区按实际缩放保持 ≥48px）
-- ============================================================
local function SmallButton(label, onClick, opts)
    opts = opts or {}
    if label == "X" or label == "×" or label == "✕" then
        local f = graphics:GetDPR() / math.max(0.01, UI.GetScale())
        return UI.Button {
            id = opts.id, text = "关闭", width = 72 * f, height = 48 * f,
            fontSize = 12 * f, flexShrink = 0, padding = 0,
            textColor = { 238, 223, 192, 255 },
            backgroundColor = { 50, 43, 34, 255 },
            hoverBackgroundColor = { 78, 63, 42, 255 },
            pressedBackgroundColor = { 99, 75, 42, 255 },
            borderRadius = 6, borderWidth = 1, borderColor = { 144, 116, 69, 220 },
            onClick = onClick,
        }
    end
    local touch = NavigationHUD.touchSize(48)
    opts.height = math.max(opts.height or 36, touch)
    if type(opts.width) == "number" then opts.width = math.max(opts.width, touch) end
    -- ⚔️ emoji 在部分设备回退成白色叉：换成双剑交叉图标（路径在 GameConfig.Icons，可改）
    local icon = opts.icon
    if label:find("⚔") then
        local ic = GameConfig.Icons and GameConfig.Icons.battle
        ---@type string|nil
        local icPath = nil
        if type(ic) == "table" then
            icPath = ic.path
        elseif type(ic) == "string" then
            icPath = ic
        end
        icon = icon or icPath or "image/icon_war_双剑交叉.png"
        label = label:gsub("⚔️", ""):gsub("⚔", "")
        label = label:gsub("^%s+", ""):gsub("%s+$", "")
    end
    -- 其他没有对应图标的 emoji（🚩 / 🏜️ 等）在部分设备回退成"☒"方框 → 一律剥掉，只留文字
    --   （2026-09-17 用户截图："调军/化为沙漠 的图标是空框"）
    label = label:gsub("🚩", ""):gsub("🏜️", ""):gsub("🏜", "")
    label = label:gsub("^%s+", ""):gsub("%s+$", "")
    local bg = opts.bg or COLORS.btnDefault
    local hoverBg = opts.hoverBg or COLORS.btnHover
    -- 皮肤（2026-09-16 用户："按钮太丑，风格得和我们相符"）：
    --   统一用全游戏的"金漆木牌"九宫格底图（这里原来铺的是羊皮纸，小按钮上很土）
    local UISkin = require("ui.UISkin")
    local skinImg = UISkin.BUTTON_IMAGE
    local skinSlice = UISkin.BUTTON_SLICE
    local textColor = opts.textColor or UISkin.button("normal").textColor
    local w = opts.width or nil
    local fontSize = opts.fontSize or 13
    if icon then
        return UI.Button {
            id = opts.id,   -- 可选：给离屏测试用 UI.FindById 点它
            fontSize = fontSize,
            backgroundColor = bg,
            hoverBackgroundColor = hoverBg,
            pressedBackgroundColor = hoverBg,
            backgroundImage = skinImg,
            backgroundSlice = skinSlice,
            hoverBackgroundImageOpacity = 1.0,
            pressedBackgroundImageOpacity = 0.72,
            borderRadius = 6,
            borderWidth = opts.borderWidth,
            borderColor = opts.borderColor,
            height = opts.height or 36,
            width = w,
            flexGrow = opts.flexGrow,
            flexBasis = opts.flexBasis,
            onClick = onClick,
            children = {
                UI.Panel {
                    flexDirection = "row", alignItems = "center", justifyContent = "center",
                    width = "100%", height = "100%", gap = 5,
                    children = {
                        UI.Panel {
                            width = opts.iconSize or 18, height = opts.iconSize or 18,
                            backgroundImage = icon, backgroundFit = "contain",
                        },
                        UI.Label { text = label, fontSize = fontSize, fontColor = textColor,
                                   fontWeight = "bold",
                                   width = ((utf8 and utf8.len(label)) or #label) * (fontSize + 2) + 12 },
                    },
                },
            },
        }
    end
    return UI.Button {
        id = opts.id,   -- 可选：给离屏测试用 UI.FindById 点它
        text = label,
        fontSize = fontSize,
        textColor = textColor,
        backgroundColor = bg,
        hoverBackgroundColor = hoverBg,
        pressedBackgroundColor = hoverBg,
        backgroundImage = skinImg,
        backgroundSlice = skinSlice,
        hoverBackgroundImageOpacity = 1.0,
        pressedBackgroundImageOpacity = 0.72,
        borderRadius = 6,
        borderWidth = opts.borderWidth,
        borderColor = opts.borderColor,
        height = opts.height or 36,
        width = w,
        flexGrow = opts.flexGrow,
        flexBasis = opts.flexBasis,
        paddingHorizontal = opts.paddingH or 12,
        onClick = onClick,
    }
end

--- 国交行动按钮网格（外交面板 / 省份面板**共用** → 两处外观必然一致）
---   2026-09-16 用户："这些按钮的颜色为什么不同，而且它们的排列也有问题"
---   → ① 底色**统一**（不再按 kind 分红/绿/灰）
---     ② 按固定列数排成整齐网格；最后一行不足时用**同宽透明占位**补齐，保证列对齐
---@param acts table[] Interactions.ACTIONS 之类
---@param perRow number 每行几个
---@param idPrefix string 按钮 id 前缀（离屏测试用 UI.FindById 点它）
---@param onClick fun(act:table)
---@return Widget 一个纵向容器
local function buildActGrid(acts, perRow, idPrefix, onClick)
    local rows = {}
    ---@type Widget|nil
    local row = nil
    local count = 0
    for _, act in ipairs(acts) do
        if count % perRow == 0 then
            row = UI.Panel { flexDirection = "row", gap = 6, width = "100%", children = {} }
            rows[#rows + 1] = row
        end
        ---@type Widget
        local btn = SmallButton(act.name, function() onClick(act) end, {
            id = idPrefix .. act.id,
            fontSize = 11, height = 32, paddingH = 6,
            flexGrow = 1, flexBasis = 0,
        })
        row:AddChild(btn)
        count = count + 1
    end
    -- 补齐最后一行（占位块与按钮同宽 → 列对齐，看着才齐整）
    if perRow > 0 then
        while count % perRow ~= 0 do
            row:AddChild(UI.Panel { flexGrow = 1, flexBasis = 0 })
            count = count + 1
        end
    end
    return UI.Panel {
        width = "100%",
        flexDirection = "column",
        gap = 6,
        children = rows,
    }
end

-- 2026-09-16 删：createFactionRow / createRelationBar ——
--   用户："这些国家为什么还在" → 外交面板不再逐个列国家（操作走行动栏 + 地图点国家）

-- ============================================================
-- Helper: 数字格式化（万/亿缩写，防止大数字撑爆顶栏）
-- ============================================================
---@param v number
---@return string
local function fmtNum(v)
    v = math.floor(v or 0)
    -- 阈值分段的目的：**任何量级都塞得进定宽数值格**（STAT_VALUE_W = 42）
    --   最宽的串是「999.9万」「99999亿」≈41px；不会出现「1000.0万」这种 6 字符的爆宽串
    if v >= 1e12 then return string.format("%.0f亿", v / 1e8) end
    if v >= 1e8 then return string.format("%.1f亿", v / 1e8) end
    if v >= 1e7 then return string.format("%.2f亿", v / 1e8) end
    if v >= 1e4 then return string.format("%.1f万", v / 1e4) end
    return tostring(v)
end

-- ============================================================
-- Helper: 交战省的有效驻军（2026-10-11 M04）
-- ============================================================
-- 开战时 MilitarySystem 把 prov.garrison 置 0 —— 守军**转入** battle.def.size，
--   不是丢兵（战斗结束再回写）。所以面板/提示直接读 prov.garrison 会显示
--   「驻军: 0」「无驻军」，玩家以为守军凭空没了。
--   凡是"这个省现在有多少兵"的显示，都应经这里取数：战斗中 = 守方真实兵力。
---@param gameState table
---@param prov table|nil
---@return number 有效驻军
---@return table|nil 该省的战斗对象（战斗中有值）
local function effectiveGarrison(gameState, prov)
    if not prov then return 0, nil end
    local b = gameState and gameState.battles and gameState.battles[prov.id]
    if b and b.def then
        return b.def.size or 0, b
    end
    return prov.garrison or 0, nil
end

-- ============================================================
-- Helper: 资源项（完整文字标签 + 数值）
-- ============================================================
--- 数值格的**固定宽度**（2026-09-16 用户："这几个属性的增加会让按钮往左移动，给它腾出地方"）
---   数字变长（150 → 1200 → 2.2万）时，如果宽度是自适应的，整个右半栏会被顶得来回移动；
---   给数值留一块定宽的地方，顶栏就钉死了。
local STAT_VALUE_W = 42

local function StatItem(label, value, color, fontSize, onClick)
    return UI.Panel {
        flexDirection = "row",
        alignItems = "center",
        gap = 2,
        -- 点资源格 = 打开收支明细（2026-09-25，照 EU4：点顶栏资源看收支）
        pointerEvents = onClick and "auto" or nil,
        onClick = onClick,
        children = {
            UI.Label {
                text = label,
                fontSize = fontSize or 11,
                fontColor = color or COLORS.textPrimary,
                fontWeight = "bold",
            },
            UI.Label {
                text = tostring(value),
                fontSize = fontSize or 11,
                fontColor = color or COLORS.textPrimary,
                fontWeight = "bold",
                width = STAT_VALUE_W,   -- 定宽：数字变长不再顶动右边的按钮
                flexShrink = 0,
            },
        },
    }
end

-- ============================================================
-- 1) Top Bar（顶部资源条 + 功能按钮）
-- ============================================================
local function createTopBar(gameState, callbacks)
    local navigationCallbacks = {
        onPauseToggle = callbacks.onPauseToggle,
        onMenuToggle = function() GameUI.toggleNavigationMenu() end,
        onMenuClose = function() GameUI.hideNavigationMenu() end,
    }
    return NavigationHUD.create(refs, navigationCallbacks, function(key) GameUI.openNavigation(key) end)
end


-- ============================================================
-- 2) Province Info Panel（右侧：信息 + 操作）
-- ============================================================
local function createProvincePanel(gameState, callbacks)
    refs.provName = UI.Label {
        id = "provName",          -- 给离屏 SHOT_TAP 验证"面板标题=省名"用
        text = "---",
        fontSize = 16,
        fontColor = COLORS.gold,
        fontWeight = "bold",
    }
    refs.provTerrain = UI.Label {
        text = "地形: ---",
        fontSize = 12,
        fontColor = COLORS.textSecondary,
    }
    refs.provOwner = UI.Label {
        text = "领主: 无主",
        fontSize = 13,
        fontColor = COLORS.textPrimary,
    }
    refs.provPopulation = UI.Label {
        text = "人口: 0",
        fontSize = 12,
        fontColor = COLORS.textSecondary,
    }
    refs.provGarrison = UI.Label {
        text = "驻军: 0",
        fontSize = 12,
        fontColor = COLORS.army,
        fontWeight = "bold",
    }
    -- 「治安」行已删（2026-09-21 用户："这个治安有什么用，我觉得去掉它更好"）：
    --   province.stability 全项目**没有任何系统读**（只有被占领时被写成 30）→ 死数据，不留
    -- 换成**该省月产出**（同一次讨论拍板）：金/粮每月给多少，数据取 EconomySystem.getProvinceIncome
    refs.provIncome = UI.Label {
        text = "月产: ---",
        fontSize = 12,
        fontColor = { 226, 196, 120, 255 },
    }
    -- 产出明细（2026-10-25）：照 AoH3 的省份面板，把合计拆成分项
    refs.provIncomeDetail = UI.Label {
        id = "provIncomeDetail",
        text = "", fontSize = 10, whiteSpace = "normal", maxLines = 4,
        fontColor = { 170, 170, 170, 255 },
    }
    -- 建筑列表（2026-10-25）：直接列在面板里，不用再点「建筑与维护」才看得到
    refs.provBuildingList = UI.Label {
        id = "provBuildingList",
        text = "", fontSize = 10, whiteSpace = "normal", maxLines = 4,
        fontColor = { 150, 210, 150, 255 },
    }

    -- 民心（2026-11-06）：省级治安已取消，民心改由「驻军数量」直接驱动。
    --   派兵驻守 → 每月民心回升（每 1000 兵 +0.5，上限 +15）；战乱 → 回落。
    --   自然回升只在无驻军且非战时生效，且不越过中位。
    refs.provOrder = UI.Label {
        id = "provOrder",
        text = "民心: -- 驻军: --",
        fontSize = 12,
        fontColor = { 190, 200, 220, 255 },
    }
    refs.provOrderBtns = nil

    refs.provBuildingsBtn = SmallButton("建筑与维护", function()
        -- 固定入口读取当前选择，不捕获首次打开时的province副本。
        GameUI.openNavigation("buildings", refs.selectedProvinceId)
    end, { id = "provBuildingsBtn", width = "100%" })

    -- 操作按钮（动态显示/隐藏）
    -- 「⚔️ 征兵」已删（2026-09-21 用户："我们可以从军队这召唤士兵，所以说这里那个什么征兵没用啦"）：
    --   顶栏「军队」面板调的就是同一个 MilitarySystem.recruit，还能选数量/兵种/看成本 → 重复
    -- 「🚩 调军」按钮也已删（2026-09-23 用户："点击一个区块…左上角这个界面（应该）没有调军这个按钮"）：
    --   军队操作统一走**左下角的军队面板**（点自己的省自动弹，或点地图上的军队旗标），
    --   这里再放一个调军按钮属于重复入口。
    refs.btnMoveArmy = nil
    -- 2026-09-16 删：原来单独的「宣战」按钮 → 并入下面的"国交行动"栏（不然两个宣战）
    -- 2026-09-17 删：「化为沙漠 / 恢复土地」按钮 —— 用户："我为什么要把自己的国家变成沙漠？
    --   这应该是不存在的，取消掉这个"。底层 GameState.setWasteland 保留（编辑器/剧本仍可用）。
    refs.provActionHint = UI.Label {
        text = "",
        fontSize = 11,
        fontColor = COLORS.textSecondary,
        whiteSpace = "normal",   -- 窄面板：长提示要能折行，别被切掉
        maxLines = 2,
    }

    local closeBtn = SmallButton("X", function()
        GameUI.hideProvincePanel()
        -- 地图上的省份高亮一起熄灭（2026-09-23 用户："关闭详情（点叉号）…为什么这个区块还是发亮"）
        if GameUI.onClearMapHighlight then GameUI.onClearMapHighlight() end
    end, { width = 28, height = 28, paddingH = 0, fontSize = 13, bg = COLORS.transparent, hoverBg = { 80, 40, 40, 200 } })

    local headerRow = UI.Panel {
        flexDirection = "row",
        alignItems = "center",
        justifyContent = "space-between",
        width = "100%",
        children = {
            refs.provName,
            closeBtn,
        },
    }

    -- 操作行容器（内容动态更新）
    refs.provActions = UI.Panel {
        width = "100%",
        flexDirection = "row",
        flexWrap = "wrap",     -- 2026-09-17：面板宽 230，三个按钮一行放不下 → 自动换行（原来被裁掉）
        gap = 6,
        children = {},
    }

    -- 国交行动区（2026-09-16）：点**别国**省份时出现的一整排动作
    --   用户："点击别人的国家都会出现我和对方交流的，不管是什么暗杀对方的首领、
    --   或者间谍之类的，而不只是现在的宣战" → 内容先摆出来（未实现的点了给提示）
    refs.provInteractTitle = UI.Label {
        text = "◆ " .. (require("data.Interactions").LABEL or "国交行动"),
        fontSize = 12,
        fontColor = COLORS.gold,
        fontWeight = "bold",
    }
    refs.provInteractRows = UI.Panel {
        width = "100%",
        flexDirection = "column",
        gap = 5,
        children = {},
    }
    refs.provInteract = UI.Panel {
        width = "100%",
        flexDirection = "column",
        gap = 6,
        children = { refs.provInteractTitle, refs.provInteractRows },
    }
    refs.provInteract:Hide()

    -- 行动按钮：**建一次就够**（目标国读 refs.selectedOwnerId，随选中省份变）
    --   用和外交面板同一个网格函数 → 两处颜色/排列必然一致（2026-09-16）
    do
        local Interactions = require("data.Interactions")
        refs.provInteractRows:AddChild(buildActGrid(
            Interactions.visibleList(), 2, "provAct_",
            function(act)
                local target = refs.selectedOwnerId
                if not target then return end
                if callbacks.onInteraction then callbacks.onInteraction(act.id, target) end
            end))
    end

    refs.provincePanel = UI.Panel {
        position = "absolute",
        -- 左上角（2026-09-21 用户："这个不要在右上角，在左上角"）：原来是 right = 6；
        --   2026-10-05 起：待办摘要已下沉到 root 最底层 → 本面板必然盖住它（不用再靠 eventNoticeBar 顺序）
        top = 52,
        left = 6,
        width = 230,
        backgroundColor = COLORS.bgPanel,
        borderRadius = 8,
        borderWidth = 1,
        borderColor = COLORS.border,
        padding = 12,
        gap = 6,
        pointerEvents = "auto",
        children = {
            headerRow,
            refs.provTerrain,
            UI.Divider { color = COLORS.border, thickness = 1, spacing = 4 },
            refs.provOwner,
            refs.provPopulation,
            refs.provGarrison,
            refs.provOrder,          -- 民心 / 驻军（2026-11-06 治安取消）
            UI.Divider { color = COLORS.border, thickness = 1, spacing = 4 },
            refs.provIncome,
            refs.provIncomeDetail,
            refs.provBuildingList,
            refs.provBuildingsBtn,
            refs.provActions,
            refs.provInteract,     -- 国交行动按钮（仅"别国省份"时显示）
            refs.provActionHint,
        },
    }
    refs.provincePanel:Hide()

    return refs.provincePanel
end

-- ============================================================
-- 3) Ranking Panel（排行榜）
-- ============================================================
--- 计算排行榜数据
---@param gameState table
---@param dim string "territory" | "economy" | "military" | "prestige"
---@return table[] sortedFactions {id, name, color, value, isPlayer}
local function buildRanking(gameState, dim)
    local list = {}
    for fid, f in pairs(gameState.factions) do
        if f.alive ~= false and f.provinces and #f.provinces > 0 then
            local value = 0
            if dim == "territory" then
                value = #f.provinces
            elseif dim == "economy" then
                value = (f.gold or 0) + (f.food or 0) * 0.5
            elseif dim == "military" then
                value = f.armySize or 0
            elseif dim == "prestige" then
                value = f.prestige or 0
            end
            list[#list + 1] = {
                id = fid,
                name = f.name or ("势力#" .. fid),
                color = f.color or { 150, 150, 150, 255 },
                value = value,
                isPlayer = (fid == gameState.playerFactionId),
            }
        end
    end
    table.sort(list, function(a, b) return a.value > b.value end)
    return list
end

--- 显示排行榜
---@param gameState table
function GameUI.showRanking(gameState)
    if not refs.rankOverlay then return end
    local dim = refs.rankDim or "territory"
    local list = buildRanking(gameState, dim)

    refs.rankList:ClearChildren()
    for i = 1, math.min(20, #list) do
        local entry = list[i]
        local row = UI.Panel {
            width = "100%",
            flexDirection = "row",
            alignItems = "center",
            gap = 8,
            padding = 4,
            backgroundColor = entry.isPlayer and { 90, 75, 30, 180 } or nil,
            borderRadius = 4,
            children = {
                UI.Label {
                    text = tostring(i),
                    fontSize = 13,
                    width = 22,
                    fontColor = entry.isPlayer and COLORS.gold or COLORS.textSecondary,
                    fontWeight = "bold",
                },
                UI.Panel {
                    width = 10, height = 10,
                    borderRadius = 5,
                    backgroundColor = entry.color,
                },
                UI.Label {
                    text = entry.name,
                    fontSize = 13,
                    flexGrow = 1,
                    fontColor = entry.isPlayer and COLORS.gold or COLORS.textPrimary,
                    fontWeight = entry.isPlayer and "bold" or "normal",
                },
                UI.Label {
                    text = tostring(math.floor(entry.value)),
                    fontSize = 13,
                    fontColor = COLORS.textSecondary,
                },
            },
        }
        refs.rankList:AddChild(row)
    end

    refs.rankOverlay:Show()
end

function GameUI.hideRanking()
    if refs.rankOverlay then refs.rankOverlay:Hide() end
end

function GameUI.toggleRanking()
    if refs.rankOverlay and refs.rankOverlay:IsVisible() then
        GameUI.hideRanking()
    else
        GameUI.showRanking(refs.gameState)
    end
end

--- 天下国力榜（2026-09-26 拆到 ui/panels/RankingPanel.lua）
local RankingPanel = require("ui.panels.RankingPanel")
local function createRankingPanel()
    return RankingPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, gameState = refs.gameState,
    })
end

-- ============================================================
-- 3.6) Speed Menu（时间流速选择弹窗，2026-09-01）
-- ============================================================
function GameUI.toggleSpeedMenu()
    if refs.speedMenu and refs.speedMenu:IsVisible() then
        refs.speedMenu:Hide()
    else
        refs.speedMenu:Show()
    end
end

--- 时间流速弹窗（2026-09-26 拆到 ui/panels/SpeedMenu.lua）
local SpeedMenu = require("ui.panels.SpeedMenu")
local function createSpeedMenu(callbacks)
    return SpeedMenu.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, callbacks = callbacks,
    })
end

-- ============================================================
-- 3.55) 征召军队弹窗（2026-09-19 用户：研究右边加「军队」按钮）
--   数量：输入框 +「−/＋」按钮（任意数量，默认 100）
--   地区：点「选地区」→ 收起弹窗、到地图上点自己的省 → 自动弹回
--   资源不够：按能负担的数量生成（用户："要生成 100 个、资源不够就生成 80 个"）
-- ============================================================
refs.armyPickMode = false

--- 点 (x,y) 是否落在浮层面板上 —— 地图点击据此屏蔽"穿透"
---   （2026-09-19 用户："我点那个上面不会透过这个框直接点到后边的领土"）
---   坐标系：UI 事件坐标（base pixel），与 GetAbsoluteLayout 同系
---@param x number
---@param y number
---@return boolean
function GameUI.isPointOverPanel(x, y)
    local function hitPanel(w)
        if not w or not w:IsVisible() then return false end
        local l = w:GetAbsoluteLayout()
        if not l then return false end
        return x >= l.x and x <= l.x + l.w and y >= l.y and y <= l.y + l.h
    end
    -- ⚠️ 征召面板判的是**黑框本体** armyPanelBox，不是外壳 refs.armyPanel：
    --   外壳是 top/bottom=0 的全屏容器 → 拿它判 = 面板一开着**整块屏幕**都算"面板上"，
    --   地图点击全被吞（2026-09-21 用户："我点一个区块却没反应"）。
    --   外壳只用来问"开着没"（子节点的 IsVisible 不跟父级联动）
    if refs.armyPanel and refs.armyPanel:IsVisible() and hitPanel(refs.armyPanelBox) then return true end
    -- 左下角驻军/行军面板同理：点「调军 / 征募 / 解散」不能穿透去选省
    if refs.unitPanel and refs.unitPanel:IsVisible() and hitPanel(refs.unitPanelBox) then return true end
    -- 自身内家庭/职业操作同样只保护黑框，不能让全屏外壳吞掉框外地图。
    if refs.selfPanel and refs.selfPanel:IsVisible() and hitPanel(refs.selfPanelBox) then return true end
    if hitPanel(refs.topBar) or hitPanel(refs.navigation) or hitPanel(refs.provincePanel) then return true end
    if refs.techPanel and refs.techPanel:IsVisible() and hitPanel(refs.techPanelBody) then return true end
    if refs.buildingsPanel and refs.buildingsPanel:IsVisible() and refs.buildingsWidgets
        and hitPanel(refs.buildingsWidgets.box) then return true end
    if refs.localFinancePanel and refs.localFinancePanel:IsVisible() and refs.localFinanceWidgets
        and hitPanel(refs.localFinanceWidgets.box) then return true end
    if refs.commanderyPanel and refs.commanderyPanel:IsVisible() and refs.commanderyWidgets
        and hitPanel(refs.commanderyWidgets.box) then return true end
    if refs.wandererPanel and refs.wandererPanel:IsVisible() and refs.wandererWidgets
        and hitPanel(refs.wandererWidgets.box) then return true end
    return hitPanel(refs.warBar)
end

--- 征召军队面板（2026-09-26 拆到 ui/panels/ArmyPanel.lua）
local ArmyPanel = require("ui.panels.ArmyPanel")
ArmyPanel.install(GameUI)

local function createArmyPanel()
    return ArmyPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton,
    })
end

-- 军队详情面板（2026-10-10 拆到 ui/panels/UnitPanel.lua，609 行）
--   ⚠️ moveWanted / showUnitPanel / refreshUnitPanel 等原在这块里挂 GameUI，
--   搬走后 install() 挂回，否则 GameUI.showUnitPanel 会变 nil（main.lua 会调）。
local UnitPanel = require("ui.panels.UnitPanel")
UnitPanel.install(GameUI)

local function createUnitPanel()
    return UnitPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton,
    })
end

-- ============================================================
-- 3.5) 自身 / 朝廷（2026-09-16 用户拍板拆分）
--   顶栏左上角 = **国名（纯名字）** + 「自身」「朝廷」两个入口：
--     * 自身 = 君主个人（五维 / 年龄 / 特质）
--     * 朝廷 = 左「官员」（三公六部学官，可任命）+ 右「后宫」
--   旧的国家面板（国事/官员两页签）已被这两个面板取代
-- ============================================================
function GameUI.showBuildingsPanel(provinceId)
    -- 2026-11-14：建筑模组（100009）关闭时不允许打开（导航入口已隐藏，
    --   这里兜住快捷键/测试钩子/其他模块的直调，避免弹出空面板）
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function"
            and not Features.on("buildings") then
            return
        end
    end
    BuildingsPanel.show(refs, provinceId)
end

function GameUI.hideBuildingsPanel()
    BuildingsPanel.hide(refs)
end

function GameUI.refreshBuildingsPanel(gameState)
    BuildingsPanel.refresh(refs, gameState or refs.gameState)
end

function GameUI.showLocalFinancePanel(provinceId)
    LocalFinancePanel.show(refs, provinceId)
end

function GameUI.hideLocalFinancePanel()
    LocalFinancePanel.hide(refs)
end

function GameUI.refreshLocalFinancePanel(gameState, force)
    LocalFinancePanel.refresh(refs, gameState or refs.gameState, force)
end

-- 郡守/刺史任免（2026-10-22）
function GameUI.showCommanderyPanel()
    if commanderyPanelModule then commanderyPanelModule.show(refs) end
end

function GameUI.hideCommanderyPanel()
    if commanderyPanelModule then commanderyPanelModule.hide(refs) end
end

function GameUI.isCommanderyPanelVisible()
    return commanderyPanelModule and commanderyPanelModule.isVisible(refs) or false
end

function GameUI.showSelfPanel()
    if refs.selfPanel then
        refs.selfChoiceSignature = nil
        refs.selfPanel:Show()
    end
end

function GameUI.hideSelfPanel()
    require("ui.panels.SelfPanel").closeChoices(refs)
    if refs.selfPanel then refs.selfPanel:Hide() end
end

function GameUI.toggleSelfPanel()
    if refs.selfPanel and refs.selfPanel:IsVisible() then
        GameUI.hideSelfPanel()
    else
        GameUI.hideCourtPanel()
        GameUI.showSelfPanel()
    end
end

function GameUI.showCourtPanel()
    if refs.courtPanel then refs.courtPanel:Show() end
end

function GameUI.hideCourtPanel()
    refs.conversationDetailToken = nil
    if refs.courtPanel then refs.courtPanel:Hide() end
    if refs.courtPickPanel then refs.courtPickPanel:Hide() end
    if refs.courtDetailPanel then refs.courtDetailPanel:Hide() end
end

function GameUI.toggleCourtPanel()
    if refs.courtPanel and refs.courtPanel:IsVisible() then
        GameUI.hideCourtPanel()
    else
        GameUI.hideSelfPanel()
        GameUI.showCourtPanel()
    end
end

-- ------------------------------------------------------------
-- 自身面板：君主个人（名字 / 年龄 / 五维 / 特质）
-- ------------------------------------------------------------
--- 朝廷面板（2026-09-26 拆到 ui/panels/CourtPanel.lua，422 行）
---   ⚠️ openCourtPick / showCommanderPick / refreshCourtPanel 原在这块里挂 GameUI，
---   搬走后 install() 挂回，否则 GameUI.refreshCourtPanel 会变 nil。
local CourtPanel = require("ui.panels.CourtPanel")
CourtPanel.install(GameUI)

--- 属性名：原是本文件内的局部函数，随朝廷块搬到了 CourtPanel。
---   GameUI.update 里还要用（政治/军事行），所以从模块取回来。
local attrNameOf = CourtPanel.attrNameOf

-- ⚠️ 不用缓存：GameUI.create 每次开局都会调（重开游戏 = 新的一棵树），
--   缓存会复用已销毁的旧控件。这里各建各的（CourtPanel 内部把两个面板
--   分别挂到 refs.selfPanel / refs.courtPanel，重建会覆盖，不会泄漏）。
-- ⚠️ CourtPanel.create 一次建出**两个**面板（自身 + 朝廷），
--   所以这里缓存当次的返回值给两个工厂共用，避免建两遍（重复建会白造一棵树）。
--   缓存只活一次 GameUI.create（见末尾清空），重开游戏不会复用旧控件。
local courtBuilt_
local function courtBuild(callbacks)
    if not courtBuilt_ then
        courtBuilt_ = { CourtPanel.create({
            UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
            SmallButton = SmallButton, callbacks = callbacks,
            TAB_TEXT_ACTIVE = TAB_TEXT_ACTIVE, TAB_TEXT_IDLE = TAB_TEXT_IDLE,
        }) }
    end
    return courtBuilt_[1], courtBuilt_[2]
end

local function createSelfPanel(callbacks)
    return (courtBuild(callbacks))
end

local function createCourtPanel(callbacks)
    local _, cp = courtBuild(callbacks)
    return cp
end

-- ============================================================
-- 3.75) Peace Dialog（和平条约窗口：选省/赔款/附庸/吞并，2026-09-03 AoH3 式左侧全高面板）
-- ============================================================

--- 和平条约 + 灭国确认（2026-09-26 拆到 ui/panels/PeaceDialog.lua，977 行）
---   这块与 GameUI 其余部分零耦合，整块搬走；方法由 install() 挂回主表。
local PeaceDialog = require("ui.panels.PeaceDialog")
PeaceDialog.install(GameUI)

local function createPeaceDialog(callbacks)
    return PeaceDialog.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, callbacks = callbacks,
        WarSystem = WarSystem, Emblem = Emblem,
    })
end

-- ============================================================
-- 3.7) War Alert —— 🗑 已删除（2026-09-18）
--   用户："删掉「战争警报」的暂停 + 弹红框，改右上角普通通知"
--   现在：战斗开始/结束只走 GameState.addMessage(..., "war", true) →
--   顶栏下**右侧通知条**（createEventNoticeBar 的 noticeBar）；时间不再被战斗打断，
--   玩家想议和时点右下角的**战旗**（战争列表）进和谈。
-- ============================================================

-- ============================================================
-- 3.9) 事件弹窗（EventSystem 的界面层 · 2026-09-13）
--   事件三层：数据 data/Events.lua → 逻辑 systems/EventSystem.lua → 这里显示
--   选项按钮**按事件动态生成**（每条事件 1~4 个）
--   选择结果通过 GameUI.onEventChoose(index) 回给 main.lua（那里接 EventSystem.choose）
-- ============================================================

--- 显示一条事件（pending = { def = 事件定义表, factionId }）
---@param pending table|nil
function GameUI.showEventDialog(pending)
    if not refs.eventPanel or not pending or not pending.def then return end
    local def = pending.def
    refs.eventTitle:SetText(def.title or "事件")
    refs.eventBody:SetText(def.text or "")
    refs.eventChoiceHolder:ClearChildren()
    for i, choice in ipairs(def.choices or {}) do
        refs.eventChoiceHolder:AddChild(UI.Button {
            id = "eventChoice_" .. i,
            text = tostring(choice.text or ("选项" .. i)),
            width = "100%",
            height = NavigationHUD.touchSize(56),
            fontSize = 15,
            fontFamily = "gufeng",
            fontWeight = "bold",
            textColor = { 240, 228, 205, 255 },
            backgroundColor = { 54, 62, 84, 240 },
            hoverBackgroundColor = { 76, 88, 118, 245 },
            pressedBackgroundColor = { 42, 48, 66, 245 },
            borderWidth = 1,
            borderColor = { 150, 120, 70, 220 },
            borderRadius = 8,
            onClick = function()
                if GameUI.onEventChoose then GameUI.onEventChoose(i) end
            end,
        })
    end
    refs.eventPanel:Show()
    if refs.eventShade then refs.eventShade:Show() end
end

function GameUI.hideEventDialog()
    if refs.eventPanel then refs.eventPanel:Hide() end
    if refs.eventShade then refs.eventShade:Hide() end
end

function GameUI.isEventDialogVisible()
    return refs.eventPanel and refs.eventPanel:IsVisible() or false
end

--- 事件弹窗（居中偏上；2026-09-16 起：**时间不暂停**；"重要事件自动弹出"开关控制是否自动展开；
---   右上角 X = 关掉框但**不放弃事件**——顶栏下小条常驻，随时点回来处理）
local function createEventPanel()
    refs.eventTitle = UI.Label {
        text = "",
        fontSize = 20,
        fontFamily = "gufeng",
        fontWeight = "bold",
        fontColor = { 255, 215, 120, 255 },
    }
    local eventCloseBtn = SmallButton("X", function() GameUI.hideEventDialog() end, { id = "eventCloseBtn" })
    refs.eventBody = UI.Label {
        text = "",
        fontSize = 15,
        fontColor = COLORS.textPrimary,
        whiteSpace = "normal",
        maxLines = 4,
    }
    refs.eventChoiceHolder = UI.Panel {
        flexDirection = "column",
        gap = 6,
        width = "100%",
    }

    refs.eventPanel = UI.Panel {
        position = "absolute",
        top = "14%",
        left = "18%",
        width = "60%",
        maxWidth = 380,   -- 2026-09-16 缩小（用户："太占地方"）
        backgroundColor = { 13, 18, 28, 245 },
        borderRadius = 10,
        borderWidth = 1,
        borderColor = { 170, 130, 70, 235 },
        padding = 14,
        gap = 10,
        pointerEvents = "auto",
        children = {
            UI.Panel {
                flexDirection = "row",
                alignItems = "center",
                justifyContent = "space-between",
                width = "100%",
                children = { refs.eventTitle, eventCloseBtn },
            },
            UI.Divider { color = { 120, 100, 66, 180 }, thickness = 1 },
            UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0,
                children = { UI.Panel { width = "100%", gap = 10, children = { refs.eventBody, refs.eventChoiceHolder } } } },
        },
    }
    refs.eventPanel:Hide()

    -- 全屏透明遮罩（2026-09-16 用户要"点外面就关"）：
    --   点弹窗外任何地方 = 关闭。弹窗本体在遮罩**上层**，点弹窗里不会误关。
    refs.eventShade = UI.Button {
        text = "",
        position = "absolute",
        top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 0 },
        hoverBackgroundColor = { 0, 0, 0, 0 },
        pressedBackgroundColor = { 0, 0, 0, 0 },
        onClick = function() GameUI.hideEventDialog() end,
    }
    refs.eventShade:Hide()
    return refs.eventPanel
end

-- ============================================================
-- 3.9.1) 顶栏下"事件 / 通知条"（2026-09-16 用户拍板方案）
--   左：待处理事件小条（金框）——点开才弹框；是否自动展开由设置开关决定
--   右：最近通知小条（读 GameState.messages 尾部）——点开进日志
--   🔴 时间不暂停（用户明确"时间不能暂停"）——世界照跑，小条挂着直到做出选择
-- ============================================================

--- 点"待处理"小条 → 展开事件弹框
function GameUI.onEventBarClick()
    local pending = GameUI.pendingEvent_
    if pending then GameUI.showEventDialog(pending) end
end

--- 点某一条"待处理"小条 → 打开对应事件
---@param idx number 队列里的第几条（1 起）
function GameUI.openEventByIndex(idx)
    local p = (GameUI.pendingList_ or {})[idx]
    if p then
        -- UI 队列已按当前国家过滤，不能把过滤后的下标拿去结算全局队列。
        for i, globalPending in ipairs(require("systems.EventSystem").getPendingList()) do
            if globalPending == p then GameUI.openEventIndex_ = i; break end
        end
        GameUI.showEventDialog(p)
    end
end

--- 「重要事件自动弹出」开关
---   "重要"的定义 = **有选项需要玩家拍板的事件**；纯通知永远不会自动弹
function GameUI.setEventAutoPopup(v)
    GameUI.eventAutoPopup_ = v and true or false
    if refs.settingsAutoPopupBtn then
        refs.settingsAutoPopupBtn:SetText(
            GameUI.eventAutoPopup_ and "重要事件自动弹出：开" or "重要事件自动弹出：关")
    end
end

function GameUI.isEventAutoPopup()
    -- 默认**关**（2026-09-16 用户实测反馈："为什么他又弹出来啦…太占地方"）：
    --   事件来了只挂左上金条，玩家点开才弹框；想要"自动弹"的去设置里开
    if GameUI.eventAutoPopup_ == nil then GameUI.eventAutoPopup_ = false end
    GameUI.refs = refs   -- 供外部（和谈面板等）挂载到根面板
return GameUI.eventAutoPopup_
end

-- ============================================================
-- 战争迷雾开关（2026-09-24）
--   状态存在 GameState.fogOfWar（随存档走），这里只是 UI 侧读写 + 刷新按钮文字。
-- ============================================================

--- 战争迷雾是否开启
---@return boolean
function GameUI.isFogOfWar()
    local gs = refs.gameState
    return (gs and gs.fogOfWar) == true
end

--- 开关战争迷雾：立刻让可见性缓存失效 + 重绘地图 + 刷新按钮文字
---@param on boolean
function GameUI.setFogOfWar(on)
    local gs = refs.gameState
    if not gs then return end
    gs.fogOfWar = on and true or false
    gs.fogCache_ = nil            -- 缓存立刻失效，下一帧按新设置重算
    if refs.settingsFogBtn then
        refs.settingsFogBtn:SetText(gs.fogOfWar and "战争迷雾：开" or "战争迷雾：关")
    end
    print(string.format("[Fog] 战争迷雾切换为：%s", gs.fogOfWar and "开" or "关"))
end

--- 打开日志面板（点通知行时用；优先走 callbacks）
local function openLogPanel()
    if refs.callbacks and refs.callbacks.onLogToggle then
        refs.callbacks.onLogToggle()
    elseif GameUI.showLog then
        GameUI.showLog(refs.gameState)
    end
end

-- ===== 通知详情弹窗（2026-09-16）=====
--- 点通知条 → 弹详情（点 X / 点外面关闭）；**看过后标记已读，从条上消失**
---@param msg table|string|nil 消息对象（优先，可标记已读）或纯文本
function GameUI.showNoticeDialog(msg)
    if not refs.noticePanel then return end
    local text = type(msg) == "table" and msg.text or msg
    refs.noticeBody:SetText(tostring(text or ""))
    if type(msg) == "table" then
        msg.read = true          -- 已读 → 从通知条上消失（2026-09-16 用户要求）
        refs.noticeSig_ = nil    -- 强制下帧重建通知列表
    end
    refs.noticeShade:Show()
    -- ⚠️ 子元素（noticePanel）创建时是 Hide 的：父容器 Show 不会自动带出来，两个都要显式 Show
    if refs.noticePanel then refs.noticePanel:Show() end
    if refs.noticePanelBox then refs.noticePanelBox:Show() end
end

function GameUI.hideNoticeDialog()
    if refs.noticePanel then refs.noticePanel:Hide() end
    if refs.noticePanelBox then refs.noticePanelBox:Hide() end
    if refs.noticeShade then refs.noticeShade:Hide() end
end

--- 考课面板开关（2026-10-20 考课制批 5b）
function GameUI.showAssessmentPanel()
    local w = refs.assessmentWidgets
    if not w then return end
    require("ui.panels.AssessmentPanel").show(refs, refs.gameState)
end

function GameUI.hideAssessmentPanel()
    local w = refs.assessmentWidgets
    if not w then return end
    require("ui.panels.AssessmentPanel").hide(refs)
end

function GameUI.toggleAssessmentPanel()
    local w = refs.assessmentWidgets
    if not w then return end
    if w.panel:IsVisible() then GameUI.hideAssessmentPanel() else GameUI.showAssessmentPanel() end
end

--- 人物总览面板开关（2026-10-23）
---   按"人"组织全部本国在世人物，解决现有入口按职位分散、找不到人的问题。
function GameUI.showPersonRoster()
    if not refs.personRosterWidgets then return end
    require("ui.panels.PersonRosterPanel").show(refs, refs.gameState)
end

--- 附庸（封国）面板开关（2026-10-24）
---   附庸数据层早已完整（和约可附庸、每月上缴、不可互宣战），
---   但没有任何界面能看到/管理 —— 本面板补上「看」和「释放独立」。
function GameUI.showVassalPanel()
    if not refs.vassalWidgets then return end
    require("ui.panels.VassalPanel").show(refs)
end

function GameUI.hideVassalPanel()
    if refs.vassalWidgets then
        require("ui.panels.VassalPanel").hide(refs)
    end
end

function GameUI.toggleVassalPanel()
    local w = refs.vassalWidgets
    if not w then return end
    if w.panel:IsVisible() then GameUI.hideVassalPanel() else GameUI.showVassalPanel() end
end

-- ---------------------------------------------------------------------------
-- 沙盒面板（2026-10-24，照 AoH3）：只在 GameState.sandboxMode 为真时出现
--   小窗、不铺满屏；改归属时会先收起，让玩家回地图点省。
-- ---------------------------------------------------------------------------

--- 当前局是否处于沙盒模式
---@return boolean
function GameUI.isSandboxMode()
    local gs = refs.gameState
    return gs ~= nil and gs.sandboxMode == true
end

function GameUI.showSandboxPanel()
    if not refs.sandboxWidgets then return end
    if not GameUI.isSandboxMode() then
        refs.gameState.addMessage("未开启沙盒模式", "info")
        return
    end
    require("ui.panels.SandboxPanel").show(refs)
end

function GameUI.hideSandboxPanel()
    if refs.sandboxWidgets then
        require("ui.panels.SandboxPanel").hide(refs)
    end
end

function GameUI.toggleSandboxPanel()
    local w = refs.sandboxWidgets
    if not w then return end
    if w.panel:IsVisible() then GameUI.hideSandboxPanel() else GameUI.showSandboxPanel() end
end

--- 进入"选省"模式：收起面板，下一次点地图的省份会回填到沙盒
function GameUI.beginSandboxProvincePick()
    refs.sandboxPickMode = true
    GameUI.hideSandboxPanel()
    refs.gameState.addMessage("请点击地图上的省份，选完自动返回沙盒面板", "info")
end

---@return boolean
function GameUI.isSandboxPickMode()
    return refs.sandboxPickMode == true
end

--- 地图点省后由 ProvinceClickHandler 调用
---@param provinceId number
function GameUI.onSandboxProvincePicked(provinceId)
    if not refs.sandboxPickMode then return false end
    refs.sandboxPickMode = false
    require("ui.panels.SandboxPanel").onProvincePicked(refs, GameUI, provinceId)
    return true
end

--- 侠客面板开关（2026-10-24 批 2）
---   玩家扮演侠客时的主界面：个人状态 + 游历。
function GameUI.showWandererPanel()
    if not refs.wandererWidgets then return end
    require("ui.panels.WandererPanel").show(refs)
end

function GameUI.hideWandererPanel()
    if refs.wandererWidgets then
        require("ui.panels.WandererPanel").hide(refs)
    end
end

function GameUI.toggleWandererPanel()
    local w = refs.wandererWidgets
    if not w then return end
    if w.panel:IsVisible() then GameUI.hideWandererPanel() else GameUI.showWandererPanel() end
end

function GameUI.hidePersonRoster()
    if refs.personRosterWidgets then
        require("ui.panels.PersonRosterPanel").hide(refs)
    end
end

function GameUI.togglePersonRoster()
    local w = refs.personRosterWidgets
    if not w then return end
    if w.panel:IsVisible() then GameUI.hidePersonRoster() else GameUI.showPersonRoster() end
end

--- 打开人物详情（朝代面板的 detail 弹层）
---   人物总览点一行时也用这个 —— 复用同一份详情，不另造一套。
---@param gs table
---@param char table
function GameUI.openCharDetail(gs, char)
    local CourtPanel = require("ui.panels.CourtPanel")
    local ok, err = pcall(CourtPanel.openCharDetail, gs, char)
    if not ok then print("[GameUI] openCharDetail 失败：" .. tostring(err)) end
end

---@param targetId number
---@return boolean, string|nil
function GameUI.showConversation(targetId)
    local w = refs.personConversationWidgets --[[@as ConversationWidgets?]]
    if not w then return false, "交流面板尚未就绪" end
    local ok, reason = w.open(targetId)
    if not ok and refs.gameState then refs.gameState.addMessage(reason or "当前无法交流", "warning") end
    return ok == true, reason
end

function GameUI.hideConversation()
    if refs.personConversationWidgets then refs.personConversationWidgets.close() end
end

--- 通知详情弹窗（2026-09-26 拆到 ui/panels/NoticePanel.lua）
---   拆分模式：面板导出 create(ctx)，ctx 注入 UI/GameUI/refs/COLORS，
---   避免面板文件 require GameUI 造成循环依赖。详见该文件头部说明。
local NoticePanel = require("ui.panels.NoticePanel")
local function createNoticePanel()
    return NoticePanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, gameState = refs.gameState,
    })
end

--- 顶栏下"事件/通知区"（左 = 待处理事件列表；右 = 最近通知列表）
local function createEventNoticeBar()
    return require("ui.MessageCenter").create({ refs = refs, GameUI = GameUI })
end

-- ============================================================
-- 3.8) Policy / Tech Panels（框架占位，2026-09-01）
-- ⚠️ 刷新函数只有一份，定义在 createPolicyPanel 之后（见下方 GameUI.refreshPolicyPanel）
--    2026-09-16 教训：本文件曾同时存在两份同名定义，后者覆盖前者 → 隐藏逻辑永不生效

--- 政策面板是否开着（main 每帧据此刷新变法区）
function GameUI.isPolicyPanelOpen()
    return refs.policyPanel ~= nil and refs.policyPanel:IsVisible() == true
end

function GameUI.togglePolicyPanel()
    if not refs.policyPanel then return end   -- UI 还没装配好（Start 早期调用）
    -- 2026-11-14：政策模组（100008）关闭时不允许打开（导航入口已隐藏，
    --   这里兜住快捷键/测试钩子/其他模块的直调，避免弹出一个空面板）
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function"
            and not Features.on("policy") then
            return
        end
    end
    if refs.policyPanel:IsVisible() then
        refs.policyPanel:Hide()
    else
        -- 打开时刷新变法列表（"有人提出"后才显示）
        if GameUI.refreshPolicyPanel then GameUI.refreshPolicyPanel(refs.gameState) end
        refs.policyPanel:Show()
    end
end

function GameUI.toggleTechPanel()
    -- 科技模块关闭时面板不存在（导航入口也已撤掉）；快捷键/其它调用一律无视。
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function"
            and not Features.on("tech") then
            return
        end
    end
    if refs.techPanel and refs.techPanel:IsVisible() then
        refs.techPanel:Hide()
    else
        -- 打开时刷新（研究进度/完成状态可能在别处变了）
        if GameUI.refreshTechPanel then GameUI.refreshTechPanel(refs.gameState) end
        -- 按**顶栏实测底边**校准面板起点（2026-09-19 用户："上面那个不要被挡住"）：
        --   不同设备顶栏高度不同，别硬编码；布局这时已经算好，能拿到真实坐标
        if refs.techPanelBody then
            refs.techPanelBody:SetStyle({ top = 0, left = 0, right = 0, bottom = 0 })
        end
        refs.techPanel:Show()
    end
end

--- 政策/变法面板（2026-09-26 拆到 ui/panels/PolicyPanel.lua）
local PolicyPanel = require("ui.panels.PolicyPanel")
PolicyPanel.install(GameUI)

local function createPolicyPanel(callbacks)
    return PolicyPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, callbacks = callbacks,
        PolicySystem = PolicySystem,
    })
end

--- 收支明细面板（2026-09-26 拆到 ui/panels/EconomyPanel.lua）
local EconomyPanel = require("ui.panels.EconomyPanel")
EconomyPanel.install(GameUI)

local function createEconomyPanel()
    return EconomyPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, EconomySystem = EconomySystem,
    })
end

--- 科技面板（2026-09-26 拆到 ui/panels/TechPanel.lua，550 行）
---   ⚠️ onTechCatClick / refreshTechPanel 原本定义在这块里、挂在 GameUI 上，
---   搬走后必须 install 回主表，否则 GameUI.refreshTechPanel 会变成 nil。
local TechPanel = require("ui.panels.TechPanel")
TechPanel.install(GameUI)

local function createTechPanel(callbacks)
    return TechPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, callbacks = callbacks,
    })
end

-- 地图模式定义（2026-09-01；布局 3×2 两行）
--- 地图模式 / 战斗卡片 / 战争列表 / 战争面板（2026-09-26 拆到 ui/panels/WarPanel.lua，763 行）
local WarPanel = require("ui.panels.WarPanel")
WarPanel.install(GameUI)

-- 这四个面板由 WarPanel.create 一次建出（它们共享同一棵子树的构建时机）。
--   ⚠️ 统一在 buildWarPanels 里建，避免"某个工厂先被调、callbacks 传成 nil"。
local warBuilt_
local function buildWarPanels(callbacks)
    warBuilt_ = WarPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, Emblem = Emblem, callbacks = callbacks,
        WarSystem = WarSystem,
    })
    return warBuilt_
end

local function createMapModePanel(_) return warBuilt_ and warBuilt_.mapModePanel end
local function createWarList()      return warBuilt_ and warBuilt_.warList end
local function createWarBar()       return warBuilt_ and warBuilt_.warBar end

--- 日志面板（2026-09-26 拆到 ui/panels/LogPanel.lua）
local LogPanel = require("ui.panels.LogPanel")
LogPanel.install(GameUI)

local function createLogPanel()
    return LogPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton,
    })
end

--- 设置面板（2026-09-26 拆到 ui/panels/SettingsPanel.lua）
local SettingsPanel = require("ui.panels.SettingsPanel")
SettingsPanel.install(GameUI)

local function createSettingsPanel(callbacks)
    return SettingsPanel.create({
        UI = UI, GameUI = GameUI, refs = refs, COLORS = COLORS,
        SmallButton = SmallButton, callbacks = callbacks,
        MusicManager = MusicManager,
    })
end

-- ============================================================
-- 7) Diplomacy Panel（外交，保留）
-- ============================================================
local function createDiplomacyPanel(gameState, callbacks)
    local closeDiploBtn = SmallButton("X", function()
        GameUI.hideDiplomacy()
    end, { width = 28, height = 28, paddingH = 0, fontSize = 13, bg = COLORS.transparent, hoverBg = { 80, 40, 40, 200 } })

    local headerRow = UI.Panel {
        flexDirection = "row",
        alignItems = "center",
        justifyContent = "space-between",
        width = "100%",
        children = {
            UI.Label {
                text = "外交关系",
                fontSize = 18,
                fontColor = COLORS.gold,
                fontWeight = "bold",
            },
            closeDiploBtn,
        },
    }

    -- 国交行动栏（2026-09-16 · 用户："不用一个一个点，点出宣战之后会自动弹跳到外边，
    --   然后点任何的国家就是立刻宣战，还可以涂抹"）
    --   点这里任一行动 → 面板自动关 → 地图进入该行动模式
    refs.diploActionRow = buildActGrid(
        require("data.Interactions").visibleList(), 4, "diploAct_",
        function(act)
            if callbacks.onStartActMode then callbacks.onStartActMode(act.id) end
        end)

    local actionBlock = UI.Panel {
        width = "100%",
        flexDirection = "column",
        gap = 6,
        children = {
            UI.Label {
                text = "◆ " .. (require("data.Interactions").LABEL or "国交行动"),
                fontSize = 12,
                fontColor = COLORS.gold,
                fontWeight = "bold",
            },
            UI.Label {
                text = "点一个 → 面板自动关，回地图点或涂抹国家",
                fontSize = 10,
                fontColor = COLORS.textSecondary,
            },
            refs.diploActionRow,
        },
    }

    refs.diploOverlay = UI.Panel {
        position = "absolute",
        top = 0, left = 0, right = 0, bottom = 0,
        justifyContent = "center",
        alignItems = "center",
        backgroundColor = { 0, 0, 0, 150 },
        pointerEvents = "auto",
        children = {
            UI.Panel {
                id = "diplomacyPanelBox", width = "96%", maxWidth = 600,
                height = "96%",
                backgroundColor = COLORS.bgPanel,
                borderRadius = 8,
                borderWidth = 1,
                borderColor = COLORS.border,
                padding = 16,
                gap = 12,
                children = {
                    headerRow,
                    UI.Divider { color = COLORS.border, thickness = 1 },
                    UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0,
                        scrollY = true, children = { actionBlock } },
                },
            },
        },
    }
    refs.diploOverlay:Hide()

    return refs.diploOverlay
end

-- ============================================================
-- 6.5) 国交行动横幅（2026-09-16）
--   外交面板点了某个行动 → 面板自动关掉 → 顶栏下面挂这条横幅，
--   提示"现在点/涂抹地图上的国家就会执行这个行动"（用户："它会自动弹跳到外边"）
-- ============================================================
local function createActBanner(callbacks)
    refs.actBannerText = UI.Label {
        text = "",
        fontSize = 13,
        fontColor = COLORS.gold,
        fontWeight = "bold",
        whiteSpace = "normal",
        maxLines = 2,
    }
    refs.actBannerHint = UI.Label {
        text = "",
        fontSize = 11,
        fontColor = COLORS.textSecondary,
    }
    local cancelBtn = SmallButton("取消", function()
        if callbacks.onExitActMode then callbacks.onExitActMode() end
    end, { height = 32, fontSize = 12, paddingH = 10, bg = COLORS.btnDanger, hoverBg = COLORS.btnDangerHover })

    ---@type Widget
    local banner = UI.Panel {
        position = "absolute",
        top = 58, left = 0, right = 0,
        alignItems = "center",
        pointerEvents = "box-none",
        children = {
            UI.Panel {
                flexDirection = "row",
                alignItems = "center",
                gap = 10,
                paddingHorizontal = 14,
                paddingVertical = 8,
                backgroundColor = { 25, 30, 44, 240 },
                borderRadius = 8,
                borderWidth = 1,
                borderColor = COLORS.gold,
                pointerEvents = "auto",
                children = {
                    UI.Panel {
                        width = 4, height = 30,
                        borderRadius = 2,
                        backgroundColor = COLORS.btnDanger,
                    },
                    UI.Panel {
                        flexDirection = "column",
                        gap = 1,
                        children = { refs.actBannerText, refs.actBannerHint },
                    },
                    cancelBtn,
                },
            },
        },
    }
    banner:Hide()
    return banner
end

--- 进入国交行动模式时显示（main.lua 调）
---@param actionName string
---@param actionDesc string
---@param paintable boolean
function GameUI.showActBanner(actionName, actionDesc, paintable)
    if not refs.actBanner then return end
    refs.actModeName_ = actionName
    refs.actBannerText.text = "「" .. actionName .. "」" .. (actionDesc or "")
    refs.actBannerHint.text = paintable
        and "点击或涂抹地图上的国家即可执行 · 右键 / ESC 取消"
        or "点击地图上的国家即可执行 · 右键 / ESC 取消"
    refs.actBanner:Show()
end

function GameUI.hideActBanner()
    refs.actModeName_ = nil
    if refs.actBanner then refs.actBanner:Hide() end
end

--- 是否处于国交行动模式（main 的地图回调据此判断）
function GameUI.isActMode()
    return refs.actModeName_ ~= nil
end

-- ============================================================
-- 7) Zoom Controls（已移除：手机用双指捏合缩放，2026-08-29）
-- ============================================================

-- ============================================================
-- Public API
-- ============================================================

function GameUI.hideNavigationMenu()
    NavigationHUD.close(refs, false)
end

function GameUI.toggleNavigationMenu()
    if not refs.navigation then return end
    if refs.navigationOpen then
        NavigationHUD.close(refs, true)
    else
        GameUI.hideSelfPanel()
        GameUI.hideCourtPanel()
        GameUI.hideDiplomacy()
        GameUI.hideArmyPanel()
        GameUI.hideBuildingsPanel()
        GameUI.hideLocalFinancePanel()
        GameUI.hideCommanderyPanel()
        for _, name in ipairs({ "policyPanel", "techPanel", "settingsOverlay", "speedMenu", "economyPanel", "logOverlay",
            "assessmentPanel", "personRosterPanel", "vassalPanel", "wandererPanel", "sandboxPanel" }) do
            if refs[name] then refs[name]:Hide() end
        end
        if GameUI.hideMessageCenter then GameUI.hideMessageCenter() end
        local callbacks = refs.callbacks or {}
        if GameUI.isActMode() and callbacks.onExitActMode then callbacks.onExitActMode() end
        if GameUI.isWarBarVisible and GameUI.isWarBarVisible() then GameUI.closeWarBar() end
        NavigationHUD.open(refs)
        if refs.eventBarBox then refs.eventBarBox:Hide() end
    end
end

-- 主入口互斥；调用旧关闭接口，保留征召选省等状态清理。
function GameUI.openNavigation(key, provinceId)
    if not NavigationHUD.canOpen(refs.gameState, key) then
        print("[Navigation] 拒绝无权限入口：" .. tostring(key))
        return false
    end
    GameUI.hideNavigationMenu()
    if GameUI.hideMessageCenter then GameUI.hideMessageCenter() end
    local panels = { self = refs.selfPanel, court = refs.courtPanel, diplomacy = refs.diploOverlay,
        policy = refs.policyPanel, tech = refs.techPanel, army = refs.armyPanel,
        settings = refs.settingsOverlay, speed = refs.speedMenu, economy = refs.economyPanel,
        buildings = refs.buildingsPanel, localFinance = refs.localFinancePanel,
        commandery = refs.commanderyPanel }
    local current = panels[key]
    local wasOpen = current and current:IsVisible()
    local callbacks = refs.callbacks or {}
    if GameUI.isActMode() and callbacks.onExitActMode then callbacks.onExitActMode() end
    if GameUI.isWarBarVisible and GameUI.isWarBarVisible() then GameUI.closeWarBar() end
    GameUI.hideSelfPanel()
    GameUI.hideCourtPanel()
    GameUI.hideDiplomacy()
    GameUI.hideArmyPanel()
    GameUI.hideBuildingsPanel()
    GameUI.hideLocalFinancePanel()
    GameUI.hideCommanderyPanel()
    for _, name in ipairs({ "assessmentPanel", "personRosterPanel", "vassalPanel", "wandererPanel", "sandboxPanel" }) do
        if refs[name] then refs[name]:Hide() end
    end
    for _, name in ipairs({ "policy", "tech", "settings", "speed", "economy" }) do
        if panels[name] then panels[name]:Hide() end
    end
    if refs.courtDetailPanel then refs.courtDetailPanel:Hide() end
    if refs.provincePanel then refs.provincePanel:Hide() end
    if refs.unitPanel then refs.unitPanel:Hide() end
    if not wasOpen then
        local cb = refs.callbacks or {}
        if key == "self" then GameUI.showSelfPanel()
        elseif key == "court" then GameUI.showCourtPanel()
        elseif key == "diplomacy" then
            if cb.onDiplomacyToggle then cb.onDiplomacyToggle() else GameUI.showDiplomacy(refs.gameState) end
        elseif key == "policy" then GameUI.togglePolicyPanel()
        elseif key == "tech" then GameUI.toggleTechPanel()
        elseif key == "army" then GameUI.showArmyPanel()
        elseif key == "settings" then GameUI.toggleSettings()
        elseif key == "speed" then GameUI.toggleSpeedMenu()
        elseif key == "economy" then GameUI.toggleEconomyPanel()
        elseif key == "buildings" then GameUI.showBuildingsPanel(provinceId)
        elseif key == "localFinance" then GameUI.showLocalFinancePanel(provinceId)
        elseif key == "commandery" then GameUI.showCommanderyPanel() end
    end
    NavigationHUD.updateActive(refs)
    print("[Navigation] " .. key .. (wasOpen and " 已收起" or " 已打开"))
end

function GameUI.fitTouchTargets(widget)
    if not widget then return end
    local f = graphics:GetDPR() / math.max(0.01, UI.GetScale())
    if widget.className == "Button" or widget.className == "TextField" then
        local p = widget.props
        widget:SetStyle({ minWidth = 48 * f, minHeight = 48 * f,
            height = math.max(tonumber(p.height) or 0, 48 * f) })
        if p.text == "关闭" then widget:SetStyle({ width = 72 * f, fontSize = 12 * f }) end
    end
    for _, child in ipairs(widget.children or {}) do GameUI.fitTouchTargets(child) end
end

-- 普通面板限定在 HUD 中间；不抬高导航到真正模态层之上。
local function syncNavigationLayout()
    local m, changed = NavigationHUD.layout(refs)
    if not changed then return end
    local function bound(panel)
        if panel then panel:SetStyle({ top = m.top, left = m.left, right = m.right, bottom = m.bottom }) end
    end
    for _, panel in ipairs({ refs.selfPanel, refs.courtPanel, refs.diploOverlay, refs.policyPanel,
        refs.techPanel, refs.speedMenu, refs.economyPanel, refs.settingsOverlay, refs.logOverlay, refs.buildingsPanel, refs.localFinancePanel, refs.commanderyPanel }) do bound(panel) end
    bound(refs.eventShade)
    bound(refs.noticeShade)
    bound(refs.noticePanelBox)
    if refs.noticePanel then refs.noticePanel:SetStyle({ width = "98%", maxWidth = m.contentW - 12 * m.factor }) end
    if refs.techPanelBody then refs.techPanelBody:SetStyle({ top = 0, left = 0, right = 0, bottom = 0 }) end
    if refs.armyPanel then refs.armyPanel:SetStyle({ paddingTop = m.top, paddingLeft = m.left,
        paddingRight = m.right, paddingBottom = m.bottom }) end
    if refs.unitPanel then refs.unitPanel:SetStyle({ left = m.left, bottom = m.bottom }) end
    -- 军队详情面板高度上限（2026-10-05 用户：手机端"都抄边了"）。
    --   ⚠️ 必须按顶栏**实测底边**算，不能写死 m.top —— 手机端 UI 变窄时顶栏资源行会
    --   换行变高（见上方省份面板同款校准），写死就会让面板顶进顶栏。
    --   面板贴底，超出的高度交给兵种滚动区（flexShrink）吸收。
    if refs.unitPanelBox then
        local topBarBottom = m.top
        local probe = refs.topDate or refs.topNation
        if probe then
            local lay = probe:GetAbsoluteLayout()
            if lay and lay.y and lay.h and lay.h > 0 then topBarBottom = lay.y + lay.h end
        end
        local panelBottom = m.height - m.bottom
        local cap = panelBottom - topBarBottom - m.gutter
        if cap > 200 then refs.unitPanelBox:SetStyle({ maxHeight = cap }) end
    end
    if refs.provincePanel then refs.provincePanel:SetStyle({ top = m.top + m.gutter, left = m.left + m.gutter }) end
    if refs.mapModePanel then refs.mapModePanel:SetStyle({ bottom = m.bottom + m.gutter, right = m.right + m.gutter }) end
    local f = m.factor
    local contentWidth = m.contentW - 12 * f
    for _, panel in ipairs({ refs.selfPanel, refs.courtPanel, refs.diploOverlay, refs.policyPanel,
        refs.speedMenu, refs.economyPanel, refs.settingsOverlay, refs.logOverlay, refs.buildingsPanel, refs.localFinancePanel, refs.commanderyPanel }) do
        panel:SetStyle({ alignItems = "flex-start", justifyContent = "flex-start", padding = 6 * f })
        local box = panel.children and panel.children[1]
        if box then box:SetStyle({ width = contentWidth, height = "100%", maxWidth = contentWidth }) end
    end
    if refs.policyPanel then
        local box = refs.policyPanel.children[1]
        if box then box:SetStyle({ width = contentWidth, maxWidth = contentWidth }) end
    end
    if refs.mapModePanel then
        refs.mapModePanel:SetStyle({ width = math.min(216 * f, m.contentW - 12 * f), padding = 4 * f, gap = 4 * f })
        refs.mapModeHeader:SetHeight(44 * f)
        refs.mapModeDesc:SetStyle({ fontSize = 10 * f, whiteSpace = "nowrap", maxLines = 1, height = 20 * f, verticalAlign = "middle" })
        refs.mapModeFoldBtn:SetStyle({ fontSize = 10 * f, width = 18 * f, height = 20 * f, verticalAlign = "middle" })
        refs.mapModeBody:SetStyle({ gap = 6 * f })
        for _, row in ipairs(refs.mapModeBody.children) do row:SetStyle({ width = "100%", gap = 6 * f }) end
        for _, btn in pairs(refs.mapModeButtons) do btn:SetStyle({ width = "auto", flexGrow = 1, flexBasis = 0, height = 48 * f, fontSize = 11 * f, paddingHorizontal = 0 }) end
    end
    for _, panel in ipairs({ refs.selfPanel, refs.courtPanel, refs.diploOverlay, refs.policyPanel,
        refs.techPanel, refs.speedMenu, refs.economyPanel, refs.settingsOverlay, refs.armyPanel, refs.unitPanel, refs.buildingsPanel, refs.localFinancePanel, refs.commanderyPanel }) do GameUI.fitTouchTargets(panel) end
    local courtBox = refs.courtPanel and refs.courtPanel:FindById("courtPanelBox")
    if courtBox then courtBox:SetStyle({ maxWidth = contentWidth, padding = 10 * f, gap = 6 * f }) end
    for _, name in ipairs({ "courtTabRulerBtn", "courtTabOfficeBtn", "courtTabConsortBtn", "courtTabGeneralBtn", "courtTabTalentBtn" }) do
        if refs[name] then refs[name]:SetStyle({ height = 48 * f, minWidth = 56 * f, fontSize = 11 * f }) end
    end
    for _, name in ipairs({ "armyCloseBtn", "unitCloseBtn", "settingsCloseBtn", "economyCloseBtn" }) do
        if refs[name] then refs[name]:SetStyle({ width = 72 * f, height = 48 * f, fontSize = 12 * f, text = "关闭", flexShrink = 0 }) end
    end
    if refs.warBar then
        refs.warBar:SetStyle({ width = m.contentW, left = m.left })
        refs.warBarAlignPending_ = true
    end
    for _, boxId in ipairs({ "courtPickBox", "courtDetailBox", "speedPanelBox", "diplomacyPanelBox" }) do
        local box = refs.rootPanel:FindById(boxId)
        if box then box:SetStyle({ width = contentWidth, maxWidth = contentWidth, padding = 10 * f }) end
    end
    for _, button in pairs(refs.techCatButtons or {}) do
        button:SetStyle({ height = 48 * f, width = 78 * f, fontSize = 11 * f })
    end
    for _, button in ipairs(refs.speedMenuButtons or {}) do button:SetHeight(48 * f) end
    if refs.selfPanelBox then require("ui.panels.SelfPanel").layout(refs, m) end
    BuildingsPanel.layout(refs, m)
    LocalFinancePanel.layout(refs, m)
    if refs.warPanel then refs.warPanel:SetStyle({ bottom = m.bottom + m.gutter, right = m.right + 268 * f }) end
    if m.narrow and refs.warPanel then refs.warPanel:SetStyle({ right = m.right + 8 * f, bottom = m.bottom + 316 * f }) end
    if refs.eventPanel then refs.eventPanel:SetStyle({ top = m.top + 6 * f, left = m.left + 6 * f,
        width = contentWidth, maxWidth = contentWidth, height = m.contentH - 12 * f }) end
    if refs.eventNoticeBar then require("ui.MessageCenter").layout(refs, m) end
    if refs.actBanner then refs.actBanner:SetStyle({ top = m.top + m.gutter, left = m.left }) end
end

--- Create the full game UI overlay.
function GameUI.create(gameState, callbacks)
    callbacks = callbacks or {}
    GameUI.hideConversation() -- 读档／新局换树前，使被外部保留的旧回调立即失效。
    refs = {}
    GameUI.refs = refs
    refs.callbacks = callbacks
    refs.gameState = gameState
    refs.selectedProvinceId = nil
    refs.selectedOwnerId = nil
    refs.lastWarSig = ""

    -- ⚠️ 顶栏入口必须在 createTopBar **之前**注册：UISlots 是"建界面时读一次"
    --   （NavigationHUD 在建导航栏时 list("topbar.extra")），注册晚了入口就不显示。
    --   2026-10-20 踩坑：原先注册在建面板之后 → 入口从未渲染。
    require("ui.UISlots").add("topbar.extra", {
        id = "assessment", label = "考课", order = 30,
        onOpen = function() GameUI.showAssessmentPanel() end,
    })
    -- 人物总览（2026-10-23）：按人组织，解决"找不到官员"的问题
    require("ui.UISlots").add("topbar.extra", {
        id = "personRoster", label = "人物", order = 10,
        onOpen = function() GameUI.showPersonRoster() end,
    })
    -- 附庸/封国（2026-10-24）：附庸数据层早已完整，缺的就是这个入口
    require("ui.UISlots").add("topbar.extra", {
        id = "vassal", label = "封国", order = 20,
        onOpen = function() GameUI.showVassalPanel() end,
    })
    -- 侠客（2026-10-24 批 2）：布衣入世时的主要入口
    require("ui.UISlots").add("topbar.extra", {
        id = "wanderer", label = "侠客", order = 5,
        onOpen = function() GameUI.showWandererPanel() end,
    })
    -- 沙盒（2026-10-24，照 AoH3）：只在沙盒模式开局时出现
    if gameState and gameState.sandboxMode == true then
        require("ui.UISlots").add("topbar.extra", {
            id = "sandbox", label = "沙盒", order = 40,
            onOpen = function() GameUI.toggleSandboxPanel() end,
        })
    end

    -- 完整面板返回后才是安全点；此时尚未挂到UI根，Render仍看旧选国树。
    local topBar, navigation = createTopBar(gameState, callbacks)
    refs.topBar = topBar
    StartPreparation.checkpoint("ui.topbar")
    local provincePanel = createProvincePanel(gameState, callbacks)
    StartPreparation.checkpoint("ui.province")
    local rankingPanel = createRankingPanel()
    StartPreparation.checkpoint("ui.ranking")
    local speedMenu = createSpeedMenu(callbacks)
    StartPreparation.checkpoint("ui.speed")
    local armyPanel = createArmyPanel()               -- 征召军队（2026-09-19 用户：研究右边「军队」）
    StartPreparation.checkpoint("ui.army")
    local unitPanel = createUnitPanel()               -- 军队详情（2026-09-23 用户：点击军队弹出）
    StartPreparation.checkpoint("ui.unit")
    local selfPanel = createSelfPanel(callbacks)      -- 自身（君主）
    StartPreparation.checkpoint("ui.self")
    local courtPanel = createCourtPanel(callbacks)    -- 朝廷（左官员 / 右后宫）
    StartPreparation.checkpoint("ui.court")
    -- 战争相关的四个面板由 WarPanel 一次建出（见 buildWarPanels 注释）
    buildWarPanels(callbacks)
    StartPreparation.checkpoint("ui.war-build")
    local warPanel = createWarList()
    local warBar = createWarBar()                 -- 底部战争面板（点战旗展开）
    StartPreparation.checkpoint("ui.war-list")
    local mapModePanel = createMapModePanel(callbacks)
    StartPreparation.checkpoint("ui.mapmode")
    local eventPanel = createEventPanel()          -- 同时建好 refs.eventShade（点外面=关）
    local eventNoticeBar = createEventNoticeBar()
    StartPreparation.checkpoint("ui.events")
    local noticePanel = createNoticePanel()        -- 通知详情弹窗（同时建好 refs.noticeShade）
    StartPreparation.checkpoint("ui.notices")
    local logPanel = createLogPanel()
    StartPreparation.checkpoint("ui.log")
    local peaceDialog = createPeaceDialog(callbacks)
    StartPreparation.checkpoint("ui.peace")
    local policyPanel = createPolicyPanel(callbacks)   -- ⚠️ 必须传 callbacks（2026-09-16 修崩溃：漏传导致 onClick 里 callbacks=nil）
    StartPreparation.checkpoint("ui.policy")
    local economyPanel = createEconomyPanel()         -- 收支明细（2026-09-25）
    StartPreparation.checkpoint("ui.economy")
    local buildingsPanel = BuildingsPanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.buildings")
    local localFinancePanel = LocalFinancePanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.local-finance")
    -- 郡守/刺史任免面板（2026-10-22）：补齐"地方官阶梯"里唯一的玩家操作缺口
    local CommanderyPanel = require("ui.panels.CommanderyPanel")
    local commanderyPanel = CommanderyPanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.commandery")
    -- 考课面板（2026-10-20 考课制批 5b）
    local AssessmentPanel = require("ui.panels.AssessmentPanel")
    local assessmentPanel = AssessmentPanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.assessment")
    -- 人物总览（2026-10-23）
    local PersonRosterPanel = require("ui.panels.PersonRosterPanel")
    local personRosterPanel = PersonRosterPanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.person-roster")
    -- 附庸（封国）管理（2026-10-24）
    local VassalPanel = require("ui.panels.VassalPanel")
    local vassalPanel = VassalPanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.vassal")
    -- 侠客面板（2026-10-24 批 2）
    local WandererPanel = require("ui.panels.WandererPanel")
    local wandererPanel = WandererPanel.create({ refs = refs, GameUI = GameUI })
    StartPreparation.checkpoint("ui.wanderer")
    -- 沙盒面板（2026-10-24，照 AoH3）：小窗，仅在沙盒模式下可用
    local SandboxPanel = require("ui.panels.SandboxPanel")
    local sandboxPanel = SandboxPanel.create(refs, GameUI)
    StartPreparation.checkpoint("ui.sandbox")
    local techPanel = createTechPanel()
    StartPreparation.checkpoint("ui.tech")
    local settingsPanel = createSettingsPanel(callbacks)
    StartPreparation.checkpoint("ui.settings")
    local diplomacyPanel = createDiplomacyPanel(gameState, callbacks)
    StartPreparation.checkpoint("ui.diplomacy")
    refs.actBanner = createActBanner(callbacks)   -- 国交行动模式横幅（点/涂抹国家执行）
    StartPreparation.checkpoint("ui.action-banner")

    local root = UI.Panel {
        position = "absolute",
        top = 0,
        left = 0,
        width = "100%",
        height = "100%",
        pointerEvents = "box-none",
        children = {
            -- ⚠️ 待办/消息摘要放**最底层**（用户 2026-10-05："只要能够把它看起来是遮住的，
            --    都是能够在它上面"）。渲染顺序 = 添加顺序 → 排第一 = 谁都能盖住它。
            refs.messageSummaries,
            provincePanel,
            mapModePanel,
            warPanel,
            unitPanel,
            topBar,
            refs.actBanner,
            rankingPanel,
            logPanel,
            speedMenu,
            selfPanel,
            courtPanel,
            policyPanel,
            economyPanel,
            buildingsPanel,
            localFinancePanel,
            commanderyPanel,
            techPanel,
            settingsPanel,
            diplomacyPanel,
            armyPanel,
            eventNoticeBar,
            navigation,
            refs.eventShade,
            eventPanel,
            refs.noticeShade,
            noticePanel,
            assessmentPanel,
            personRosterPanel,
            vassalPanel,
            wandererPanel,
            sandboxPanel,
            peaceDialog,
            warBar,
        },
    }

    refs.rootPanel = root
    -- 详情不再依赖朝廷父层显隐；人物总览点击同样可见。
    root:AddChild(refs.courtDetailPanel)
    -- 只建正式人物交流面板；演示用假数据面板已随「交流测试」入口一起删除（2026-11-29）。
    local ConversationPanel = require("ui.panels.ConversationPanel")
    local owner = refs
    root:AddChild(ConversationPanel.create({ refs = owner,
        isCurrent = function() return refs == owner end }))
    StartPreparation.checkpoint("ui.conversation-person")

    -- 清掉"一次建两个面板"的当次缓存（2026-09-26）：否则重开游戏会复用上一局的
    -- 旧控件（已从树上摘掉），新局的朝廷/自身面板会是死的。
    courtBuilt_ = nil
    warBuilt_ = nil

    -- Initial update
    GameUI.update(gameState)
    StartPreparation.checkpoint("ui.initial-update")

    return root
end

--- Update all UI labels and values from current game state.
function GameUI.update(gameState, timeSystem)
    if not refs.rootPanel then return end
    if refs.personConversationWidgets then refs.personConversationWidgets.sync() end
    syncNavigationLayout()
    NavigationHUD.updateAccess(refs, gameState)
    -- 人物离任/死亡/切换后撤去旧管理界面；入口显隐不替代业务提交校验。
    local accessOwner = table.concat({ tostring(PlayerContext.getBindingEpoch(gameState)),
        tostring(gameState.playerCharacterId), tostring(PlayerContext.controlledFactionId(gameState)) }, ":")
    local ownerChanged = refs.navigationAccessOwner ~= nil and refs.navigationAccessOwner ~= accessOwner
    refs.navigationAccessOwner = accessOwner
    local accessPanels = { court = refs.courtPanel, policy = refs.policyPanel, diplomacy = refs.diploOverlay,
        army = refs.armyPanel, tech = refs.techPanel, economy = refs.economyPanel, buildings = refs.buildingsPanel,
        localFinance = refs.localFinancePanel, commandery = refs.commanderyPanel,
        assessment = refs.assessmentPanel, personRoster = refs.personRosterPanel, vassal = refs.vassalPanel,
        wanderer = refs.wandererPanel, sandbox = refs.sandboxPanel }
    for key, panel in pairs(accessPanels) do
        if panel and panel:IsVisible() and (ownerChanged or not NavigationHUD.canOpen(gameState, key)) then
            if key == "army" then GameUI.hideArmyPanel()
            elseif key == "court" then GameUI.hideCourtPanel()
            elseif key == "diplomacy" then GameUI.hideDiplomacy()
            else panel:Hide() end
        end
    end
    NavigationHUD.updatePortrait(refs, gameState)
    NavigationHUD.updateActive(refs)
    BuildingsPanel.refresh(refs, gameState)
    LocalFinancePanel.refresh(refs, gameState)
    -- 郡守/刺史面板（2026-10-22）：只在可见时刷新（内部有 0.5s 节流）
    if refs.commanderyWidgets and refs.commanderyPanel and refs.commanderyPanel:IsVisible() then
        commanderyPanelModule.refreshWidget(refs.commanderyWidgets, gameState)
    end
    -- 侠客面板（2026-10-24 批 2）：行程进度需要实时刷新
    if refs.wandererWidgets and refs.wandererPanel and refs.wandererPanel:IsVisible() then
        require("ui.panels.WandererPanel").refreshWidget(refs.wandererWidgets, gameState)
    end
    -- 考课面板（可见时才刷；0.4 秒节流）
    if refs.assessmentPanel and refs.assessmentPanel:IsVisible() then
        local at = time:GetElapsedTime()
        if not refs.assessmentRefreshAt or (at - refs.assessmentRefreshAt) > 0.4 then
            refs.assessmentRefreshAt = at
            require("ui.panels.AssessmentPanel").refresh(refs, gameState)
        end
    end

    -- 征召面板可见时定期刷新（2026-09-19 用户："这个数值为什么对不上"）：
    --   面板原来只在打开/操作时刷新 → 钱粮一直在涨，面板却停在旧值
    --   （顶栏 3131 / 面板 2043 就是这么来的）。0.4 秒一次，开销可忽略。
    if refs.armyPanel and refs.armyPanel:IsVisible() then
        local t = time:GetElapsedTime()
        if not refs.armyPanelRefreshAt or (t - refs.armyPanelRefreshAt) > 0.4 then
            refs.armyPanelRefreshAt = t
            GameUI.refreshArmyPanel(gameState)
        end
    end

    -- 军队详情面板可见时同样定期刷新（2026-09-23）：行军进度一直在走，
    --   不刷新的话"还需 X 天"会停在开面板那一刻
    if refs.unitPanel and refs.unitPanel:IsVisible() then
        local t2 = time:GetElapsedTime()
        if not refs.unitPanelRefreshAt or (t2 - refs.unitPanelRefreshAt) > 0.25 then
            refs.unitPanelRefreshAt = t2
            GameUI.refreshUnitPanel(gameState)
        end
    end

    -- 顶栏只显示当前人物有意义的信息；身份模式变化时恢复资源语义，避免行旅切回后残留标签。
    local pid = PlayerContext.controlledFactionId(gameState)
    local pf = pid and gameState.factions[pid] or nil
    local currentPerson = PlayerContext.find(gameState, gameState.playerCharacterId)
    local person = currentPerson and currentPerson.alive ~= false and currentPerson or nil
    local wanderer = person and person.isWanderer == true and not pf
    local Resources = require("data.Resources")
    local resourceMode = tostring(gameState.playerCharacterId) .. ":" .. (wanderer and "wanderer" or (pf and "national" or (person and "person" or "observer")))
    if refs.resourceHUDMode_ ~= resourceMode then
        for id, st in pairs(refs.topStats or {}) do
            local def = Resources.byId_[id]
            st.name:SetText(st.defaultName or (def and def.name) or id)
            -- 2026-11-13：资源格不再用图标，名称常显（原逻辑靠 defaultIcon 决定显隐）。
            st.name:SetVisible(true)
            st.value:SetFontColor(st.defaultColor or COLORS.text)
            st.panel:SetVisible(pf ~= nil)
            st.panel.props.tooltip = st.defaultName or (def and def.name) or id
        end
    end
    if wanderer then
        refs.topNation:Show()
        refs.topNation:SetText(tostring(person.name or "布衣"))
        refs.topNation:SetStyle({ maxLines = 1, width = 56, textAlign = "center" })
        refs.topFlagSlot:Hide()
        refs.topFlagFactionId = nil
        if #refs.topFlagSlot.children > 0 then refs.topFlagSlot:ClearChildren() end
        local loc = person.personal and person.personal.provinceId
        local province = loc and gameState.provinces[loc]
        local hereFid = province and (province.occupiedBy or province.ownerId)
        local hereName = hereFid and (gameState.factions[hereFid] or {}).name or "无主之地"
        ---@type {panel: Widget, icon: Widget, name: Label, value: Label}|nil
        local place = refs.topStats.pop
        if place then
            place.panel:Show(); place.icon:Hide(); place.name:Show()
            place.name:SetText("所在"); place.value:SetText(tostring(hereName))
            place.panel.props.tooltip = "当前所在地：" .. tostring(hereName)
        end
        ---@type {panel: Widget, icon: Widget, name: Label, value: Label}|nil
        local identity = refs.topStats.food
        if identity then
            identity.panel:Show(); identity.icon:Hide(); identity.name:Show()
            identity.name:SetText("身份"); identity.value:SetText("布衣")
            identity.panel.props.tooltip = "当前身份：布衣"
        end
        -- 不把原公库格改成第二份私财；个人钱统一由privateStats展示。
    elseif pf then
        refs.topNation:Hide()
        refs.topNation:SetStyle({ maxLines = nil, width = nil, textAlign = nil })
        refs.topFlagSlot:Show()
        if refs.topFlagFactionId ~= pid then
            refs.topFlagFactionId = pid
            refs.topFlagSlot:ClearChildren()
            ---@type Widget
            local flagW = Emblem.MakeCloth(pf, "army", 34)
            refs.topFlagSlot:AddChild(flagW)
        end
        -- 缓存同时绑定真实国家和省份容器，换人/换局不沿用上一国的人口。
        local now = time:GetElapsedTime()
        if refs.popCacheFaction_ ~= pf or refs.popCacheProvinces_ ~= gameState.provinces
            or not refs.popCacheT_ or (now - refs.popCacheT_) > 1.0 then
            refs.popCacheFaction_, refs.popCacheProvinces_ = pf, gameState.provinces
            refs.popCacheT_ = now
            refs.popCacheV_ = EconomySystem.getFactionPopulation(gameState, pid)
        end
        for id, st in pairs(refs.topStats or {}) do
            if id ~= "gold" then
                st.value:SetText(fmtNum(id == "pop" and (refs.popCacheV_ or 0) or (Resources.get(pf, id) or 0)))
            end
        end
    else
        refs.topNation:Show()
        refs.topNation:SetText(person and "人物" or "观战")
        refs.topNation:SetStyle({ maxLines = 1, width = 56, textAlign = "center" })
        refs.topFlagSlot:Hide()
        refs.topFlagFactionId = nil
        if #refs.topFlagSlot.children > 0 then refs.topFlagSlot:ClearChildren() end
    end
    local function moneyText(gold)
        if math.abs(gold) < 10000 then return string.format("%.2f", gold):gsub("%.?0+$", "") end
        return (gold < 0 and "-" or "") .. fmtNum(math.abs(gold))
    end
    -- 金额仍来自原当前账户接口，不另存余额，不把失效选账悄悄切回国库。
    local publicStats = refs.topStats and refs.topStats.gold
    if publicStats then
        -- 「公库」这个标签是**固定**的，背后指向哪个账户随身份变化：
        --   · 君主/皇帝 → 国家国库（faction.gold）
        --   · 地方官员   → 该地方公库
        --   · 无人物模式 → 国家国库
        -- 「私金」才是人物自己的钱，有人物时才显示。
        --   用户 2026-11-13："当你是皇帝和你是官员的时候都是公库，但它所代表的不同"。
        local peopleOff = false
        do
            local okF, Features = pcall(require, "core.Features")
            if okF and type(Features) == "table" and type(Features.on) == "function" then
                peopleOff = not Features.on("people")
            end
        end
        ---@type table|nil
        local account
        if not peopleOff then
            account = person and not wanderer and LocalFinance.current(gameState, person.id) or nil
        end
        -- 无人物模式或拿不到账户但玩家有国家 → 退回国家国库（皇帝视角）。
        local useNational = (account == nil) and (pf ~= nil)
        publicStats.panel:SetVisible(account ~= nil or pf ~= nil)
        publicStats.name:Show()
        publicStats.name:SetText("公库")
        if useNational then
            publicStats.value:SetText(moneyText(pf.gold or 0))
            publicStats.panel.props.tooltip = "国家国库 · 点击查看收支"
        elseif account then
            publicStats.value:SetText(moneyText(account.gold or 0))
            publicStats.panel.props.tooltip = (account.kind == "national" and "国家国库" or "地方公库")
                .. " · " .. tostring(account.name or account.id) .. " · 点击查看收支"
        else
            publicStats.value:SetText("—")
            publicStats.panel.props.tooltip = "暂无可用公共账户"
        end
        if refs.resourceHUDAccount_ ~= (account and account.id or (useNational and "national" or "none")) then
            refs.resourceHUDAccount_ = account and account.id or (useNational and "national" or "none")
            print("[ResourceHUD] 公库：" .. tostring(account and account.name or (useNational and "国家国库" or "无")))
        end
    end
    if refs.privateStats then
        ---@type {panel: Widget, name: Label, value: Label}
        local private = refs.privateStats
        private.panel:SetVisible(person ~= nil)
        private.name:Show()
        private.name:SetText("私金")
        private.value:SetText(person and moneyText(person.personal and person.personal.gold or 0) or "—")
        private.panel.props.tooltip = "当前人物私金 · 点击查看人物资料（与公共账户分开）"
    end
    if refs.resourceHUDMode_ ~= resourceMode then
        refs.resourceHUDMode_ = resourceMode
        print("[ResourceHUD] 图标数值栏切换：" .. resourceMode)
    end
    NavigationHUD.fitResourceValues(refs)
    -- 时间大筐（合并暂停/开始）："⏸ 春 -770年 1月 15日" / 暂停时 "▶ …"，点击切换
    if timeSystem and timeSystem.getShortDate then
        refs.topDate:SetText(timeSystem.getShortDate())
        -- 日期变长（纪元推进）时自动缩字号，保证不溢出（2026-10-05）
        require("ui.NavigationHUD").fitDateText(refs)
        if refs.pauseIcon then refs.pauseIcon:SetText(gameState.paused and "▶" or "Ⅱ") end
    end

    -- 时间流速长条文本 + 弹出菜单当前档高亮
    --   档数从 GameConfig 读（2026-09-19：扩到 7 档后不再写死 5）
    local GameConfig = require("config.GameConfig")
    local speedCount = #((GameConfig.Time and GameConfig.Time.SPEEDS) or {})
    local curSpeed = gameState.speed or 0
    if refs.speedBar then
        -- 低档保留档位分数；只有最高档按设备余量运行，不再标固定20速。
        local speeds = (GameConfig.Time and GameConfig.Time.SPEEDS) or {}
        local adaptive = speeds[curSpeed] and speeds[curSpeed].adaptive == true
        refs.speedBar:SetText(adaptive and "速度 最快" or ("速度 " .. tostring(curSpeed) .. "/" .. tostring(speedCount)))
    end
    for i = 1, speedCount do
        local btn = refs.speedMenuButtons[i]
        if btn then
            if i == curSpeed then
                btn.props.backgroundColor  = SPEED_BTN_ACTIVE.bg
                btn.props.hoverBackgroundColor = SPEED_BTN_ACTIVE.hover
                btn.props.pressedBackgroundColor = SPEED_BTN_ACTIVE.pressed
                btn.props.textColor = SPEED_BTN_ACTIVE.textColor
            else
                btn.props.backgroundColor  = { 40, 50, 70, 220 }
                btn.props.hoverBackgroundColor = { 60, 75, 100, 240 }
                btn.props.pressedBackgroundColor = { 50, 60, 80, 240 }
                btn.props.textColor = nil
            end
        end
    end

    -- 自身资料只取独立玩家人物，不随查看国家或新君自动替换。
    if refs.selfPanel and refs.selfPanel:IsVisible() then
        local Context = require("core.PlayerContext")
        local c = Context.getPerson(gameState)
        local f = c and gameState.factions[c.factionId]
        refs.selfNationName:SetText(f and (f.fullName or f.name) or "人物")
        if c then
            local role = f and f.leaderId == c.id and "君主" or "人物"
            refs.selfLeaderLine:SetText(string.format("%s：%s（%d 岁%s）", role, c.name or "?", c.age or 0,
                c.alive == false and "，已亡故" or ""))
            local values = {}
            for _, attr in ipairs(require("systems.CharacterSystem").ATTRS) do
                values[#values + 1] = attr.name .. " " .. tostring(c[attr.id] or 3)
            end
            refs.selfAttrLine:SetText(table.concat(values, "    "))
            refs.selfTraitLine:SetText("特质：" .. require("systems.CharacterSystem").traitText(c))
            local personal = c.personal or {}
            local province = personal.provinceId and gameState.provinces[personal.provinceId]
            refs.selfPersonalLine:SetText(string.format("个人钱财：%s 金（与国库独立）\n所在地：%s\n履历记录：%d 条",
                tostring(personal.gold or 0), province and province.name or "未知", #(personal.history or {})))
        else
            refs.selfLeaderLine:SetText("当前没有扮演人物")
            refs.selfAttrLine:SetText("")
            refs.selfTraitLine:SetText("")
            refs.selfPersonalLine:SetText("")
        end
        require("ui.panels.SelfPanel").refreshChoices(refs, gameState)
        require("ui.panels.FamilyPanel").refresh(refs, gameState)
        require("ui.panels.ProfessionPanel").refresh(refs, gameState)
        require("ui.panels.PersonSuccessionPanel").refresh(refs, gameState)
    end

    -- 朝廷面板（左官员 / 右后宫）
    if refs.courtPanel and refs.courtPanel:IsVisible() and pf then
        -- 人事变动不频繁：1 秒重建一次行即可（避免每帧 ClearChildren 造成布局抖动）
        local now2 = time:GetElapsedTime()
        if not refs.courtCacheT_ or (now2 - refs.courtCacheT_) > 1.0 then
            refs.courtCacheT_ = now2
            GameUI.refreshCourtPanel(gameState)
        end
    end

    -- 省份面板
    if refs.provincePanel:IsVisible() and refs.selectedProvinceId then
        local prov = gameState.provinces and gameState.provinces[refs.selectedProvinceId]
        if prov then
            refs.provName.text = prov.name or "---"
            refs.provTerrain.text = "地形: " .. (prov.terrain or "---")

            local ownerName = nil
            if prov.ownerId then
                local ownerFaction = gameState.factions and gameState.factions[prov.ownerId]
                if ownerFaction then ownerName = ownerFaction.name end
            end
            refs.provOwner.text = ownerName and ("领主: " .. ownerName) or "领主: 无主"
            refs.provPopulation.text = "人口: " .. tostring(prov.population or 0)
            -- 驻军 / 补给容量（2026-09-19 照 CK3）：超编时标红提示会饿死
            do
                local MilitarySystem = require("systems.MilitarySystem")
                -- 2026-10-11 M04：交战中守军转入 battle.def，直接读 prov.garrison 会是 0。
                local g, inBattle = effectiveGarrison(gameState, prov)
                local cap = MilitarySystem.supplyCapacity(prov)
                if inBattle then
                    -- 交战中：标出"战斗中"，兵力取守方真实值（不再误报 0）
                    refs.provGarrison.text = string.format("驻军: %d / %d（交战中）", g, cap)
                    refs.provGarrison.props.fontColor = COLORS.army
                elseif g > cap then
                    refs.provGarrison.text = string.format("驻军: %d / %d（超编，每月逃散）", g, cap)
                    refs.provGarrison.props.fontColor = { 235, 120, 90, 255 }
                else
                    refs.provGarrison.text = string.format("驻军: %d / %d", g, cap)
                    refs.provGarrison.props.fontColor = COLORS.army
                end
            end

            -- 该省月产出（2026-09-21：替代已删的"治安"行）
            do
                local TimeSystem = require("core.TimeSystem")
                local gold, food = EconomySystem.getProvinceIncome(prov, TimeSystem.getSeason(), refs.gameState)
                refs.provIncome.text = string.format("月产: %d 金 · %d 粮",
                    math.floor((gold or 0) + 0.5), math.floor((food or 0) + 0.5))
            end

            -- 民心 / 驻军（2026-11-06）：治安已取消，民心由驻军直接驱动，必须可见。
            do
                local Order = require("systems.ProvinceOrderSystem")
                local mood = math.floor(Order.getMood(refs.gameState, prov.id) or 0)
                local garrison = math.floor(prov.garrison or 0)
                -- 驻军每月带来的民心回升（与 ProvinceOrderSystem 同口径）
                local sup = math.min(15, garrison / 1000 * 0.5)
                local warn = ""
                if mood < 20 then warn = "  ⚠民变风险" end
                refs.provOrder.text = string.format("民心 %d · 驻军 %d（+%.1f/月）%s",
                    mood, garrison, sup, warn)
                refs.provOrder.props.fontColor = (mood < 20) and { 240, 120, 110, 255 }
                    or { 190, 200, 220, 255 }

                -- 净粮行已移到「产出明细」之后拼接（见下方 provIncomeDetail 的写入处）。
                --   ⚠️ 不要在这里追加：本段在产出明细写入**之前**执行，
                --   而面板每帧刷新 → 旧写法每次刷新多一行，十几帧就刷屏。   
            end
        end
    end

    -- 战争列表
    GameUI.refreshWarList(gameState)

    -- 底部战争面板（打开时刷新双方分数/兵力）
    GameUI.refreshWarBar(gameState)
    if GameUI.isPeaceDialogVisible() then GameUI.refreshPeaceDialog(gameState, true) end

    -- 政策面板（变法状态 / 卡槽高亮 / 实施进度）
    GameUI.refreshPolicyPanel(gameState)

    -- 地图模式面板（当前模式说明 + 按钮高亮）
    GameUI.refreshMapModePanel(gameState)
end

--- Show the province info panel for a given province.
function GameUI.showProvincePanel(provinceId, provinceData)
    if not refs.provincePanel then return end
    refs.selectedProvinceId = provinceId
    refs.selectedOwnerId = provinceData and provinceData.ownerId or nil

    -- 操作行：根据省归属动态决定
    refs.provActions:ClearChildren()
    refs.provActionHint.text = ""

    -- 🔴 2026-12-04：建筑区块的显隐在**每次**打开省面板时都要定，
    --   否则取消选中（provinceData = nil）后会残留上一次的状态。
    do
        local okB, BuildingSystem = pcall(require, "systems.BuildingSystem")
        local cfg = nil
        if okB and BuildingSystem and BuildingSystem.provincePanel then
            local okP, c = pcall(BuildingSystem.provincePanel)
            if okP then cfg = c end
        end
        local showBtn  = cfg and cfg.showButton == true
        local showList = cfg and cfg.showList == true
        if refs.provBuildingsBtn then
            if showBtn then refs.provBuildingsBtn:Show() else refs.provBuildingsBtn:Hide() end
        end
        if refs.provBuildingList then
            if showList then refs.provBuildingList:Show() else refs.provBuildingList:Hide() end
        end
    end

    if provinceData then
        refs.provName.text = provinceData.name or "---"
        refs.provTerrain.text = "地形: " .. (provinceData.terrain or "---")

        local ownerName = nil
        if provinceData.ownerId then
            local gs = refs.gameState
            local faction = gs and gs.factions and gs.factions[provinceData.ownerId]
            if faction then ownerName = faction.name end
        end
        refs.provOwner.text = ownerName and ("领主: " .. ownerName) or "领主: 无主"
        refs.provPopulation.text = "人口: " .. tostring(provinceData.population or 0)
        -- 2026-10-11 M04：交战中守军转入 battle.def，直接读 provinceData.garrison 会是 0。
        local gEff, pBattle = effectiveGarrison(refs.gameState, provinceData)
        if pBattle then
            refs.provGarrison.text = string.format("驻军: %d（交战中）", gEff)
        else
            refs.provGarrison.text = "驻军: " .. tostring(gEff)
        end

        -- 该省月产出（2026-09-21：替代已删的"治安"行）
        do
            local TimeSystem = require("core.TimeSystem")
            local gs = refs.gameState
            local season = TimeSystem.getSeason()
            local gold, food = EconomySystem.getProvinceIncome(provinceData, season, gs)
            gold, food = (gold or 0), (food or 0)
            refs.provIncome.text = string.format("月产: %d 金 · %d 粮",
                math.floor(gold + 0.5), math.floor(food + 0.5))

            -- 产出明细（2026-10-25，照 AoH3）：把合计拆成分项，让玩家知道钱从哪来
            if provinceData.isWasteland then
                refs.provIncomeDetail.text = "荒地无产出"
            else
                local parts = {}
                local baseGold = provinceData.baseGold or 0
                local baseFood = provinceData.baseFood or 0
                if baseGold > 0 or baseFood > 0 then
                    parts[#parts + 1] = string.format("基础 %d金/%d粮", baseGold, baseFood)
                end
                -- 建筑加成（经济类：集市/工坊加金，水利/仓廪加粮）
                if gs then
                    local okB, BuildingSystem = pcall(require, "systems.BuildingSystem")
                    if okB and BuildingSystem then
                        local okE, eg, ef = pcall(BuildingSystem.economicBonus, gs, provinceData)
                        if okE and ((eg or 0) > 0 or (ef or 0) > 0) then
                            parts[#parts + 1] = string.format("建筑 +%d金/+%d粮",
                                math.floor((eg or 0) + 0.5), math.floor((ef or 0) + 0.5))
                        end
                    end
                end
                -- 县令/郡守加成（面板只给整体提示，不重复算百分比）
                if gs then
                    local okG, LF = pcall(require, "systems.LocalFinance")
                    local okJ, CMD = pcall(require, "systems.CommanderySystem")
                    local govBonus, junBonus = 0, 0
                    if okG and LF and LF.governorTaxBonus then
                        local okv, v = pcall(LF.governorTaxBonus, gs, provinceData.id)
                        if okv then govBonus = v or 0 end
                    end
                    if okJ and CMD and CMD.junshouTaxBonus then
                        local okv, v = pcall(CMD.junshouTaxBonus, gs, provinceData.id)
                        if okv then junBonus = v or 0 end
                    end
                    local admin = math.max(govBonus, junBonus)
                    if admin ~= 0 then
                        parts[#parts + 1] = string.format("官吏 %+.0f%%", admin * 100)
                    end
                end
                -- 私吞（县令贪腐）：月结时从国库扣走的那部分
                local sip = provinceData.taxSiphon or 0
                if sip > 0 then
                    parts[#parts + 1] = string.format("私吞 -%d金", math.floor(sip + 0.5))
                end
                refs.provIncomeDetail.text = #parts > 0 and table.concat(parts, " · ") or ""

                -- 净粮行（2026-10-26）：拼在产出明细**之后**，只拼这一次——
                --   每次都从 parts 重建，不读旧 text，所以不会随刷新累积。
                do
                    local bal = provinceData.foodBalance
                    if bal then
                        refs.provIncomeDetail.text = string.format("%s\n本省净粮 %+.1f（人口 %d / 承载 %d）",
                            refs.provIncomeDetail.text, bal,
                            math.floor(provinceData.population or 0),
                            math.floor(provinceData.capacity or 0))
                    end
                end
            end

            -- 建筑列表（2026-10-25，照 AoH3）：直接列出来，不用再点「建筑与维护」
            -- 🔴 2026-12-04（用户："建筑模组没安装为什么还有建筑与维护"）：
            --   显示规则由**模组自己声明**（BuildingSystem.provincePanel）。
            --   模组关掉时转发层返回 showButton/showList = false，
            --   核心不再写"如果模组关了就不显示"的特判。
            do
                local lines = {}
                local okB, BuildingSystem = pcall(require, "systems.BuildingSystem")
                local panelCfg = nil
                if okB and BuildingSystem and BuildingSystem.provincePanel then
                    local okP, cfg = pcall(BuildingSystem.provincePanel)
                    if okP then panelCfg = cfg end
                end
                local showList = panelCfg and panelCfg.showList == true

                if showList and okB and BuildingSystem and BuildingSystem.get then
                    local okS, state = pcall(BuildingSystem.get, gs, provinceData.id)
                    if okS and state then
                        local Catalog = require("data.Buildings")
                        for _, def in ipairs(Catalog.list or {}) do
                            local b = state.buildings and state.buildings[def.id]
                            if b then
                                local status = ""
                                if b.active == false then status = "（停用）"
                                elseif (b.condition or 100) < 100 then
                                    status = string.format("（完整度%d%%）", math.floor(b.condition))
                                end
                                lines[#lines + 1] = def.name .. status
                            end
                        end
                        if state.queue then
                            local qdef = Catalog.get and Catalog.get(state.queue.buildingId)
                            lines[#lines + 1] = string.format("施工中：%s %d/%d月",
                                qdef and qdef.name or "?", state.queue.progress or 0,
                                state.queue.months or 0)
                        end
                    end
                end
                if showList then
                    refs.provBuildingList.text = #lines > 0
                        and ("建筑：" .. table.concat(lines, "、"))
                        or "建筑：无"
                end
            end
        end

        local pid = refs.gameState.playerFactionId
        local ownerId = provinceData.ownerId

        if provinceData.isWasteland then
            -- 沙漠废土：显示沙漠信息 + 恢复按钮（仅玩家可恢复）
            refs.provTerrain.text = "地形: 沙漠"
            refs.provOwner.text = "领主: 无主"
            refs.provInteract:Hide()
            refs.provActionHint.text = "沙漠之地：不可占领、无产出、不能驻军"
        elseif pid and ownerId == pid then
            -- 己方省：调军（征兵已删 —— 2026-09-21 用户：走顶栏「军队」）
            refs.provInteract:Hide()
            -- （2026-09-23）调军按钮已删：军队操作走左下角的军队面板，见 refs.btnMoveArmy 处注释
            -- 2026-10-11 M04：交战中守军在 battle.def，不能按 prov.garrison=0 误报「无驻军」
            if pBattle then
                refs.provActionHint.text = "交战中 · 守军正在抵抗"
            elseif (provinceData.garrison or 0) < 1 then
                refs.provActionHint.text = "无驻军 · 顶栏「军队」可征召"
            end
        elseif ownerId then
            -- 别国省：一整排国交行动（2026-09-16 用户："不只是现在的宣战"）
            refs.provInteract:Show()
            local owner = refs.gameState.getFaction and refs.gameState.getFaction(ownerId)
            refs.provActionHint.text = "对 " .. ((owner and owner.name) or "?") .. "：点行动即生效"
        else
            -- 无主之地
            refs.provInteract:Hide()
            refs.provActionHint.text = "无主之地：可派军前往占领"
        end
    end

    -- 顶部按顶栏**实测底边**校准（2026-09-21）：顶栏 minHeight 54 + flexWrap —— 窄屏换行会变高，
    --   写死 top=52 会压住换行后的资源行（和征召面板 syncArmyPanelTop 同一套做法）
    do
        local probe = refs.topDate or refs.topNation
        if probe then
            local lay = probe:GetAbsoluteLayout()
            if lay and lay.y and lay.h and lay.h > 0 then
                refs.provincePanel:SetStyle({ top = math.floor(lay.y + lay.h + 4) })
            end
        end
    end
    refs.provincePanel:Show()
end

function GameUI.hideProvincePanel()
    if refs.provincePanel then
        refs.provincePanel:Hide()
        refs.selectedProvinceId = nil
        refs.selectedOwnerId = nil
    end
end

--- Show the diplomacy overlay panel.
---   2026-09-16：不再逐个列国家（用户："这些国家为什么还在"）——
---   面板 = 「国交行动」栏 + 一句操作提示；对谁动手由"回地图点/涂抹哪个国家"决定
function GameUI.showDiplomacy(gameState)
    if not refs.diploOverlay then return end
    if GameUI.hideMessageCenter then GameUI.hideMessageCenter() end
    GameUI.hideNavigationMenu()
    refs.diploOverlay:Show()
end

function GameUI.hideDiplomacy()
    if refs.diploOverlay then
        refs.diploOverlay:Hide()
    end
end

function GameUI.toggleDiplomacy(gameState)
    if refs.diploOverlay and refs.diploOverlay:IsVisible() then
        GameUI.hideDiplomacy()
    else
        GameUI.showDiplomacy(gameState)
    end
end

function GameUI.isDiplomacyVisible()
    return refs.diploOverlay and refs.diploOverlay:IsVisible() or false
end

function GameUI.isProvincePanelVisible()
    return refs.provincePanel and refs.provincePanel:IsVisible() or false
end

return GameUI
