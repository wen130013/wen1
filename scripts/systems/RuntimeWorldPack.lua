-- RuntimeWorldPack.lua —— 把运行时生成的世界装成一个可用的地图包
--
-- 用途：编辑器里点「生成随机世界」时调用。生成 → 立即成为当前地图，
--       不用重启、不用落盘（内存里的 Image 直接喂给 MapPack）。
--
-- 关键限制（必须知道）：
--   ⚠️ ProvinceId 位图是**内存 Image**，不是磁盘文件。MapShaderRenderer 用
--      cache:GetResource("Texture2D", path) 从资源系统取图 —— 走不通。
--      所以这里把 Image 转成 Texture2D，再让 MapPack 指向它。
--      （MapShaderRenderer 目前只认路径；见下方 SetRuntimeImages 的接线说明。）
--   ⚠️ 省份数据是**运行时 table**，不是 require 的分片。Provinces.reload() 需要
--      一个"从内存表读"的口子。
--
-- 本模块只负责**生成并持有**数据；真正让渲染器用上它，要配合 MapPack/Provinces 的运行时注入。

local M = {}

local WorldGenLua = require("systems.WorldGenLua")
local HeightmapSource = require("systems.HeightmapSource")
local CartographerSource = require("systems.CartographerSource")
local NoiseWorld = require("gen.noiseworld")

--- 地形来源：
---   'noiseworld'（纯噪声 + 汇流，2026-11-01 起为默认；384² 约 5 秒）
---   'cartographer'（板块造山 + 侵蚀，慢但地形走向更真实；384² 要几十秒）
---   'heightmap'（Azgaar 真实地球高度图，保留兼容）
---   'noise'（旧的 WorldGenLua 内置噪声，参数全部不生效，仅兜底）
M.SOURCE = "noiseworld"

--- 生成过程的性能/调试日志开关（2026-10-29）
--- 用户反馈「点按钮出来一堆调试的东西」→ 默认关闭。
--- 需要排查时：RWP.DEBUG = true，或环境变量 SHOT_RWP_DEBUG=1
M.DEBUG = false

--- 仅调试模式输出（替换裸 print，避免刷屏）
local function dlog(fmt, ...)
    if not M.DEBUG then return end
    print(string.format(fmt, ...))
end
M._dlog = dlog

---@class RuntimeWorld
---@field W number
---@field H number
---@field seed number
---@field terrainTex Texture2D
---@field idTex Texture2D
---@field terrainImg Image
---@field idImg Image
---@field provinces table   -- { {id, center, area, polygon, neighbors}, ... }
---@field provinceCount number
---@field fellBack boolean|nil  -- true = 高度图缺失走了噪声回退，地形参数未生效

--- 生成一个世界（纯计算 + 两张纹理），不接进地图
---@param seed number
---@param opts table|nil { w, h, provinceCount, source }
---@return RuntimeWorld
function M.generate(seed, opts)
    opts = opts or {}
    local W = math.floor(opts.w or 600)
    local H = math.floor(opts.h or 300)
    local nProv = math.floor(opts.provinceCount or 400)

    -- 🔴 2026-11-24（浏览器报 [abort] OOM）：
    --   区块模式的峰值内存 ≈ 每格 74 字节（land+ids 两条 Lua 数组 + 两张 Image + 纹理）。
    --   浏览器通常只有 2GB 可用，超过就整个页面崩掉、连提示都没有。
    --   这里**前置拦截**，宁可拒绝也不让浏览器崩。
    -- 🔴 2026-11-24（大块方案）：区块模式在 1/8 网格上切省，
    --   内存从 2GB 降到约 250MB，所以上限可以放宽到 4000 万格。
    local MAX_PIXELS = 40 * 1000 * 1000
    if W * H > MAX_PIXELS then
        local msg = string.format(
            "尺寸太大：%dx%d = %.0f 万格，超出浏览器内存（上限约 3000 万格）",
            W, H, W * H / 10000)
        print("[RWP] ⚠️ " .. msg)
        return nil, msg
    end

    local t0 = os.clock()
    local elev, biome, land, acc, RW, RH
    -- 海平面 / 陆地高差（笔刷「降低」造水、山峰抬到雪线都要用）。
    --   noiseworld 会返回真实值；其他来源为空时由下方按地图推一个估计值。
    local sea, landRange
    local source = opts.source or M.SOURCE
    -- 降级标记：噪声回退路径**不接收**任何地形参数（landRatio / dispersion /
    -- relief / climate / humidity 全部失效）。上层要据此给用户可见提示，
    -- 否则调什么都没反应，看起来像面板坏了。
    local fellBack = false
    -- 区块模式标记：地形是随机平坦区块（无高程起伏/河流/生物群系）
    local chunkMode = false
    ---@type table|nil
    local chunkBlock = nil   -- 块级切省结果（BW/BH/BLOCK/ids）
    ---@type table|nil
    local chunkBlockLand = nil  -- 块级陆海（BW×BH 布尔）
    -- 纯噪声路线的附加产物（河道/道路/城市），渲染叠层要用
    local nw = nil
    if source == "noiseworld" then
        -- 🔴 2026-12-07（用户："先接瓣方案到快速模式"）：
        --   给了 mapTemplate + continentCount 时，先用瓣方案算出「哪块是陆地」，
        --   再把这张遮罩交给 NoiseWorld —— 高程仍由噪声生成，大陆数量由瓣精确控制。
        local landMask = nil
        if opts.mapTemplate then
            local WS = require("systems.WatershedProvince")
            local TPL_K = {
                single = 1, dual = 2, triple = 3, many = 6, continent = 3,
            }
            local K = TPL_K[opts.mapTemplate]
                or tonumber(opts.continentCount)
                or 3
            local ratio = math.max(0.15, math.min(0.65, opts.landRatio or 0.42))
            local landF, conts, owner = WS.buildLobeField(W, H, seed, K, ratio)
            -- 每块大陆按份额独立配额（全局分位会让小大陆整块落选）
            landMask = WS.lobeMask(landF, owner, conts, W, H, ratio)
            print(string.format("[RWP] 瓣遮罩：模板=%s K=%d 陆地 %.1f%%",
                opts.mapTemplate, K, ratio * 100))
        end
        local result = NoiseWorld.generate({
            width = W, height = H, seed = seed,
            landRatio  = opts.landRatio,
            riverDensity = opts.riverDensity,
            mountainLevel = opts.mountains,
            climate    = opts.climate,
            humidity   = opts.humidity,
            tVariant   = opts.tVariant,
            progress   = opts.progress,
            landMask   = landMask,
        })
        nw = result
        elev, biome, land, acc, RW, RH = result.elev, result.biome, result.land,
            result.flow, result.W, result.H
        sea, landRange = result.sea, result.landRange
    elseif source == "cartographer" then
        -- opts.progress 由编辑器传入（协程分帧用）；无头测试不传时为 nil
        local ce, cb, cl, ca, cw, ch = CartographerSource.generate(seed, W, H, opts)
        if ce then
            elev, biome, land, acc = ce, cb, cl, ca
            RW, RH = cw or W, ch or H
        else
            print("[RWP] ⚠️ Cartographer 生成失败，回退到噪声")
            source = "noise"
            fellBack = true
        end
    elseif source == "heightmap" then
        local hs, hb, hl, ha, hw, hh = HeightmapSource.generate(seed, W, H, opts)
        if hs then
            elev, biome, land, acc = hs, hb, hl, ha
            RW, RH = hw or W, hh or H
        else
            print("[RWP] ⚠️ 高度图不可用，回退到噪声（地形参数全部不生效）")
            source = "noise"
            fellBack = true
        end
    elseif source == "chunkworld" then
        -- 🔴 2026-11-24（用户："区块地形我们就随机生成好了…是不是能生成很大的"）：
        --   「区块」模式 —— **不跑高程/河流/生物群系**，只做「随机区块 + 上色」。
        --   代价是地形没有起伏、没有山脉河谷；收益是几乎不要生成时间，
        --   于是可以把尺寸上限从 1024 抬到 2048 / 4096。
        --
        --   🔴 2026-11-24（用户："我不是要任何的地形…只是一个哪里是陆地哪里是海洋"）：
        --     只返回 land（陆/海二值），**不分配 elev** —— 3686 万格的一条数组就是 1GB。
        --     elev = nil 是"没有高程数据"的信号，渲染走 renderFlatLand 纯双色路径。
        local CW, CH = W, H
        local cseed = seed
        -- 进度：区块模式分三段（地形 / 切省 / 合并渲染），每段内部也会让出
        -- 🔴 2026-11-24：tileTerrain 现在只返回**块级**陆海（不再是逐像素数组），
        --   内存从 1GB 降到 17MB。
        local clev, cland, cblockLand, cBW, cBH, cBLOCK, cblockIds =
            WorldGenLua.tileTerrain(CW, CH, cseed, opts)
        if cblockLand then
            elev, biome, land, acc = nil, nil, nil, nil
            RW, RH = CW, CH
            chunkMode = true
            -- clev 是块级高程：只给切省用（不渲染、不进存档）。
            -- cblockIds = 分水岭已经切好的省 id（opts.useWatershed 时才有）
            chunkBlockLand = { land = cblockLand, elev = clev,
                               ids = cblockIds,
                               BW = cBW, BH = cBH, block = cBLOCK }
        else
            print("[RWP] ⚠️ 区块地形生成失败，回退到噪声")
            source = "noise"
            fellBack = true
        end
    end
    if source ~= "cartographer" and source ~= "heightmap"
        and source ~= "noiseworld" and source ~= "chunkworld" then
        elev, biome, land, acc, RW, RH = WorldGenLua.generate(seed, W, H)
    end
    -- 其他地形来源没有 sea / landRange → 用陆地格的高程分布估一个，
    -- 保证笔刷的「降低」与「山峰」行为一致（否则会退到 0.5 这种拍脑袋值）。
    if chunkMode then
        -- 区块模式没有高程 → 不需要估 sea/landRange（笔刷用不到）
        sea, landRange = 0.5, 0.5
    elseif not sea then
        local mx, sum, cnt = 0, 0, 0
        for i = 0, RW * RH - 1 do
            if land[i] then
                local e = elev[i] or 0
                if e > mx then mx = e end
                sum = sum + e
                cnt = cnt + 1
            end
        end
        if cnt > 0 then
            sea = math.max(0, math.min(sum / cnt - 0.05, mx - 0.01))
            landRange = math.max(0.001, mx - sea)
        else
            sea, landRange = 0.5, 0.5
        end
    end
    dlog("[RWP] 地形生成 %.0f ms (%dx%d, 来源=%s, sea=%.3f landRange=%.3f)",
        (os.clock() - t0) * 1000, RW, RH, source, sea, landRange)

    -- 进度：地形之后还有渲染/切省/建表几步，都要让出，否则进度条会卡在尾声。
    local progress = opts.progress or function() end
    local canYield = coroutine.isyieldable and coroutine.isyieldable()
    local function step(stage, frac)
        progress(stage, frac)
        if canYield then coroutine.yield() end
    end

    step("渲染地形", 0.95)

    local t1 = os.clock()
    -- 地形着色：统一走本体的 renderTerrain。
    --
    -- 🔴 2026-11-21（用户："他没有用可以删掉啦"）：
    --   这里原来会优先调「真实地形底图」模组的着色器，但它：
    --     · 函数签名不含 acc（汇流量）→ 河流画不出来
    --     · 没有湖泊判定 → 湖面被当普通陆地着色
    --     · 配色矩阵里没有雪 → 出不来雪峰
    --   等于把本来正常的地形图整块覆盖掉。该模组已删除，
    --   固定用 renderTerrain（自带河流/湖泊/雪线判定）。
    local terrImg
    local idImg = nil       -- 区块模式在下面和地形图一起产出
    if chunkMode then
        -- 🔴 2026-11-24（用户："做合并优化，这样生成时直接算好省份"）：
        --   区块模式一步到位：切省 → **一次遍历**同时写地形图和省 ID 图。
        --   不在这里写，留给下面「划分省份」那段统一处理。
        terrImg = nil
    else
        terrImg = WorldGenLua.renderTerrain(elev, biome, land, acc, RW, RH, sea, landRange)
    end
    -- 纯噪声路线：河道/道路/城镇不在底图里，单独叠上去
    if nw then
        print(string.format("[RWP] 河网 %d 条（密度参数 %.1f）",
            #(nw.rivers or {}), (opts.riverDensity or 1.0)))
        NoiseWorld.renderOverlay(terrImg, nw)
    end
    dlog("[RWP] 地形渲染 %.0f ms", (os.clock() - t1) * 1000)

    step("划分省份", 0.97)
    local t2 = os.clock()
    -- 🔴 2026-11-20（用户："首先我不应该让你生成省份，因为这本来就是一个地图进行修改"
    --   + "到时候我会用一个新的按钮来生成省份"）：
    --   「生成地图」只产**地形底图**，不切省份。
    --   省 ID 位图不再调用 cutProvinces，改用「陆地掩膜」形态：
    --     R=255 → shader 走 land_no_prov 分支，直接画地形、不描边；
    --     G/B=0 → id 恒为 0，任何地方都查不到省。
    --   这样生成的图上**一根省界都看不到**，湖泊/海面也不会被切开。
    --   省份将来由用户自己用另一个按钮生成。
    -- 🔴 2026-11-24（用户："这个生成的时候是没有省份的"）：
    --   区块模式**只产地形（陆/海）**，不切省份 —— 和「生成地图」一样，
    --   省份留给「生成省份」按钮。
    local ids, n = nil, 0
    if chunkMode then
        -- 🔴 2026-12-02（用户："接进按钮，把旧代码删了，换这套分水岭方案"）：
        --   **分水岭一步产出陆地 + 省份**。tileTerrain 已经把省 id 算好了，
        --   这里直接拿来渲染，不再调 cutProvinces。
        --   好处：陆地和切省用同一份噪声场，省界天然沿山脊走；
        --   也不会出现"生成省份"和"区块大陆"两套算法打架。
        if chunkBlockLand then
            local BWb = chunkBlockLand.BW
            local BHb = chunkBlockLand.BH
            local bkb = chunkBlockLand.block
            local bIds = chunkBlockLand.ids
            local hasProvIds = false
            if bIds then
                for i = 0, BWb * BHb - 1 do
                    if bIds[i] and bIds[i] > 0 then hasProvIds = true; break end
                end
            end
            if hasProvIds then
                -- 分水岭已切好省 → 一次遍历同时出地形图 + 省 ID 图
                terrImg, idImg = WorldGenLua.renderBlockedLandAndIds(
                    bIds, chunkBlockLand.land, BWb, BHb, bkb, RW, RH)
                -- 取最大省号作为省数（中间可能有空洞 id）
                local maxId = 0
                for i = 0, BWb * BHb - 1 do
                    local v = bIds[i]
                    if v and v > maxId then maxId = v end
                end
                ids, n = bIds, maxId
                chunkBlock = { ids = bIds, BW = BWb, BH = BHb, block = bkb }
                print(string.format("[RWP] 分水岭切省结果：%d 省（%d×%d 块）",
                    n, BWb, BHb))
            else
                -- 只有陆地（「区块大陆」只造陆）→ 纯陆海双色，省留给「生成省份」
                terrImg, idImg = WorldGenLua.renderBlockedLandAndIds(
                    nil, chunkBlockLand.land, BWb, BHb, bkb, RW, RH)
                print("[RWP] 区块陆地已生成，未切省（用「生成省份」划分）")
            end
            dlog("[RWP] 区块渲染 %.0f ms", (os.clock() - t2) * 1000)
        else
            terrImg, idImg = WorldGenLua.renderFlatLandAndIds(land, nil, RW, RH)
        end
    else
        idImg = WorldGenLua.renderLandMask(land, RW, RH)
        dlog("[RWP] 陆地掩膜渲染 %.0f ms（不切省份）", (os.clock() - t2) * 1000)
    end

    step("上传纹理", 0.99)
    local t3 = os.clock()

    -- Image → Texture2D
    -- ⚠️ 2026-10-28：底图纹理必须是 TEXTURE_DYNAMIC，否则 nvgCreateVideo 采样不到
    --    （它内部按"可被 NanoVG 采样的纹理"处理，普通 SetData 出来的默认纹理不行；
    --      render target 也可以，但 RT 无法直接灌像素）。
    --    ⚠️ 省 ID 纹理不走 nvg，保持默认即可。
    local terrTex = Texture2D:new()
    terrTex:SetNumLevels(1)
    local okDyn = pcall(function()
        terrTex:SetSize(RW, RH, Graphics:GetRGBAFormat(), TEXTURE_DYNAMIC)
    end)
    if not okDyn then
        print("[RWP] ⚠️ TEXTURE_DYNAMIC 创建失败，回退默认纹理")
        terrTex = Texture2D:new()
    end
    local okTerr = pcall(function() terrTex:SetData(terrImg) end)
    dlog("[RWP] 地形纹理 %dx%d SetData=%s", RW, RH, tostring(okTerr))

    local idTex = Texture2D:new()
    idTex:SetData(idImg)

    -- 只有真正切了省份才建省份表；「生成地图」不切省 → 返回空表
    --   （编辑器会据此提示"请先生成省份"）
    local provinces = {}
    if ids then
        if chunkBlock then
            provinces = M.buildProvinceTableBlocked(
                chunkBlock.ids, chunkBlock.BW, chunkBlock.BH, chunkBlock.block,
                RW, RH, n)
        else
            provinces = M.buildProvinceTable(ids, RW, RH, n, biome, elev, land)
        end
    end

    -- 留给世界库生成封面缩略图用（见 ScenarioEditor.saveWorldToLibrary）
    M.lastTerrainImage = terrImg

    dlog("[RWP] 完成：%d 省，总耗时 %.0f ms", n, (os.clock() - t0) * 1000)
    return {
        W = RW, H = RH, seed = seed,
        terrainTex = terrTex, idTex = idTex,
        terrainImg = terrImg, idImg = idImg,   -- 原始 Image（NanoVG 存盘要用）
        provinces = provinces, provinceCount = n,
        fellBack = fellBack,   -- true = 高度图缺失，地形参数未生效
        chunkMode = chunkMode, -- true = 区块模式（只有陆/海，无地形起伏）
        blockLand = chunkBlockLand, -- 块级陆海（区块模式专用，供「生成省份」重新切分）
        -- 🔴 2026-11-22：「生成省份」要在地形上切分，必须把原始数据留给上层。
        --   这些是纯数组，不占纹理；`generate` 返回后编辑器拿它们跑切分算法。
        elev = elev, biome = biome, land = land, acc = acc,
        -- 海平面与陆地高差：笔刷「降低」要把水刷出来、山峰要抬到雪线，
        --   都依赖这两个值（noiseworld 的生成结果里带着）。
        sea = sea, landRange = landRange,
    }
end

--- 从**块级** ids 建省份表（2026-11-24）
---
--- 与 buildProvinceTable 的区别：不展开成逐像素（那会重新吃掉 1GB），
--- 而是按块遍历、每块算一次面积/包围盒。400 省 × 57.6 万块，很快。
--- 多边形按块的坐标生成（块边界对齐），所以省界是 BLOCK 像素的台阶。
---@param blockIds table 块级省号
---@param BW number
---@param BH number
---@param BLOCK number
---@param W number 原宽（用于坐标换算）
---@param H number 原高
---@param n number 省数
---@return table
function M.buildProvinceTableBlocked(blockIds, BW, BH, BLOCK, W, H, n)
    -- 🔴 2026-11-24（线上报错 RuntimeWorldPack:394 arithmetic on nil）：
    --   cutProvincesFlat 合并小省后会留下**空洞 id**（比如最大 id 47、实际 36 省），
    --   而调用方传的 n 是"省数"不是"最大 id" → 初始化只到 n，
    --   遍历到 id=47 时 cnt[47] 是 nil → 报错。
    --   现在**自己扫一遍真实最大 id**，不信任调用方传的 n。
    local maxId = 0
    for i = 0, BW * BH - 1 do
        local id = blockIds[i]
        if id and id > maxId then maxId = id end
    end
    if maxId == 0 then return {} end
    n = maxId

    local sumX, sumY, cnt = {}, {}, {}
    local minX, maxX, minY, maxY = {}, {}, {}, {}
    for i = 1, n do
        sumX[i] = 0; sumY[i] = 0; cnt[i] = 0
        minX[i] = W; maxX[i] = -1; minY[i] = H; maxY[i] = -1
    end

    -- ① 按块统计（每块面积 = BLOCK²，中心 = 块中心）
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local id = blockIds[by * BW + bx]
            if id and id > 0 then
                local cx = bx * BLOCK + BLOCK / 2
                local cy = by * BLOCK + BLOCK / 2
                local area = BLOCK * BLOCK
                sumX[id] = sumX[id] + cx * area
                sumY[id] = sumY[id] + cy * area
                cnt[id] = cnt[id] + area
                local x0, x1 = bx * BLOCK, bx * BLOCK + BLOCK - 1
                local y0, y1 = by * BLOCK, by * BLOCK + BLOCK - 1
                if x0 < minX[id] then minX[id] = x0 end
                if x1 > maxX[id] then maxX[id] = x1 end
                if y0 < minY[id] then minY[id] = y0 end
                if y1 > maxY[id] then maxY[id] = y1 end
            end
        end
        if by % 64 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    -- ② 邻接（块级 4 邻域）
    local nb = {}
    for i = 1, n do nb[i] = {} end
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local a = blockIds[by * BW + bx]
            if a and a > 0 then
                if bx + 1 < BW then
                    local b = blockIds[by * BW + bx + 1]
                    if b and b > 0 and b ~= a then nb[a][b] = true; nb[b][a] = true end
                end
                if by + 1 < BH then
                    local b = blockIds[(by + 1) * BW + bx]
                    if b and b > 0 and b ~= a then nb[a][b] = true; nb[b][a] = true end
                end
            end
        end
        if by % 64 == 0 and coroutine.isyieldable() then coroutine.yield() end
    end

    -- ③ 组装省份表
    -- 🔴 2026-12-06：多边形改成**真实轮廓**（原来是包围盒矩形）。
    --   原因：省界/国界改由 VectorBorderOverlay 按 polygon 画矢量线后，
    --   矩形占位符会在地图上显示成一个个互相重叠的大方框
    --   （用户截图：区块大陆满屏黑框）。
    --   做法：把块级 id 展开成像素级 id，复用 buildProvincePolygons 的轮廓提取。
    local pxIds = {}
    for by = 0, BH - 1 do
        for bx = 0, BW - 1 do
            local id = blockIds[by * BW + bx] or 0
            for oy = 0, BLOCK - 1 do
                local y = by * BLOCK + oy
                if y >= H then break end
                local base = y * W + bx * BLOCK
                for ox = 0, BLOCK - 1 do
                    local x = bx * BLOCK + ox
                    if x >= W then break end
                    pxIds[base + ox] = id
                end
            end
        end
    end

    -- 轮廓提取（与 buildProvinceTable 同一套，尺寸随地图缩放）
    local eps = math.max(0.08, math.min(0.15, W / 4000))
    local okPoly, shared = pcall(M.buildProvincePolygons, pxIds, W, H, n,
        { simplify = eps })
    if not okPoly then
        shared = nil
        print("[RWP] ⚠️ 区块轮廓提取失败：" .. tostring(shared))
    end

    local function appendEdgeMarks(poly, id, out)
        -- 按边采样标 coast / enbr（和预生成地图的 mark_coast.py 同一规则）
        local coastIdx, enbrIdx = {}, {}
        if not poly or #poly < 3 then return coastIdx, enbrIdx end
        local SAMPLE = 4.0
        local pn = #poly
        for ei = 0, pn - 1 do
            local a = poly[ei + 1]
            local b = poly[(ei + 1) % pn + 1]
            if a and b then
                local dx, dy = b[1] - a[1], b[2] - a[2]
                local L = math.sqrt(dx * dx + dy * dy)
                if L > 1e-6 then
                    local mx, my = (a[1] + b[1]) * 0.5, (a[2] + b[2]) * 0.5
                    local nx, ny = -dy / L, dx / L
                    local function sample(px, py)
                        local xi = math.floor(px + 0.5)
                        local yi = math.floor(py + 0.5)
                        if xi < 0 or yi < 0 or xi >= W or yi >= H then return 0 end
                        return pxIds[yi * W + xi] or 0
                    end
                    local p1 = sample(mx + nx * SAMPLE, my + ny * SAMPLE)
                    local p2 = sample(mx - nx * SAMPLE, my - ny * SAMPLE)
                    if p1 == 0 or p2 == 0 then
                        coastIdx[#coastIdx + 1] = ei
                    end
                    local other = (p1 == id) and p2 or p1
                    if other ~= id then enbrIdx[ei] = other end
                end
            end
        end
        return coastIdx, enbrIdx
    end

    local provinces = {}
    for id = 1, n do
        if (cnt[id] or 0) > 0 then
            local cx = sumX[id] / cnt[id]
            local cy = sumY[id] / cnt[id]
            local poly = shared and shared[id] and shared[id][1] or nil
            if not poly or #poly < 3 then
                -- 兜底：轮廓提取失败时退回包围盒（至少不崩）
                local x0, x1 = minX[id], maxX[id]
                local y0, y1 = minY[id], maxY[id]
                poly = { { x0, y0 }, { x1, y0 }, { x1, y1 }, { x0, y1 }, { x0, y0 } }
            end
            local coastIdx, enbrIdx = appendEdgeMarks(poly, id)
            provinces[#provinces + 1] = {
                id = id,
                name = "Region " .. id,
                center = { math.floor(cx), math.floor(cy) },
                area = cnt[id],
                polygon = poly,
                coast = coastIdx,
                enbr = enbrIdx,
                neighbors = nb[id],
                terrain = "平原",
            }
        end
    end
    print(string.format("[RWP] 块级省份表：%d 省（轮廓 %s）",
        #provinces, shared and "已提取" or "退化为矩形"))
    return provinces
end

--- 从省 id 位图反推省份表（中心、面积、多边形、邻接、地形）
---@param ids table 扁平 id 数组（0-based）
---@param biome table|nil 扁平 biome 索引（用于推断 terrain，nil 则全填"平原"）
---@param elev table|nil 扁平高程 0..1
---@param land table|nil 扁平布尔
function M.buildProvinceTable(ids, W, H, n, biome, elev, land)
    local sumX, sumY, cnt = {}, {}, {}
    -- 每省的包围盒：tracePolygon 原来对**每个省**全图扫一遍找边界，
    --   400 省 × 230 万像素 = 9.2 亿次比较 → 实测 34 秒（2026-11-05）。
    --   记下 minX..maxX / minY..maxY，只扫框内即可（框通常远小于全图）。
    local minX, maxX, minY, maxY = {}, {}, {}, {}
    -- 每省的 biome 计数 + 海拔累加：用来推断 terrain（2026-11-07）
    --   省份原来没有 terrain 字段 → 地形视图全按"平原"上色，看不出山地/森林。
    local bCnt = {}          -- bCnt[id][biomeIdx] = 像素数
    local elevSum = {}       -- 陆地像素的归一化海拔之和
    local hiCnt, midCnt = {}, {}   -- ≥1500m / ≥700m 的像素数（判山地/丘陵用）
    for i = 1, n do
        sumX[i] = 0; sumY[i] = 0; cnt[i] = 0
        minX[i] = W; maxX[i] = -1; minY[i] = H; maxY[i] = -1
        bCnt[i] = {}; elevSum[i] = 0
        hiCnt[i] = 0; midCnt[i] = 0
    end

    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local i0 = base + x
            local id = ids[i0]
            if id > 0 then
                sumX[id] = sumX[id] + x
                sumY[id] = sumY[id] + y
                cnt[id] = cnt[id] + 1
                if x < minX[id] then minX[id] = x end
                if x > maxX[id] then maxX[id] = x end
                if y < minY[id] then minY[id] = y end
                if y > maxY[id] then maxY[id] = y end
                if biome then
                    local b = biome[i0] or 0
                    bCnt[id][b] = (bCnt[id][b] or 0) + 1
                end
                if elev then
                    local ev = elev[i0] or 0
                    elevSum[id] = elevSum[id] + ev
                    -- 按海拔分档计像素数，供 inferTerrain 算占比
                    --   elev 0..1（6000m 封顶）：1500m=0.25，700m=0.117
                    if ev >= 0.25 then
                        hiCnt[id] = (hiCnt[id] or 0) + 1
                        midCnt[id] = (midCnt[id] or 0) + 1
                    elseif ev >= 0.117 then
                        midCnt[id] = (midCnt[id] or 0) + 1
                    end
                end
            end
        end
    end

    -- biome 索引 → 玩法地形（WorldGenLua.BIOME_COLORS 的索引）
    --   0 冰原 1 苔原 2 针叶林 3 温带林 4 草原 5 灌丛 6 稀树
    --   7 沙漠 8 雨林 9 裸岩 10 雪峰
    local BIOME_TO_TERRAIN = {
        [0] = "山地",   -- 冰原 → 高寒山地
        [1] = "草原",   -- 苔原
        [2] = "森林",   -- 针叶林
        [3] = "森林",   -- 温带林
        [4] = "草原",
        [5] = "丘陵",   -- 灌丛
        [6] = "草原",   -- 稀树
        [7] = "沙漠",
        [8] = "森林",   -- 雨林
        [9] = "山地",   -- 裸岩
        [10] = "山地",  -- 雪峰
    }

    --- 综合 biome 众数 + 平均海拔，推断一个省的玩法地形
    ---@param id number
    ---@return string
    local function inferTerrain(id)
        local c = cnt[id]
        if c == 0 then return "平原" end
        -- ⚠️ 用「高海拔像素占比」而不是平均海拔（2026-11-07）
        --    平均值会把「平原中间有座山」拉低成平原，
        --    而玩家看到的是那座山（用户："他这个就是山，不应该是平原"）。
        --    elev 是 0..1（6000m 封顶）：
        --      700m  → 0.117  （丘陵门槛）
        --      1500m → 0.250  （山地门槛，长白山 1356m ≈ 0.226）
        local hf = (hiCnt[id] or 0) / c      -- ≥1500m 占比
        local mf = (midCnt[id] or 0) / c     -- ≥700m 占比
        if hf >= 0.35 then return "山地" end
        if mf >= 0.50 then return "丘陵" end
        -- 否则取 biome 众数
        local best, bestK = nil, -1
        for b, k in pairs(bCnt[id]) do
            if k > bestK then best, bestK = b, k end
        end
        return BIOME_TO_TERRAIN[best] or "平原"
    end

    -- 邻接
    local nb = {}
    for i = 1, n do nb[i] = {} end
    for y = 0, H - 1 do
        local base = y * W
        for x = 0, W - 1 do
            local a = ids[base + x]
            if a > 0 then
                if x + 1 < W then
                    local b = ids[base + x + 1]
                    if b > 0 and b ~= a then
                        nb[a][b] = true; nb[b][a] = true
                    end
                end
                if y + 1 < H then
                    local b = ids[base + W + x]
                    if b > 0 and b ~= a then
                        nb[a][b] = true; nb[b][a] = true
                    end
                end
            end
        end
    end

    -- 🔴 2026-11-22：多边形改走**像素角轮廓追踪**（marching squares 风格）。
    --   原来每省各自 tracePolygon 描外轮廓 → 相邻省之间留 1 像素缝，
    --   放大后露出底图 = "粗线中间被挖掉"（用户实测）。
    --   现在按像素角取点，相邻两省共享的那条边坐标完全相同（只是方向相反）。
    -- 🔴 2026-11-22：eps 必须**随地图尺寸缩小**。
    --   eps 是"允许点偏离多少像素"，是绝对像素值。
    --   磁盘地图 5640 宽用 0.6，小地图 256 宽照样用 0.9 →
    --   等于允许偏离 1 个像素，放大后省界明显脱离海岸线（用户实测）。
    --   而且两个相邻省各自独立 RDP，简化结果不同 → 共享边被简化成
    --   两条不同的折线 → 中间又出缝。
    --   这里取亚像素级 0.15：几乎不简化，共享边保持逐点一致。
    local eps = math.max(0.08, math.min(0.15, W / 4000))
    local shared = M.buildProvincePolygons(ids, W, H, n, { simplify = eps })

    local out = {}
    for id = 1, n do
        if cnt[id] > 0 then
            local cx = sumX[id] / cnt[id]
            local cy = sumY[id] / cnt[id]
            -- 🔴 2026-11-22 修：buildProvincePolygons 返回的是**环的列表**，
            --   而 polygon 字段要的是**单个环**（{{x,y},...}，见 eu4/Provinces_*.lua）。
            --   原来直接把整个列表赋给 polygon → 多嵌套一层 → 渲染器按 pt[1] 取坐标
            --   拿到的是"一个环"而不是数字 → 绘制静默失败 → 地图上一条边界都没有。
            local rings = shared[id]
            local poly = rings and rings[1]
            if not poly or #poly == 0 then
                poly = M.tracePolygon(ids, W, H, id, cx, cy,
                    minX[id], maxX[id], minY[id], maxY[id])
            end
            local list = {}
            for k in pairs(nb[id]) do list[#list + 1] = k end
            table.sort(list)
            -- 🔴 2026-12-06：按边采样，标出 coast（贴海）和 enbr（对面是哪个省）。
            --   和预生成地图的 mark_coast.py 同一套规则：
            --     边中点沿法线两侧各 4px 取像素 id
            --       任一侧是 0      → coast
            --       另一侧 id 非 0  → enbr[i] = 那个 id
            --   这两个字段让矢量层能画出「海岸蓝灰 / 国界粗线」。
            local coastIdx, enbrIdx = {}, {}
            if poly and #poly >= 3 then
                local SAMPLE = 4.0
                local pn = #poly
                for ei = 0, pn - 1 do
                    local a = poly[ei + 1]
                    local b = poly[(ei + 1) % pn + 1]
                    if a and b then
                        local dx = b[1] - a[1]
                        local dy = b[2] - a[2]
                        local L = math.sqrt(dx * dx + dy * dy)
                        if L > 1e-6 then
                            local mx = (a[1] + b[1]) * 0.5
                            local my = (a[2] + b[2]) * 0.5
                            local nx, ny = -dy / L, dx / L
                            local function sample(px, py)
                                local xi = math.floor(px + 0.5)
                                local yi = math.floor(py + 0.5)
                                if xi < 0 or yi < 0 or xi >= W or yi >= H then return 0 end
                                return ids[yi * W + xi]
                            end
                            local p1 = sample(mx + nx * SAMPLE, my + ny * SAMPLE)
                            local p2 = sample(mx - nx * SAMPLE, my - ny * SAMPLE)
                            if p1 == 0 or p2 == 0 then
                                coastIdx[#coastIdx + 1] = ei
                            end
                            local other = (p1 == id) and p2 or p1
                            if other ~= id then
                                enbrIdx[ei] = other
                            end
                        end
                    end
                end
            end
            out[#out + 1] = {
                id = id,
                name = "Region " .. id,
                center = { math.floor(cx), math.floor(cy) },
                centerLon = (cx / W) * 360.0 - 180.0,
                centerLat = 90.0 - (cy / H) * 180.0,
                area = cnt[id],
                isWasteland = false,
                polygon = poly,
                coast = coastIdx,
                enbr = enbrIdx,
                neighbors = list,
                -- 玩法地形（2026-11-07）：按 biome 众数 + 平均海拔推断。
                --   不填的话 GameState 会按"地理 zone"另算一套，
                --   与地图上显示的地形对不上。
                terrain = inferTerrain(id),
            }
        end
    end
    return out
end

--- 提取某省的轮廓多边形
--- ⚠️ 2026-10-28 重写：原来按**极角排序**边界点 → 对不规则省完全错误，
---    会把点连成来回穿插的锯齿（用户截图里那些放射状尖刺就是这么来的），
---    而且填出来的面积盖住了底图地形。
---    改成**边界追踪**：从任意边界点出发，沿 8 邻域一路走回起点，得到真实闭合轮廓。
---@param bx0 number|nil 包围盒（提供时只扫框内，避免全图扫描）
---@param bx1 number|nil
---@param by0 number|nil
---@param by1 number|nil
function M.tracePolygon(ids, W, H, id, cx, cy, bx0, bx1, by0, by1)
    -- ① 收集边界点（4 邻域里有非本省的就是边界）
    local isBorder = {}
    local start = nil
    local n = 0
    local y0 = by0 or 0
    local y1 = by1 or (H - 1)
    local x0 = bx0 or 0
    local x1 = bx1 or (W - 1)
    for y = y0, y1 do
        local base = y * W
        for x = x0, x1 do
            local i = base + x
            if ids[i] == id then
                local b = false
                if x == 0 or ids[i - 1] ~= id then b = true end
                if not b and (x == W - 1 or ids[i + 1] ~= id) then b = true end
                if not b and (y == 0 or ids[i - W] ~= id) then b = true end
                if not b and (y == H - 1 or ids[i + W] ~= id) then b = true end
                if b then
                    isBorder[i] = true
                    n = n + 1
                    if not start then start = i end
                end
            end
        end
    end
    if n < 4 or not start then return {} end

    -- ② 沿边界走一圈（8 邻域优先，找不到再跳）
    local visited = {}
    local poly = {}
    local cur = start
    local guard = 0
    local maxSteps = n * 3 + 64


    while guard < maxSteps do
        guard = guard + 1
        visited[cur] = true
        local y = cur // W
        local x = cur % W
        poly[#poly + 1] = { x, y }

        -- 找下一个未访问的相邻边界点
        local nxt = nil
        for _, d in ipairs({ {1,0}, {1,1}, {0,1}, {-1,1}, {-1,0}, {-1,-1}, {0,-1}, {1,-1} }) do
            local nx, ny = x + d[1], y + d[2]
            if nx >= 0 and ny >= 0 and nx < W and ny < H then
                local ni = ny * W + nx
                if isBorder[ni] and not visited[ni] then
                    nxt = ni
                    break
                end
            end
        end
        if not nxt then break end
        cur = nxt
        if cur == start then break end
    end

    -- ③ 抽稀到最多 96 点（保留形状特征）
    if #poly < 3 then return {} end
    local step = math.max(1, math.floor(#poly / 96))
    local out = {}
    for i = 1, #poly, step do out[#out + 1] = poly[i] end
    if #out >= 3 then out[#out + 1] = { out[1][1], out[1][2] } end
    return out
end


--- 从 id 位图追踪每省的闭合轮廓（marching squares 风格，按像素角取点）。
---
--- 为什么不用「共享边」那套：手动拼线段在海岸线处会乱 ——
---   多个 1 像素小段共享同一个起点时，chain() 会任意接，
---   结果是 5 个点横跨 90×90 的巨大三角形（实测）。
---
--- 本实现的做法：沿**像素角**走轮廓，每个边界像素把自己的 4 条外露边连起来。
---   共享边天然只有一份：两省之间的边界，在 A 的轮廓上是「向右走」，
---   在 B 的轮廓上是「向左走」——坐标完全相同，只是方向相反。
---   ⚠️ 这正是 gen_province_rings.py 的做法（那个脚本给磁盘地图包生成多边形，
---      没有任何缝隙，注释里明确说是「像素角 + 共享边去重」）。
---
---@param ids table 扁平 id 数组（0-based，0 = 海洋/无省）
---@param W number
---@param H number
---@param n number 省数
---@param opts table|nil { simplify? }
---@return table<number, table[]> 每省的多边形环列表，每环是 {{x,y},...}
function M.buildProvincePolygons(ids, W, H, n, opts)
    opts = opts or {}
    local eps = opts.simplify or 0.9

    -- ① 每省收集自己的「外露边」（像素角坐标 + 方向）
    --    方向约定：沿省的外轮廓逆时针走时，省在左侧。
    --    统一方向后，相邻两省共享的那条边会自动相反。
    local edgesByProv = {}
    for id = 1, n do edgesByProv[id] = {} end

    local function at(x, y) return ids[y * W + x] or 0 end

    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local me = at(x, y)
            if me > 0 then
                local list = edgesByProv[me]
                -- 上边：上方不是本省
                if y == 0 or at(x, y - 1) ~= me then
                    list[#list + 1] = { x, y, x + 1, y }
                end
                -- 右边
                if x == W - 1 or at(x + 1, y) ~= me then
                    list[#list + 1] = { x + 1, y, x + 1, y + 1 }
                end
                -- 下边
                if y == H - 1 or at(x, y + 1) ~= me then
                    list[#list + 1] = { x + 1, y + 1, x, y + 1 }
                end
                -- 左边
                if x == 0 or at(x - 1, y) ~= me then
                    list[#list + 1] = { x, y + 1, x, y }
                end
            end
        end
    end

    -- ② 把每省的外露边串成闭合环
    --    用「起点角点 → 边序号」的索引；每条边只会被用一次。
    local function buildRings(edges)
        local byStart = {}
        for i, e in ipairs(edges) do
            local k = e[2] * (W + 1) + e[1]
            local bucket = byStart[k]
            if not bucket then bucket = {}; byStart[k] = bucket end
            bucket[#bucket + 1] = i
        end
        local used, rings = {}, {}
        for i0 = 1, #edges do
            if not used[i0] then
                used[i0] = true
                local e = edges[i0]
                local ring = { e[1], e[2], e[3], e[4] }
                local cx, cy = e[3], e[4]
                local startK = e[2] * (W + 1) + e[1]
                local guard = 0
                while guard < #edges + 8 do
                    guard = guard + 1
                    local curK = cy * (W + 1) + cx
                    if curK == startK then break end   -- 回到起点，闭合
                    local nxt = nil
                    for _, j in ipairs(byStart[curK] or {}) do
                        if not used[j] then nxt = j; break end
                    end
                    if not nxt then break end
                    used[nxt] = true
                    local e2 = edges[nxt]
                    ring[#ring + 1] = e2[3]
                    ring[#ring + 1] = e2[4]
                    cx, cy = e2[3], e2[4]
                end
                if #ring >= 8 then rings[#rings + 1] = ring end
            end
        end
        return rings
    end

    -- ③ RDP 抽稀（对闭合环：先去掉重复的闭合末点，抽完再补回）
    local function rdp(pts, e)
        local np = #pts // 2
        if np < 3 or e <= 0 then return pts end
        local keep = {}
        keep[1] = true; keep[np] = true
        local stack = { { 1, np } }
        while #stack > 0 do
            local seg = table.remove(stack)
            local a, b = seg[1], seg[2]
            if b > a + 1 then
                local ax, ay = pts[a * 2 - 1], pts[a * 2]
                local bx, by = pts[b * 2 - 1], pts[b * 2]
                local dx, dy = bx - ax, by - ay
                local L2 = dx * dx + dy * dy
                local best, bi = -1, -1
                for i = a + 1, b - 1 do
                    local px, py = pts[i * 2 - 1], pts[i * 2]
                    local d
                    if L2 == 0 then
                        d = math.sqrt((px - ax) ^ 2 + (py - ay) ^ 2)
                    else
                        local t = ((px - ax) * dx + (py - ay) * dy) / L2
                        if t < 0 then t = 0 elseif t > 1 then t = 1 end
                        d = math.sqrt((px - (ax + t * dx)) ^ 2 + (py - (ay + t * dy)) ^ 2)
                    end
                    if d > best then best, bi = d, i end
                end
                if best > e then
                    keep[bi] = true
                    stack[#stack + 1] = { a, bi }
                    stack[#stack + 1] = { bi, b }
                end
            end
        end
        local out = {}
        for i = 1, np do
            if keep[i] then
                out[#out + 1] = pts[i * 2 - 1]
                out[#out + 1] = pts[i * 2]
            end
        end
        return out
    end

    -- ④ 输出
    local byProv = {}
    local withRing, emptyRing, totalPts = 0, 0, 0
    for id = 1, n do
        local rings = buildRings(edgesByProv[id])
        table.sort(rings, function(a, b) return #a > #b end)
        local out = {}
        for ri = 1, math.min(2, #rings) do
            local flat = rdp(rings[ri], eps)
            local pts = {}
            for i = 1, #flat, 2 do
                pts[#pts + 1] = { flat[i], flat[i + 1] }
            end
            if #pts >= 3 then
                if pts[1][1] ~= pts[#pts][1] or pts[1][2] ~= pts[#pts][2] then
                    pts[#pts + 1] = { pts[1][1], pts[1][2] }
                end
                out[#out + 1] = pts
                totalPts = totalPts + #pts
            end
        end
        if #out > 0 then withRing = withRing + 1 else emptyRing = emptyRing + 1 end
        byProv[id] = out
    end

    print(string.format("[RWP] 轮廓：%d 省有环 / %d 省空，总顶点 %d",
        withRing, emptyRing, totalPts))
    return byProv
end

--- 只断开上一张运行时世界的**内存引用**，不重载省份数据。
---   为什么会需要它（2026-11-21）：用户连续生成两次 1024（真实 → 快速）时 OOM。
---   原因：applyToGame 直接覆盖 MapPack 上的字段，旧纹理/旧 Image 虽然变成垃圾，
---   但 Lua 的增量 GC 不会立刻回收 → 新世界再申请一大份就爆了。
---   ⚠️ 不能用 clearRuntime()：它内部会调 Provinces.reload()，
---      而我们现在的流程是「不生成省份」，reload 会把数据清空。
---@return boolean had 是否真的断开了东西
function M.releasePrevious()
    local MapPack = require("data.MapPack")
    local had = MapPack.runtimeWholeTexture ~= nil or MapPack.runtimeWholeImage ~= nil
        or MapPack.runtimeTerrainTexture ~= nil or MapPack.runtimeIdTexture ~= nil
    MapPack.runtimeWholeTexture = nil
    MapPack.runtimeWholeImage = nil
    MapPack.runtimeTerrainTexture = nil
    MapPack.runtimeIdTexture = nil
    MapPack.runtimePlaced = nil
    -- 🔴 2026-12-01：省 ID 纹理尺寸也要清 —— 否则生成过区块世界后
    --   切回磁盘地图包，shader 仍按 192 算 texel_per_px → 边界全错。
    --   磁盘包没有这个字段时自动退回 BITMAP_W。
    MapPack.ID_TEX_W = nil
    MapPack.ID_TEX_H = nil
    -- nvg 句柄与纹理一起作废（下一次 _pickWholeImage 会重建）
    MapPack.runtimeNvgHandle = nil
    MapPack.runtimeNvgTried_ = nil
    -- 封面用的全图 Image 也断掉（世界库的缩略图在保存时已经拷出去了）
    M.lastTerrainImage = nil
    if had then
        collectgarbage("collect")
        dlog("[RWP] 已释放上一张世界的内存")
    end
    return had
end

--- 把生成的世界**装进游戏**（成为当前地图）
--- 做法：改 MapPack 的运行时字段 + 重建 Province 索引 + 通知渲染器重建
--- ⚠️ 只在编辑器（未开局）调用。开局后换省份 id 空间会让存档全错。
---@param world RuntimeWorld
---@return boolean ok
function M.applyToGame(world)
    if not world then return false end
    local MapPack = require("data.MapPack")

    -- 🔴 2026-11-21：装新世界前先断掉旧的（连续两次 1024 会 OOM）
    M.releasePrevious()

    -- ① 尺寸与投影：程序生成的世界是完整全球等距圆柱
    MapPack.MAP_W = world.W
    MapPack.MAP_H = world.H
    MapPack.BITMAP_W = world.W
    MapPack.BITMAP_H = world.H
    -- 🔴 2026-12-01（用户："边界线缩小的时候断成虚线"）：
    --   **省 ID 纹理的真实分辨率**单独记一个字段。
    --   区块模式下省 ID 图是块分辨率（1536 / 8 = 192），而 BITMAP_W 必须
    --   保持地图逻辑尺寸（分块瓦片 TILE_COLS 等大量逻辑依赖它）。
    --   原来 shader 那边用 BITMAP_W 算 texel_per_px → 偏小 8 倍
    --   → 缩小时误判成"放大"、进硬边分支 → 只画半格 → 线条断成虚线。
    local idTexW, idTexH = world.W, world.H
    if world.blockLand and world.blockLand.BW then
        idTexW, idTexH = world.blockLand.BW, world.blockLand.BH
    elseif world.idImg and world.idImg.GetWidth then
        idTexW = world.idImg:GetWidth()
        idTexH = world.idImg:GetHeight()
    end
    MapPack.ID_TEX_W = idTexW
    MapPack.ID_TEX_H = idTexH
    MapPack.INITIAL_ZOOM = 0.20
    MapPack.MIN_ZOOM = 0.08
    MapPack.MAX_ZOOM = 4
    MapPack.project = function(lon, lat)
        return ((lon + 180.0) / 360.0) * world.W, ((90.0 - lat) / 180.0) * world.H
    end

    -- ② 底图：生成的地形纹理（不走路径，直接挂运行时资源）
    MapPack.runtimeWholeTexture = world.terrainTex
    MapPack.runtimeWholeImage = world.terrainImg
    -- 🔴 2026-11-19：同一张地形图同时喂给 3D 层的 terrain_map。
    --   之前只挂 runtimeWholeTexture，而 3D shader 路线根本不看它
    --   （它只认 TERRAIN_SHADE_PATH，而这个字段下面又被清成 nil）→
    --   生成的世界在 3D 下永远是一片无主米色，地形纹理一次都没被采样。
    MapPack.runtimeTerrainTexture = world.terrainTex
    MapPack.WHOLE_IMAGE_PATH = nil
    MapPack.WHOLE_IMAGE_HALF_PATH = nil
    MapPack.NEUTRAL_WHOLE_IMAGE_PATH = nil
    MapPack.NEUTRAL_WHOLE_IMAGE_HALF_PATH = nil
    MapPack.TILE_PATH_PATTERN = nil
    -- 地形明暗图是别的包的东西，必须清掉（尺寸也对不上）
    MapPack.TERRAIN_SHADE_PATH = nil
    MapPack.TERRAIN_STRENGTH = 0
    -- ⚠️ 2026-11-07：TERRAIN_PURE / TERRAIN_BASE 也必须清！
    --    旧大陆包把这两个设成 1（纯地形模式），残留到运行时世界后
    --    shader 会走「只画 terrain_map」分支 → 省份配色/边界全被跳过
    --    → 编辑器生成的世界**看不到任何领土**（用户实测）。
    MapPack.TERRAIN_PURE = 0
    -- 🔴 2026-11-19：terrain_base=1 = 无主/荒地省份不填米色、直接显示 terrain_map。
    --   编辑器里所有省都是无主，不置 1 的话生成的地形图会被整片米色盖住
    --   （用户："现在的不是米色吗把它原本的露出来"）。
    --   与 TERRAIN_PURE 的区别：PURE 连海洋和领土都不画，BASE 只影响无主省。
    --
    -- 🔴 2026-11-24（用户："未占领地区不应该是我们规定的颜色吗那一个颜色"）：
    --   **区块模式不设 TERRAIN_BASE** —— 它没有地形图（只有陆/海双色），
    --   让无主省透出底图的结果是整片空白，而不是统一的灰白。
    --   区块模式下无主省必须正常填 UNOWNED 色，所以这里保持 0。
    MapPack.TERRAIN_BASE = world.chunkMode and 0 or 1
    -- 2026-12-05（用户："生成地图后直接显示地形颜色，不要覆盖米黄"）：
    --   地形版（有真实地形图、非区块）→ 无省陆地直接采样地形图；
    --   区块大陆只有陆/海双色 → 保持荒地米黄。
    MapPack.TERRAIN_LAND_SHOW = world.chunkMode and 0.0 or 1.0
    MapPack.TERRAIN_FLOOR = nil
    MapPack.ELEVATION_PATH = nil
    MapPack.ELEVATION_MODE = 0

    -- ③ 省 ID 纹理 + 省份数据
    MapPack.runtimeIdTexture = world.idTex
    -- 放置物（树/城/山峰/河源，2026-11-22）：世界上的点，地图渲染层读取后画标记。
    --   存 MapPack 上，换世界时随 applyToGame 一起被替换。
    MapPack.runtimePlaced = world.placed or {}
    -- ⚠️ 2026-10-28：换新世界必须重置 nvg 句柄与"已尝试"标记，
    --    否则第二次生成还在用第一次的旧纹理（甚至旧句柄已失效）。
    MapPack.runtimeNvgTried_ = nil
    MapPack.runtimeNvgHandle = nil
    -- ⚠️ 2026-10-28：把磁盘路径也清掉。不是为了它能用（有 runtimeIdTexture 就不读路径），
    --    而是防止任何代码误判"这是有磁盘资源的包"，去拼 _half/_quarter 变体，
    --    拼出不存在的路径就会打 "Could not find resource"（用户实测）。
    MapPack.PROVINCE_ID_PATH = nil
    MapPack.PROVINCE_LUT_PATH = nil
    MapPack.BITMAP_PATH = nil
    MapPack.runtimeProvinces = world.provinces
    MapPack.provincePrefixes = {}
    MapPack.provinceAsset = nil

    -- ④ 重建省份索引
    require("data.Provinces").reload()
    require("data.Factions").reload()

    -- ⑤ 🔴 重建渲染常量与空间索引（2026-10-28 补，这是"拉远才看见省"的根因）
    --    spatialIdx / ZOOM_* / INITIAL_* 都是模块级变量，按**建图时的包**算好。
    --    换了尺寸（5640×3840 → 600×300）却不重算 → 视口剔除用旧包围盒判断，
    --    大部分省被误判"不在视野内"不绘制；拉远时视口变大才逐渐纳入。
    --    这就是用户反馈的"只有特定视野能看到"。
    require("map.MapRenderer").refreshMapConstants()

    dlog("[RWP] 已装入游戏：%dx%d，%d 省，种子 %s",
        world.W, world.H, world.provinceCount, tostring(world.seed))
    return true
end

--- 新建一块**全海洋的空白世界**（2026-11-22，笔刷搭世界的起点）
---   用户要像 WorldBox 一样从空白开始自己画，而不是必须先跑一次随机生成。
---   只造数据与两张纹理，不切省份；之后用笔刷刷陆地。
---@param w integer
---@param h integer
---@param seed integer|nil
---@return table world
function M.newBlankWorld(w, h, seed)
    local W = math.max(32, math.floor(w or 288))
    local H = math.max(32, math.floor(h or 288))
    local n = W * H
    local elev, biome, land, acc = {}, {}, {}, {}
    for i = 0, n - 1 do
        elev[i] = 0.05
        land[i] = false
        biome[i] = 4            -- 草原（陆地后默认色）
        acc[i] = 0
    end

    local terrImg = WorldGenLua.renderTerrain(elev, biome, land, acc, W, H, 0.5, 0.5)
    local idImg = WorldGenLua.renderLandMask(land, W, H)

    local terrTex = Texture2D:new()
    terrTex:SetNumLevels(1)
    local okDyn = pcall(function()
        terrTex:SetSize(W, H, Graphics:GetRGBAFormat(), TEXTURE_DYNAMIC)
    end)
    if not okDyn then
        terrTex = Texture2D:new()
    end
    pcall(function() terrTex:SetData(terrImg) end)
    local idTex = Texture2D:new()
    idTex:SetData(idImg)

    dlog("[RWP] 新建空白世界 %dx%d", W, H)
    return {
        W = W, H = H, seed = seed or 1,
        terrainTex = terrTex, idTex = idTex,
        terrainImg = terrImg, idImg = idImg,
        provinces = {}, provinceCount = 0,
        fellBack = false, isBlank = true,
        elev = elev, biome = biome, land = land, acc = acc,
        placed = {},
        -- 空白世界：海平面 0.5、陆地高差 0.5（笔刷「降低」/「山峰」用）
        sea = 0.5, landRange = 0.5,
    }
end

--- 在当前运行时世界上切分省份（2026-11-22，「生成省份」按钮）
---
--- 为什么单独一个函数：「生成地图」只产地形底图（不切省），
---   用户在编辑器里看过地形之后再点「生成省份」，才知道要切多细。
---
--- 输入来自 M.generate 的返回值（world.elev / world.biome / world.land / world.acc）。
--- 输出：id 位图 + 省份表，直接改 world 上的字段并返回（不重新生成地形）。
---
---@param world table M.generate 返回的 world
---@param opts table|nil { provinceCount?, seed? }
---@return boolean ok
---@return string|nil err
function M.generateProvinces(world, opts)
    opts = opts or {}
    if not world then return false, "没有已生成的世界" end

    local WorldGenLua = require("systems.WorldGenLua")
    local t0 = os.clock()

    -- 🔴 2026-11-24（用户："点击生成省份为什么没有效果"）：
    --   区块模式为省内存**没有 elev/land**（只有块级陆海），
    --   原来这里一律要求 elev → 直接报"没有地形数据"。
    --   现在区块模式走自己的块级切省（同生成时那条路）。
    if world.chunkMode then
        local blockLand = world.blockLand
        if not blockLand or not blockLand.land then
            return false, "区块世界缺少陆海数据，请重新生成"
        end
        local BW, BH, BK = blockLand.BW, blockLand.BH, blockLand.block
        local bLand = blockLand.land
        -- 省份数按陆地面积算（与生成时同一套规则）
        local landBlocks = 0
        for _, v in pairs(bLand) do if v then landBlocks = landBlocks + 1 end end
        local PER_PROV_BLOCKS = tonumber(opts.perProvBlocks) or 220
        local target = math.max(8, math.min(400, math.floor(landBlocks / PER_PROV_BLOCKS)))
        -- 🔴 2026-12-02（用户："都改成分水岭。换种子用随机数，重新生成省份"）：
        --   与「区块大陆」按钮**同一套分水岭算法**。
        --   每次调用用随机种子 → 同一份地形能切出不同的省界。
        --
        --   ⚠️ elevIn 传 nil：_cutOnly 会自己用 fbm 生成高程噪声。
        --      区块世界的 blockLand.elev 是占位值（0.5），喂给分水岭等于没地形。
        --   ⚠️ land 必须传副本：_cutOnly 会就地 fillHoles 修改它。
        local WS = require("systems.WatershedProvince")
        local landCopy = {}
        for i = 0, BW * BH - 1 do landCopy[i] = bLand[i] and true or false end

        -- 🔴 2026-12-02：种子取自**引擎时钟**，不用 math.random。
        --   原因：分水岭等模块内部会 math.randomseed() 重置全局序列，
        --   导致 math.random 每次都返回同一个值（实测两次都是 7667248）。
        local newSeed = tonumber(opts.seed)
        if not newSeed then
            local t = time:GetElapsedTime()
            newSeed = math.floor((t - math.floor(t)) * 9999999) + 1
            if newSeed <= 0 then newSeed = 1 end
        end
        print(string.format("[RWP] 分水岭切省（种子 %d，目标 %d 省）", newSeed, target))

        local okCut, wLabels, wLand, nprov = pcall(function()
            return WS._cutOnly(BW, BH, newSeed, {
                targetProvinces = target,
                buckets = 1024,
            }, landCopy, nil, function() end, os.clock())
        end)

        if not okCut then
            return false, "分水岭切省失败：" .. tostring(wLabels)
        end
        local bIds, n = wLabels, (nprov or 0)
        if not n or n == 0 then
            return false, "没有陆地可切"
        end
        -- 块级省份表 + 一次遍历重画地形/省ID图
        local provinces = M.buildProvinceTableBlocked(
            bIds, BW, BH, BK, world.W, world.H, n)
        local terrImg, idImg = WorldGenLua.renderBlockedLandAndIds(
            bIds, bLand, BW, BH, BK, world.W, world.H)
        local idTex = Texture2D:new()
        idTex:SetData(idImg)
        world.provinces = provinces
        world.provinceCount = n
        world.idImg = idImg
        world.idTex = idTex
        world.ids = bIds
        world.terrainImg = terrImg
        -- 地形纹理也要换（陆海双色，重新画过）
        local terrTex = Texture2D:new()
        terrTex:SetNumLevels(1)
        local okDyn = pcall(function()
            terrTex:SetSize(world.W, world.H, Graphics:GetRGBAFormat(), TEXTURE_DYNAMIC)
        end)
        if not okDyn then terrTex = Texture2D:new() end
        pcall(function() terrTex:SetData(terrImg) end)
        world.terrainTex = terrTex
        dlog("[RWP] 区块切省完成：%d 省，%.0f ms", n, (os.clock() - t0) * 1000)
        return true
    end

    if not world.elev or not world.land then
        return false, "这个世界没有地形数据（是不是旧版本生成的？请重新生成地图）"
    end
    local W, H = world.W, world.H
    local target = math.floor(opts.provinceCount or 400)
    local seed = opts.seed or world.seed or 1

    -- 用已有的加权 BFS 泛洪切省：
    --   · 高差平方 ×200 → 山脉成为屏障，省不横跨山脊
    --   · 河道 acc ×60  → 省界停在河两岸
    --   · 只在离海岸 >=2 的内陆格撒种 → 不落在地图边缘
    local ids, n = WorldGenLua.cutProvinces(
        world.elev, world.land, world.acc, W, H, target, seed)
    dlog("[RWP] 切省 %.0f ms → %d 省（目标 %d）", (os.clock() - t0) * 1000, n, target)

    if n == 0 then
        -- 空白世界 / 陆地为 0 时属于正常情况（还没刷陆地），给明确提示
        return false, "没有陆地可切（请先用笔刷刷出陆地）"
    end

    -- 省份表：从 id 位图反推中心/面积/多边形/邻接/地形
    local provinces = M.buildProvinceTable(
        ids, W, H, n, world.biome, world.elev, world.land)

    -- id 位图（shader 用 G/B 两通道编码）
    local idImg = WorldGenLua.renderProvinceIds(ids, W, H)
    local idTex = Texture2D:new()
    idTex:SetData(idImg)

    -- 写回 world（外面要拿去 applyToGame）
    world.provinces = provinces
    world.provinceCount = n
    world.idImg = idImg
    world.idTex = idTex
    world.ids = ids

    dlog("[RWP] 生成省份完成：%d 省，总耗时 %.0f ms", n, (os.clock() - t0) * 1000)
    return true
end

--- 清掉运行时世界（回到磁盘上的地图包前调用）
---   🔴 2026-11-15：原来**全项目零调用**，导致生成过随机世界后
---   MapPack.runtimeIdTexture / runtimeProvinces 永久残留 ——
---   之后选「旧大陆」画出来还是那张随机世界（用户截图）。
---   ⚠️ 光清 MapPack 字段不够：Provinces.data 已被 reload 成生成的那套，
---      必须再 reload 一次，让它按当前 activeId 重新读磁盘包。
---   ⚠️ 本函数清完会留下 provincePrefixes = {}（运行时世界没有分片前缀），
---      调用方若切回**同一个**磁盘包，必须重新 setActive 把前缀铺回去。
---@return boolean had 是否真的清掉了一个运行时世界
function M.clearRuntime()
    local MapPack = require("data.MapPack")
    -- ⚠️ 2026-11-19：判定必须把**所有**运行时字段都算上。
    --   原来只看 runtimeProvinces / runtimeIdTexture，而 MapPack.switchTo 会在调本函数
    --   **之前**可能已经清掉这两个 → had 为假 → 省份数据不重载，
    --   Provinces.data 停留在 0（切包后地图空白）。
    local had = MapPack.runtimeProvinces ~= nil or MapPack.runtimeIdTexture ~= nil
        or MapPack.runtimeTerrainTexture ~= nil or MapPack.runtimeWholeTexture ~= nil
    local baseWasSet = MapPack.TERRAIN_BASE ~= nil
    MapPack.runtimeWholeTexture = nil
    MapPack.runtimeWholeImage = nil
    MapPack.runtimeTerrainTexture = nil
    MapPack.runtimeIdTexture = nil
    MapPack.runtimePlaced = nil
    MapPack.runtimeProvinces = nil
    MapPack.runtimeNvgHandle = nil
    MapPack.runtimeNvgTried_ = nil
    MapPack.TERRAIN_LAND_SHOW = nil
    -- 🔴 2026-12-01：省 ID 纹理尺寸（区块模式专用），切回磁盘包必须清掉
    MapPack.ID_TEX_W = nil
    MapPack.ID_TEX_H = nil
    -- 运行时世界设过的地形开关，切回磁盘包必须清掉（否则真实包的荒地也改成露底图）
    if baseWasSet then
        MapPack.TERRAIN_BASE = nil
        MapPack.TERRAIN_PURE = nil
    end
    -- 🔴 2026-11-22 修（用户："返回主菜单再开新游戏，地图还是生成的世界"）：
    --   重载条件不能只看 had。清过一次之后再调本函数时 had=false，
    --   而 Provinces.data 可能**已经被上一次 reload 清成 0**（生成世界那套也没了）
    --   → 直接 skip 重载 → 省份数停在 0，选国页整张图空白。
    --   实测日志：`[Provinces] 运行时数据 0 省` → `Loaded 0 provinces`。
    --   现在只要"陆地地图包有省份却加载成 0"也强制重载一次。
    local provincesEmpty = false
    do
        local okP, Prov = pcall(require, "data.Provinces")
        if okP and Prov then
            provincesEmpty = (#(Prov.data or {}) == 0)
        end
    end
    if had or provincesEmpty then
        -- 🔴 2026-11-22：clearRuntime 会把 provincePrefixes 留成 {}（运行时世界没有分片前缀），
        --   直接 reload 会读到 0 个省（实测 `[Provinces] 运行时数据 0 省` → `Loaded 0`）。
        --   必须先按当前 activeId 把包字段铺回去，再 reload。
        do
            local Prov = require("data.Provinces")
            local noPrefix = (#(MapPack.provincePrefixes or {}) == 0)
            if (#(Prov.data or {}) == 0 or noPrefix) and MapPack.setActive and MapPack.activeId then
                pcall(MapPack.setActive, MapPack.activeId)
            end
        end
        -- 省份数据恢复成当前地图包的那套
        pcall(function() require("data.Provinces").reload() end)
        pcall(function() require("data.Factions").reload() end)
        pcall(function() require("map.MapRenderer").refreshMapConstants() end)
        dlog("[RWP] 已清除运行时世界，并重载磁盘地图包数据（had=%s 省份为空=%s）",
            tostring(had), tostring(provincesEmpty))
    end
    return had
end

return M
