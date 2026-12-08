-- ============================================================================
-- WorldGenPanel.lua — 世界生成面板（编辑器内入口：随机生成国家并划分领土）
-- 参数：地图包 / 尺寸(预留) / 省数量(预留) / 势力数量 / 随机种子
-- 用法：WorldGenPanel.show({ root = ... , onApply = function(params) ... end })
--   params = { pack, size, provinces, factions, seed, factionCount }
--   面板只负责收集参数；"生成"由调用方执行（编辑器里 = 随机建国 + 划分领土）
-- ============================================================================

local UI = require("urhox-libs/UI")
local MapPack = require("data.MapPack")

local WorldGenPanel = {}

--- 当前打开的面板（防重入）
local current = nil

local PANEL_BG  = { 18, 22, 34, 245 }
local BORDER    = { 150, 120, 70, 220 }
local ROW_BG    = { 40, 44, 58, 225 }
local GOLD      = { 255, 200, 50, 255 }
local TEXT      = { 235, 232, 225, 255 }
local TEXT_DIM  = { 170, 178, 195, 210 }

-- 尺寸档位（2026-10-30 改：程序化生成较慢，上限锁 512）
-- 高度统一按上游规则 = 宽 × 0.625
-- 默认尺寸（预设表在 show() 里定义；这里只留默认值）
local DEFAULT_W, DEFAULT_H = 384, 384
local FACTION_OPTS = { "少", "中", "多" }
local FACTION_COUNTS = { 6, 12, 24 }

-- 地形参数档位（2026-10-30：换成 Cartographer 的真实参数）
--   板块数 / 山脉强度 / 海岸破碎度 / 侵蚀强度 是程序化生成器真正吃的参数
local PLATE_OPTS = { "少(大块)", "偏少", "标准", "偏多", "多(碎)" }
local PLATE_VALS = { 6, 10, 14, 20, 28 }
local MTN_OPTS   = { "平缓", "偏缓", "标准", "多山", "险峻" }
local MTN_VALS   = { 0.3, 0.65, 1.0, 1.5, 2.0 }
local COAST_OPTS = { "平直", "偏直", "标准", "曲折", "极碎" }
local COAST_VALS = { 0.15, 0.35, 0.55, 0.78, 1.0 }
local ERO_OPTS   = { "弱", "偏弱", "标准", "强", "极强" }
local ERO_VALS   = { 0.2, 0.55, 1.0, 1.5, 2.0 }
local CLIM_OPTS  = { "严寒", "偏冷", "适中", "偏热", "酷热" }
local CLIM_VALS  = { -0.9, -0.45, 0, 0.45, 0.9 }
local HUM_OPTS   = { "干旱", "偏干", "适中", "偏湿", "湿润" }
local HUM_VALS   = { -0.9, -0.45, 0, 0.45, 0.9 }

--- 打开世界生成面板
---@param opts table { root=Widget, onApply=function(params), mode="terrain"|"factions" }
function WorldGenPanel.show(opts)
    if current then return end
    opts = opts or {}
    local root = opts.root
    if not root then return end

    --- 通用确认弹窗（2026-11-21 新增，用户要求「开始生成地图」前先确认）。
    ---   样式与 WorldLibraryPanel 的 showDialog 保持一致。
    ---@param cfg table { title, body, primary={text,danger}, secondary={text}, onPrimary, onSecondary }
    local function showConfirm(cfg)
        local dialog
        local function dismiss()
            if dialog and dialog.parent then dialog.parent:RemoveChild(dialog) end
            dialog = nil
        end
        local function mkBtn(spec, isPrimary)
            local bg, hov
            if spec.danger then
                bg, hov = { 146, 58, 40, 235 }, { 176, 70, 48, 245 }
            elseif isPrimary then
                bg, hov = { 62, 110, 84, 235 }, { 78, 132, 100, 245 }
            else
                bg, hov = { 62, 66, 84, 230 }, { 84, 90, 112, 240 }
            end
            return UI.Button {
                -- 2026-12-07：离屏钩子要能定位确认框的主按钮
                id = isPrimary and "worldgenConfirmYes" or "worldgenConfirmNo",
                text = spec.text, width = 110, height = 38, fontSize = 13,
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
            width = cfg.width or 400, padding = 18, gap = 12,
            backgroundColor = { 28, 32, 46, 250 },
            borderRadius = 12, borderWidth = 1, borderColor = BORDER,
            children = {
                UI.Label { text = cfg.title, fontSize = 17, fontWeight = "bold",
                           fontFamily = "gufeng", fontColor = GOLD },
                UI.Label { text = cfg.body, fontSize = 12, fontColor = TEXT,
                           whiteSpace = "normal", lineHeight = 1.5 },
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
        -- 🔴 2026-11-21（用户："这个弹窗一开始是一个小的然后它变大"）：
        --   AddChild 只是把节点挂进 Yoga 树，**布局要等下一帧渲染时才计算** →
        --   第一帧弹窗按「未测量」的尺寸画出来（很小），下一帧才撑开。
        --   这里立刻算一次，弹窗一出现就是最终尺寸。
        if UI.Layout then UI.Layout() end
        return dismiss
    end

    -- 🔴 2026-11-24：mode 必须**提前定义** —— 下面的 sizeCap / MAX_PIXELS
    --   都按模式区分（区块模式可到 9600 宽），原来在第 653 行才定义，
    --   前面读到的全是 nil → 区块档位被截断成 1024。

    -- 🔴 2026-11-24：mode 必须**提前定义** —— 下面的 sizeCap / MAX_PIXELS
    --   都按模式区分（区块模式可到 9600 宽）。原来在函数末尾才定义，
    --   上面读到的全是 nil → 区块档位被截断成 1024（用户："应该提升"）。
    local mode = opts.mode or "factions"
    local isTerrain = (mode == "terrain")
    local isChunk = (mode == "chunk")

    -- 参数（暂存于面板；点"生成新世界"时回调）
    -- 🔴 2026-11-24：区块模式默认就用「巨型 1536²」——
    --   它生成只要 2 秒，默认给个像样的大陆（原来默认 384 太小）。
    local chunkDefault = (mode == "chunk") and 1536 or nil
    local params = {
        pack      = MapPack.activeId,
        width     = chunkDefault or DEFAULT_W,
        height    = chunkDefault or DEFAULT_H,
        provinces = 2,   -- 少/中/多（预留）
        factions  = 2,   -- 少/中/多
        seed      = tostring(math.random(1000, 9999)),
        -- 地形参数（2026-10-30 换成 Cartographer 真实参数）
        landPct   = 36,   -- 兼容旧字段；实际由 kindIdx 决定
        dispPct   = 35,   -- 岛屿离散度（CartoPort 路径用；分水岭路径改用下面三个）
        -- 🔴 2026-11-28（WorldBox 三层噪声）：
        --   主噪声决定大陆大小布局，细节噪声控制海岸崎岖度，额外噪声做微变化
        mainNoise   = 5,    -- 0~30：岛多且小 ←→ 大陆大且少
        detailNoise = 2,    -- 0~10：海岸平滑 ←→ 崎岖
        extraNoise  = 1,    -- 0~10：微变化
        -- 🔴 2026-11-29：地图类型（1=大陆/2=群岛/3=单一大陆/4=双大陆/5=三大陆/6=多大陆）
        kindIdx     = 1,
        -- 🔴 2026-11-29：板块数改由「地图类型」决定（plateRow 隐藏，不放进布局）。
        plateIdx  = 3,
        mtnIdx    = 3,
        coastIdx  = 3,
        eroIdx    = 3,
        climIdx   = 3,
        humIdx    = 3,
        tVariant  = 0,    -- 地形方案：同种子换细节
        -- 生成方式（2026-11-01）：快速=纯噪声（5 秒）/ 真实=板块造山+侵蚀（几十秒）
        source    = "noiseworld",
    }
    params.factionCount = FACTION_COUNTS[params.factions]

    local function close()
        if current and current.parent then
            current.parent:RemoveChild(current)
        end
        current = nil
    end

    -- 通用 "标签 标值 << >>" 行
    local function cycleRow(labelText, list, getIdx, setIdx)
        local valueLabel = UI.Label {
            text = list[getIdx()], fontSize = 13, width = 96, textAlign = "center",
            fontWeight = "bold", fontColor = GOLD,
        }
        local function refresh()
            valueLabel:SetText(list[getIdx()])
        end
        local function step(d)
            local n = #list
            setIdx(((getIdx() - 1 + d) % n) + 1)
            refresh()
        end
        local function arrow(txt, d)
            return UI.Button {
                text = txt, width = 34, height = 30, fontSize = 13,
                textColor = TEXT, backgroundColor = { 62, 66, 84, 230 },
                hoverBackgroundColor = { 84, 90, 112, 240 },
                borderRadius = 6,
                onClick = function() step(d) end,
            }
        end
        return UI.Panel {
            width = "100%", height = 38, flexDirection = "row", alignItems = "center", gap = 6,
            children = {
                UI.Label { text = labelText, fontSize = 12, flexGrow = 1, fontColor = TEXT_DIM },
                arrow("<<", -1),
                valueLabel,
                arrow(">>", 1),
            },
        }
    end

    -- 行：尺寸（宽、高分别可调，也能直接输入）
    --   2026-10-30：原来是「小/中/大」三档写死长宽比，用户要求长宽都能选且能输入。
    --   上限 512 是测出来的：再大手机上生成要几分钟。
    -- 上限 640（2026-10-30 实测下调）：
    --   原来放到 1024，玩家输 2560×1600 直接把引擎拖崩（OOM）。
    --   640×400 ≈ 26 万格，是这台机器上能稳定跑完的上限。
    --   ⚠️ 侵蚀是 格数 × 迭代次数，再大手机根本跑不完。
    -- 上限 1024（2026-11-01 放宽）：
    --   原 640 是早期实测结果，纯噪声路线 1024×1024 实测能跑完（生成 + 渲染约 2 分钟）。
    --   再大就需要改成分块生成，不在当前方案内。
    --   ⚠️ 真实版（cartographer）侵蚀是格数 × 迭代，1024 会非常慢，面板会提示。
    local SIZE_MIN, SIZE_MAX = 96, 1024
    local function sizeCap()
        -- 🔴 2026-11-24（用户："区块大陆生成的大小你应该提升"）：
        --   区块模式在 8×8 块网格上切省，Lua 内存只有约 150MB，
        --   所以宽度上限直接放到 9600（新世界同尺寸），高度上限 4096。
        --   ⚠️ 单边上限 9600，不是 4096 —— 原来 4096 会把「全球 9600×3840」截断。
        if mode == "chunk" then return 9600 end
        return SIZE_MAX
    end
    local function clampDim(v)
        v = math.floor(tonumber(v) or 0)
        local cap = sizeCap(); if v < SIZE_MIN then v = SIZE_MIN elseif v > cap then v = cap end
        return v
    end

    -- 预估耗时（按格数粗略换算；手机比开发机慢，这里给保守区间）
    -- 🔴 2026-11-24：按模式区分耗时估算
    --   区块模式实测 9600×3840（3686 万格）约 7 秒 → 每 100 万格约 0.19 秒
    --   其他模式沿用原公式（256×160 ≈ 15 秒的手机估法）
    local function estimateSec(w, h)
        local px = (w or 0) * (h or 0)
        if isChunk then
            return px / 1000000 * 0.19 + 1
        end
        -- 🔴 2026-12-07：原来的 15/40960 是"制图师真实模式"的老数据，
        --   分水岭不用制图师 —— 实测 512×512（26 万格）约 0.67 秒。
        --   照这个换算：每万格约 0.026 秒。原来把 384×384 说成 54 秒，实际不到 1 秒。
        return px / 10000 * 0.026 + 0.3
    end

    local function sizeInfo(w, h)
        local sec = estimateSec(w, h)
        if sec < 60 then
            return string.format("%d×%d · 约 %.0f 秒", w, h, sec)
        end
        return string.format("%d×%d · 约 %.0f 分钟", w, h, sec / 60)
    end

    -- 面积上限：1024×1024（2026-11-01 随单边上限一起放宽）。
    --   原来写 1024×640，但单边已被 clampDim 卡在 640 以内，这段等比缩小从未触发过。
    -- 🔴 2026-11-24（用户："区块大陆生成的大小你应该提升"）：
    --   总格数上限也按模式区分 —— 区块模式实测 9600×3840 只要 153MB / 7 秒，
    --   而快速/真实路线 105 万格就要几十秒，不能一起放。
    local MAX_PIXELS = (mode == "chunk") and (40 * 1000 * 1000) or (1024 * 1024)
    --- 把宽高同时压进预算（保持长宽比）
    local function clampPair(w, h)
        w, h = clampDim(w), clampDim(h)
        if w * h > MAX_PIXELS then
            local k = math.sqrt(MAX_PIXELS / (w * h))
            w = math.max(SIZE_MIN, math.floor(w * k))
            h = math.max(SIZE_MIN, math.floor(h * k))
        end
        return w, h
    end

    -- ── 尺寸选择（2026-10-31 重排）──────────────────────────────
    --   用户要求：不要挤在一条竖线上；预设直接标数字；自定义收起来。
    --   结构：标题(当前尺寸+耗时) / 预设胶囊(两列) / 「自定义」折叠区。
    -- 预设统一正方形 1:1（2026-10-31 用户要求）。
    --   理由：策略游戏里地图要反复看，正方形象征"各方向距离一样"——
    --   扩张时不会出现「东边太远、南边太近」。手机上竖屏横屏都好铺。
    --   各档像素数都压在 1024×1024=1048576 预算内。
    -- 2026-11-01 放宽上限后补了「巨型 768」「极限 1024」两档。
    local PRESETS
    if mode == "chunk" then
        -- 区块模式专用：块级切省，能吃大尺寸
        -- 🔴 2026-11-24（用户："尺寸跳跃太大"）：
        --   原来 384 → 1024 是 2.7 倍，中间是空的。现在按约 1.4 倍排，
        --   从 384 一路平滑到 9600×3840，每档都点得到。
        PRESETS = {
            { name = "小型", w = 384,  h = 384  },  -- 14.7 万格
            { name = "标准", w = 576,  h = 576  },  -- 33.2 万格
            { name = "较大", w = 768,  h = 768  },  -- 59.0 万格
            { name = "大型", w = 1024, h = 1024 },  -- 104.9 万格
            { name = "巨型", w = 1536, h = 1536 },  -- 235.9 万格
            { name = "超大", w = 2048, h = 2048 },  -- 419.4 万格
            { name = "极限", w = 3072, h = 3072 },  -- 943.7 万格
            { name = "巨型图", w = 4096, h = 4096 }, -- 1677.7 万格
            { name = "全球", w = 9600, h = 3840 },  -- 3686.4 万格（新世界同尺寸）
        }
    else
        PRESETS = {
            { name = "小型", w = 288, h = 288 },   -- 8.3 万格
            { name = "标准", w = 384, h = 384 },   -- 14.7 万格
            { name = "较大", w = 448, h = 448 },   -- 20.1 万格
            { name = "大型", w = 512, h = 512 },   -- 26.2 万格
            { name = "巨型", w = 768, h = 768 },   -- 59.0 万格
            { name = "极限", w = 1024, h = 1024 }, -- 104.9 万格
        }
    end
    local COLOR_IDLE = { 62, 66, 84, 230 }
    local COLOR_ACTIVE = { 138, 104, 46, 255 }

    local function matchPreset(w, h)
        for i, ps in ipairs(PRESETS) do
            if ps.w == w and ps.h == h then return i end
        end
        return nil
    end

    local sizeValueLabel = UI.Label {
        text = "", fontSize = 12, fontColor = GOLD, fontWeight = "bold",
    }
    local function refreshSizeValue()
        local sec = estimateSec(params.width, params.height)
        local t
        if sec < 60 then t = string.format("约 %.0f 秒", sec)
        else t = string.format("约 %.0f 分钟", sec / 60) end
        sizeValueLabel:SetText(string.format("%d × %d · %s", params.width, params.height, t))
    end

    local presetButtons = {}
    local function highlightPreset(idx)
        for i, b in ipairs(presetButtons) do
            if b then
                b:SetBackgroundColor(i == idx and COLOR_ACTIVE or COLOR_IDLE)
                b:SetProp("textColor", i == idx and { 255, 232, 180, 255 } or TEXT)
            end
        end
    end

    local function makePresetBtn(idx)
        local ps = PRESETS[idx]
        -- ⚠️ 不用 children 组合（Button 对自定义子节点的布局不可靠，实测整块面板塌成空条）。
        --   直接用单行文字：名字 + 两行数字用 \n 不好排，所以文字里带上尺寸。
        local btn = UI.Button {
            text = string.format("%s  %d×%d", ps.name, ps.w, ps.h),
            flexGrow = 1, height = 34, fontSize = 12, borderRadius = 8,
            textColor = TEXT,
            backgroundColor = COLOR_IDLE,
            hoverBackgroundColor = { 84, 90, 112, 240 },
            onClick = function()
                params.width, params.height = ps.w, ps.h
                refreshSizeValue()
                highlightPreset(idx)
            end,
        }
        presetButtons[idx] = btn
        return btn
    end

    local presetGrid = UI.Panel {
        width = "100%", flexDirection = "column", gap = 6,
        children = (function()
            -- ⚠️ 不用 flexWrap："wrap" + 自动高度会让 Yoga 算出 NaN（实测整块面板塌成空条）。
            --   改成固定两列 × 三行，布局完全确定。
            local rows = {}
            for r = 1, math.ceil(#PRESETS / 2) do
                local rowChildren = {}
                for c = 1, 2 do
                    local i = (r - 1) * 2 + c
                    if PRESETS[i] then
                        rowChildren[c] = makePresetBtn(i)
                    else
                        rowChildren[c] = UI.Panel { flexGrow = 1 }
                    end
                end
                rows[r] = UI.Panel {
                    width = "100%", flexDirection = "row", gap = 6,
                    children = rowChildren,
                }
            end
            return rows
        end)(),
    }

    refreshSizeValue()
    local mIdx = matchPreset(params.width, params.height)
    highlightPreset(mIdx)

    -- 尺寸区整块（标题 + 预设网格）
    --   ⚠️ 之前替换代码时漏掉了这个赋值，sizeRow 变成 nil，
    --      面板 children 里出现 nil → Yoga 布局算出 NaN → 整块面板塌成空条。
    --   2026-12-05 手机适配：单独包一层定宽容器（Yoga 不允许节点有两个父节点，
    --   所以尺寸区不能同时塞进左右两栏，由外层单独放在左栏）。
    local function makeSizePanel()
        return UI.Panel {
            width = "100%", flexDirection = "column", gap = 6,
            children = {
                UI.Panel {
                    width = "100%", height = 20, flexDirection = "row", alignItems = "center", gap = 6,
                    children = {
                        UI.Label { text = "地图尺寸", fontSize = 12, fontColor = TEXT_DIM },
                        sizeValueLabel,
                    },
                },
                presetGrid,
            },
        }
    end

    -- 行：数字滑条（陆地占比 / 岛屿离散度用 0~100 数字，比文字档位精确）
    local function pctSliderRow(labelText, getPct, setPct, hintText)
        local valueLabel = UI.Label {
            text = tostring(getPct()) .. "%", fontSize = 12, width = 42,
            textAlign = "right", fontWeight = "bold", fontColor = GOLD,
        }
        local slider = UI.Slider {
            width = 100, height = 30, min = 0, max = 100, step = 1,
            value = getPct(),
            trackHeight = 6, thumbSize = 16,
            onChange = function(self, v)
                local n = math.floor(v + 0.5)
                setPct(n)
                valueLabel:SetText(tostring(n) .. "%")
            end,
        }
        -- ⚠️ 两列布局后每列只有约 270px：原来「标签72 + 滑条150 + 数值56 + 提示」
        --   放不下，标签被压成两个字、提示竖着换行。
        --   改成：第一行标签+滑条+数值，提示单独一行小字。
        local children = {
            UI.Panel {
                width = "100%", height = 30, flexDirection = "row", alignItems = "center", gap = 6,
                children = {
                    UI.Label { text = labelText, fontSize = 12, flexGrow = 1, fontColor = TEXT_DIM },
                    valueLabel,
                },
            },
            UI.Panel {
                width = "100%", height = 28, flexDirection = "row", alignItems = "center", gap = 6,
                children = {
                    slider,
                    hintText and UI.Label {
                        text = hintText, fontSize = 9, flexGrow = 1,
                        whiteSpace = "normal", fontColor = TEXT_DIM,
                    } or UI.Panel {},
                },
            },
        }
        return UI.Panel {
            width = "100%", flexDirection = "column", gap = 2,
            children = children,
        }
    end

    -- 行：地形参数
    -- 🔴 2026-11-29（用户："把陆地占比改成世界盒子那样的地图类型"）：
    --   原来「陆地占比」滑杆 + 「大陆数」下拉 + 「地图模板」下拉三者互相打架：
    --     · 陆地占比和大陆数冲突（选 1 块时实际陆地只有 10.7%）
    --     · 地图模板定义了但底层根本不读
    --   现在合并成**一个「地图类型」预设**，每个预设背后是一组固定参数：
    --     { 陆地占比, 大陆数, 碎岛阈值 }
    --   玩家只需要选一个词，不用理解参数之间的关系。
    --   plates：板块数决定大陆被切成几块。
    --   landSource：
    --     "carto" = 制图师板块造陆（大块陆地，适合大陆/单一/双/三/多）
    --     "noise" = WorldBox 三层高频噪声（真正碎成岛屿群）
    --   ⚠️ 实测：制图师再怎么调板块数也造不出真正的群岛 —— 它造的永远是大块大陆，
    --      降碎岛阈值只会让大块更完整。群岛必须走高频噪声那条路。
    -- 🔴 2026-12-07：每一项都明确给 template —— 原来只有"群岛"带 template，
    --   其余全落到 WatershedProvince 的默认 continent，选了长得一模一样
    --   （用户："地图类型好像根本没有用"）。
    local MAP_KINDS = {
        { label = "大陆",     template = "continent",   landPct = 36 },
        { label = "群岛",     template = "archipelago", landPct = 40 },
        { label = "单一大陆", template = "single",      landPct = 35 },
        { label = "双大陆",   template = "dual",        landPct = 36 },
        { label = "三大陆",   template = "triple",      landPct = 36 },
        { label = "多大陆",   template = "many",        landPct = 40 },
    }
    local kindRow = cycleRow("地图类型",
        (function()
            local t = {}
            for i, k in ipairs(MAP_KINDS) do t[i] = k.label end
            return t
        end)(),
        function() return params.kindIdx end,
        function(v) params.kindIdx = v end)

    -- 🔴 2026-11-29：删掉「岛屿离散度」滑杆。
    --   它只在 opts.usePlates == false 那条死路径里被读（WorldGenLua 870-900），
    --   区块大陆走 useWatershed 路径，滑杆拖到底也不会有任何变化（用户实测确认）。
    --   陆地形状现在由「地图类型」预设决定 —— 那才是有真正效果的控制项。
    -- 🔴 2026-11-28：WorldBox 三层噪声（分水岭路径用）
    local mainRow = pctSliderRow("主噪声（大陆大小）",
        function() return params.mainNoise * 100 // 30 end,
        function(v) params.mainNoise = math.floor(v * 30 / 100 + 0.5) end,
        "低=岛多且小  高=大陆大且少")
    local detailRow = pctSliderRow("细节噪声（海岸）",
        function() return params.detailNoise * 10 end,
        function(v) params.detailNoise = math.floor(v / 10 + 0.5) end,
        "低=海岸平滑  高=崎岖锋利")
    local extraRow = pctSliderRow("额外噪声（微变化）",
        function() return params.extraNoise * 10 end,
        function(v) params.extraNoise = math.floor(v / 10 + 0.5) end,
        "低=变化少  高=变化多")
    local plateRow = cycleRow("板块数量", PLATE_OPTS,
        function() return params.plateIdx end,
        function(v) params.plateIdx = v end)
    local mtnRow = cycleRow("山脉强度", MTN_OPTS,
        function() return params.mtnIdx end,
        function(v) params.mtnIdx = v end)
    local coastRow = cycleRow("海岸曲折", COAST_OPTS,
        function() return params.coastIdx end,
        function(v) params.coastIdx = v end)
    local eroRow = cycleRow("侵蚀强度", ERO_OPTS,
        function() return params.eroIdx end,
        function(v) params.eroIdx = v end)
    local climRow = cycleRow("气候", CLIM_OPTS,
        function() return params.climIdx end,
        function(v) params.climIdx = v end)
    local humRow = cycleRow("湿润度", HUM_OPTS,
        function() return params.humIdx end,
        function(v) params.humIdx = v end)

    -- 行：生成方式（2026-11-01 用户要求）
    --   快速 = 纯噪声 + 汇流（nw384 实测 5.5 秒 / 43 河 / 73 城）
    --   真实 = Cartographer 板块造山 + 侵蚀（384² 要几十秒，山系成链、河谷被切出来）
    -- 侵蚀强度和板块数量只有真实版吃，快速版会隐藏这两行避免误导。
    local srcLabel = UI.Label {
        text = "", fontSize = 12, flexGrow = 1, fontWeight = "bold", fontColor = GOLD,
    }
    local srcNote = UI.Label {
        text = "", fontSize = 10, width = "100%", whiteSpace = "normal", fontColor = TEXT_DIM,
    }
    local function refreshSourceUI()
        local real = (params.source == "cartographer")
        local block = false
        -- 耗时随尺寸急剧变化，提示按当前尺寸给（2026-11-01 放宽上限后加）
        local px = (params.width or 384) * (params.height or 384)
        local sizeHint
        if block then
            -- 区块模式几乎不吃尺寸：没有高程/河流计算
            sizeHint = ""
        elseif px >= 700000 then
            sizeHint = "，这个尺寸手机会很慢"
        elseif px >= 300000 then
            sizeHint = "，手机上可能需要几分钟"
        else
            sizeHint = ""
        end
        if block then
            srcLabel:SetText("区块（随机地块 + 一步切省）")
            srcNote:SetText("不生成高程/河流，只有平坦彩色区块；速度极快，适合超大尺寸。")
        elseif real then
            srcLabel:SetText("真实（板块造山 + 侵蚀）")
            srcNote:SetText("地形走向更真实，同尺寸慢约 5~10 倍" .. sizeHint .. "。")
        else
            srcLabel:SetText("快速（纯噪声 + 汇流）")
            srcNote:SetText("无侵蚀，河谷贴在地表" .. sizeHint .. "。")
        end
        -- 🔴 2026-12-07：「地形世界」走分水岭，快速/真实两种方式最终都进 WatershedProvince，
        --   板块与侵蚀对分水岭无效 → 不再按 source 显示它们（否则会盖掉之前的 Hide）。
        if isTerrain then
            if plateRow.Hide then plateRow:Hide() end
            if eroRow.Hide then eroRow:Hide() end
        elseif real then
            if plateRow.Show then plateRow:Show() end
            if eroRow.Show then eroRow:Show() end
        else
            if plateRow.Hide then plateRow:Hide() end
            if eroRow.Hide then eroRow:Hide() end
        end
    end
    local srcQuickBtn, srcRealBtn
    srcQuickBtn = UI.Button {
        text = "快速", height = 32, fontSize = 13, borderRadius = 8,
        flexGrow = 1, flexBasis = 0,
        textColor = TEXT, backgroundColor = COLOR_ACTIVE,
        hoverBackgroundColor = { 84, 90, 112, 240 },
        onClick = function(self)
            params.source = "noiseworld"
            srcQuickBtn:SetBackgroundColor(COLOR_ACTIVE)
            srcRealBtn:SetBackgroundColor(COLOR_IDLE)
            refreshSourceUI()
        end,
    }
    srcRealBtn = UI.Button {
        text = "真实", height = 32, fontSize = 13, borderRadius = 8,
        flexGrow = 1, flexBasis = 0,
        textColor = TEXT, backgroundColor = COLOR_IDLE,
        hoverBackgroundColor = { 84, 90, 112, 240 },
        onClick = function(self)
            params.source = "cartographer"
            srcRealBtn:SetBackgroundColor(COLOR_ACTIVE)
            srcQuickBtn:SetBackgroundColor(COLOR_IDLE)
            refreshSourceUI()
        end,
    }
    local sourceRow = UI.Panel {
        width = "100%", flexDirection = "column", gap = 6,
        children = {
            UI.Panel {
                width = "100%", height = 20, flexDirection = "row", alignItems = "center", gap = 6,
                children = {
                    UI.Label { text = "生成方式", fontSize = 12, fontColor = TEXT_DIM },
                    srcLabel,
                },
            },
            UI.Panel {
                width = "100%", flexDirection = "row", gap = 6,
                children = { srcQuickBtn, srcRealBtn },
            },
            srcNote,
        },
    }

    -- 行：势力数量（显示 档位 + 具体国数）
    local factionRow = cycleRow("势力数量", FACTION_OPTS,
        function() return params.factions end,
        function(v) params.factions = v; params.factionCount = FACTION_COUNTS[v] end)

    -- 行：种子（输入框 + 随机按钮）
    local seedField = UI.TextField {
        width = 120, height = 32, value = params.seed,
        onChange = function(self, value)
            params.seed = value
        end,
    }
    local seedRow = UI.Panel {
        width = "100%", height = 38, flexDirection = "row", alignItems = "center", gap = 6,
        children = {
            UI.Label { text = "随机种子", fontSize = 12, flexGrow = 1, fontColor = TEXT_DIM },
            seedField,
            UI.Button {
                text = "随机", width = 56, height = 30, fontSize = 12,
                textColor = TEXT, backgroundColor = { 62, 66, 84, 230 },
                hoverBackgroundColor = { 84, 90, 112, 240 },
                borderRadius = 6,
                onClick = function()
                    params.seed = tostring(math.random(1000, 9999))
                    seedField:SetText(params.seed)
                end,
            },
        },
    }

    -- 两种用途（2026-10-29 用户定名）：
    --   mode = "terrain"  「地形世界」：换新大陆（制图师地形，不建国）
    --   mode = "factions" 「生成势力」：在不改动的地图上随机建国并划分领土
    --   mode = "chunk"    「区块大陆」：只有陆/海 + 随机省份，可生成超大尺寸
    --   ⚠️ mode/isTerrain/isChunk 在函数开头定义（尺寸上限那里要用）
    local titleText  = isChunk and "区块大陆"
        or (isTerrain and "生成世界" or "生成势力")
    local actionText = isChunk and "开始生成区块大陆"
        or (isTerrain and "开始生成世界" or "开始生成势力")
    local hintText
    if isChunk then
        hintText = "只生成陆地/海洋，不切省份（无地形起伏），速度极快，可生成超大尺寸；用「生成省份」再划分。"
    elseif isTerrain then
        hintText = "生成带高程/河流/群系的地形世界（换掉当前地图，国家清空）；用「生成省份」划分省份。"
    else
        hintText = "不改变地图：在现有大陆上按邻接关系随机建国并划分全部领土。"
    end

    local genBtn = UI.Button {
        id = "worldgenStartBtn",
        text = actionText, width = "100%", height = 44, fontSize = 15,
        fontFamily = "gufeng", fontWeight = "bold", textColor = { 250, 234, 214, 255 },
        backgroundColor = { 146, 58, 40, 230 },
        hoverBackgroundColor = { 176, 70, 48, 240 },
        pressedBackgroundColor = { 120, 44, 32, 240 },
        borderRadius = 8,
        onClick = function()
            -- 🔴 生成前最后一道校验：输入框可能还停在非法值上（用户没失焦就点了按钮）
            local fw, fh = clampPair(params.width, params.height)
            params.width, params.height = fw, fh
            local kind = MAP_KINDS[params.kindIdx] or MAP_KINDS[1]
            local p = {
                pack = params.pack,
                width = fw,
                height = fh,
                provinces = params.provinces,
                factions = params.factions,
                factionCount = params.factionCount,
                seed = tonumber(params.seed) or params.seed,
                -- 地形参数（2026-10-30：全部对应 Cartographer 的真实输入）
                -- 🔴 2026-11-29：「地图类型」预设一次决定这三项
                --   （原来陆地占比滑杆 / 大陆数下拉 / 地图模板三者互相打架）
                landRatio      = kind.landPct / 100.0,
                continentCount = kind.continents,
                minIslandPct   = kind.minIslandPct,
                plates         = kind.plates,
                -- 陆地来源：carto = 制图师板块；noise = 三层高频噪声（群岛）
                landSource     = kind.landSource,
                mapTemplate    = kind.template,
                dispersion = params.dispPct,
                -- WorldBox 三层噪声（分水岭路径用）
                mainNoise   = params.mainNoise,
                detailNoise = params.detailNoise,
                extraNoise  = params.extraNoise,
                mountains  = MTN_VALS[params.mtnIdx],
                coastRough = COAST_VALS[params.coastIdx],
                erosion    = ERO_VALS[params.eroIdx],
                climate    = CLIM_VALS[params.climIdx],
                humidity   = HUM_VALS[params.humIdx],
                tVariant   = params.tVariant,
                source     = params.source,
            }
            if isChunk then
                -- 🔴 2026-11-25（用户："岛屿离散度怎么没有用啊"）：
                --   原来离散度只控制**块大小**（4/8/16），完全不改变岛屿分布 →
                --   拖动滑杆只让边界变细变粗，陆地还是一整块，所以"没有用"。
                --
                --   现在：
                --     · 块大小**固定 8×8**（边界精度不随离散度变）
                --     · 离散度传给生成器，用来调**噪声频率** → 真正控制陆地碎不碎
                p.blockSize = 8
            end
            -- 🔴 2026-11-21（用户："给你生成地图然后点击开始生成那个地方没有弹窗户"）：
            --   「生成地图」会顶替当前地图、清空国家，是不可撤销的操作 →
            --   先弹确认框。在确认里顺带把旧世界的内存释放掉，
            --   避免连续生成两次大尺寸时 OOM。
            local function startGenerate()
                close()
                if isTerrain then
                    local RWP = require("systems.RuntimeWorldPack")
                    if RWP.releasePrevious then RWP.releasePrevious() end
                end
                if opts.onApply then opts.onApply(p) end
            end
            if isTerrain or isChunk then
                showConfirm {
                    title = "顶替当前地图？",
                    body = string.format(
                        "将生成 %d×%d 的新大陆，当前地图和全部省份会被替换，"
                            .. "国家也会清空。\n此操作无法撤销。",
                        fw, fh),
                    primary = { text = "仍要生成", danger = true },
                    secondary = { text = "取消" },
                    onPrimary = startGenerate,
                }
            else
                startGenerate()
            end
        end,
    }

    local closeBtn = UI.Button {
        text = "×", width = 30, height = 30, fontSize = 16,
        textColor = TEXT, backgroundColor = { 0, 0, 0, 0 },
        hoverBackgroundColor = { 90, 50, 45, 200 },
        borderRadius = 6,
        onClick = function() close() end,
    }

    -- 按用途隐藏无关的行（用 Show/Hide，不改 props.display）
    local terrainRows = { sourceRow, mainRow, detailRow, extraRow, plateRow, mtnRow, coastRow, eroRow, climRow, humRow }
    -- 注：两列容器本身不单独隐藏——它的子行 Hide 后容器会自然塌缩
    if isChunk then
        -- 🔴 2026-11-24（用户："这个区块大陆点完之后也是有配一些调制的东西
        --   什么聚散程度啊之类的东西呃还可以调大小"）：
        --   区块模式只暴露 3 项：尺寸 / 陆地占比 / 岛屿离散度。
        --   板块/侵蚀/气候这些只对真实地形有意义，全部隐藏。
        if factionRow.Hide then factionRow:Hide() end
        if sourceRow.Hide then sourceRow:Hide() end
        if plateRow.Hide then plateRow:Hide() end
        if mtnRow.Hide then mtnRow:Hide() end
        if coastRow.Hide then coastRow:Hide() end
        if eroRow.Hide then eroRow:Hide() end
        if climRow.Hide then climRow:Hide() end
        if humRow.Hide then humRow:Hide() end
    elseif isTerrain then
        if factionRow.Hide then factionRow:Hide() end
        -- 🔴 2026-12-07（用户："这些噪声我感觉也没什么用…海岸曲折删掉…气候也没用删掉"）：
        --   「地形世界」现在走分水岭，它**只吃** template / mainNoise / detailNoise / extraNoise。
        --   下面这些是制图师（CartoPort）的参数，分水岭一个都不用 ——
        --   面板上留着只会让人以为调了有用（实测调了完全没变化）。
        if plateRow.Hide then plateRow:Hide() end
        if mtnRow.Hide then mtnRow:Hide() end
        if coastRow.Hide then coastRow:Hide() end
        if eroRow.Hide then eroRow:Hide() end
        if climRow.Hide then climRow:Hide() end
        if humRow.Hide then humRow:Hide() end
        -- 🔴 2026-12-07 修正：「生成方式（快速/真实）」**必须保留** ——
        --   它选的不是参数，是走分水岭还是 CartoPort（制图师）两条不同代码路径。
        --   上一轮误把它一起隐藏了，导致两个面板长得一样。
        refreshSourceUI()
    else
        for _, row in ipairs(terrainRows) do
            if row.Hide then row:Hide() end
        end
    end

    -- 手机适配（2026-12-05 用户："手机上生成按钮太大超出边框无法点击"）：
    --   UI 逻辑高度在手机上只有约 560~720，固定 560 宽 + 竖向堆叠的 ~800 高
    --   会把底部按钮挤出屏幕。现在：宽度卡屏宽留边、高度上限 = 屏高 - 32，
    --   左右两栏放内容，放不下时中间区域滚动，底部按钮固定可见。
    local screenW = (UI.GetWidth and UI.GetWidth()) or 900
    local screenH = (UI.GetHeight and UI.GetHeight()) or 720
    -- 🔴 2026-12-07（用户："这个框也太小了不要显示后边的可以把那个放满整个屏幕"）：
    --   原来卡 720 宽 → 桌面端只占屏幕一半，右侧参数被挤得要滚动。
    --   现在占满屏宽留边（宽屏最多 1400），左栏尺寸/方式/类型，右栏只放噪声。
    local padW = math.floor(screenW) - 48
    local panelW = math.max(360, math.min(1400, padW))
    local panelMaxH = math.max(360, math.floor(screenH) - 48)
    -- 面板固定占满这个高度（Yoga 要靠确定高度才能给 ScrollView 分剩余空间），
    -- 但窄屏竖着放内容时所需高度更大 —— 两者取小，保证按钮不会被推出屏幕外。
    -- 左栏：尺寸面板 + 生成方式 + 地图类型（后者新增，+90 高）
    local contentH = 40 + 20 + 14 * 2 + 8 * 4 + 20 + 12 + 44 + 90
        + ((isChunk and 270) or (isTerrain and 330) or 250) + 1 + 1
    local panelH = math.min(panelMaxH, contentH)
    -- ScrollView 内百分比宽度没有参照物（WorldLibraryPanel 同款坑），给固定像素宽
    local innerW = panelW - 30

    -- 左栏：地图尺寸。右栏：地形参数 + 种子 + 提示。
    --   两栏内容各自撑高，外层 ScrollView 放不下时滚动。
    --   「生成势力」不改地图 → 尺寸栏隐藏、右栏铺满（旧行为：sizeRow 在 terrainRows 里被隐藏）
    local showSize = isChunk or isTerrain
    local leftW = showSize and math.floor((innerW - 12) / 2) or 0
    local sizeCol = UI.Panel {
        width = leftW,
        flexShrink = 0, flexDirection = "column", gap = 6,
        children = { makeSizePanel(), sourceRow, kindRow },
    }
    if not showSize then sizeCol:Hide() end
    -- ⚠️ 数组里不能塞 nil（Yoga 会崩）→ 用显式构造
    local paramChildren = {}
    if not showSize then
        -- 生成势力模式没有左栏 → 方式/类型改在右栏显示（否则控件消失）
        paramChildren[#paramChildren + 1] = sourceRow
        paramChildren[#paramChildren + 1] = kindRow
    end
    for _, row in ipairs({ mainRow, detailRow, extraRow, coastRow, climRow, factionRow, seedRow }) do
        paramChildren[#paramChildren + 1] = row
    end
    paramChildren[#paramChildren + 1] = UI.Label {
        text = hintText,
        fontSize = 10, width = "100%", whiteSpace = "normal", fontColor = TEXT_DIM,
    }
    local paramCol = UI.Panel {
        width = showSize and (innerW - leftW - 12) or innerW,
        flexShrink = 0, flexDirection = "column", gap = 6,
        children = paramChildren,
    }

    local panel = UI.Panel {
        -- 固定像素宽度（不用百分比 + maxWidth：实测 Yoga 会算出 NaN，面板塌成空条）
        width = panelW,
        -- ⚠️ 必须给确定高度：Yoga 不会把 maxHeight 当主轴尺寸分配空间，
        --   里面 flexGrow+flexBasis=0 的 ScrollView 会拿不到剩余高度（按钮被挤出去）。
        height = panelH,
        backgroundColor = PANEL_BG,
        borderRadius = 12, borderWidth = 1, borderColor = BORDER,
        padding = 14, gap = 8,
        children = {
            UI.Panel {
                flexDirection = "row", alignItems = "center", width = "100%",
                children = {
                    UI.Label { text = titleText, fontSize = 18, flexGrow = 1,
                               fontFamily = "gufeng", fontWeight = "bold", fontColor = GOLD },
                    closeBtn,
                },
            },
            UI.Divider { color = { 110, 82, 50, 160 }, thickness = 1 },
            -- 参数区：左右两栏；放不下时这一块滚动，底部「开始生成」始终可见
            UI.ScrollView {
                width = "100%", flexGrow = 1, flexBasis = 0, flexShrink = 1,
                scrollX = false, scrollY = true, showScrollbar = true,
                children = {
                    UI.Panel {
                        width = innerW, flexDirection = "row", alignItems = "flex-start", gap = 12,
                        children = { sizeCol, paramCol },
                    },
                },
            },
            UI.Divider { color = { 110, 82, 50, 120 }, thickness = 1 },
            genBtn,
        },
    }

    local overlay = UI.Panel {
        id = "worldGenOverlay",
        position = "absolute", top = 0, left = 0, right = 0, bottom = 0,
        backgroundColor = { 0, 0, 0, 150 },
        alignItems = "center", justifyContent = "center",
        pointerEvents = "auto",
        children = { panel },
    }
    root:AddChild(overlay)
    current = overlay
end

return WorldGenPanel
