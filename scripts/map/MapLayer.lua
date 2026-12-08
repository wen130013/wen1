------------------------------------------------------------------------
-- MapLayer.lua — 地图 3D 渲染层（P 社式 shader 地图的宿主）
--
-- 职责：管理「地图场景 + 正交相机 + 视口」的生命周期，供 MapWidget 驱动：
--   MapLayer.enable()                     打开地图层（进入地图界面时）
--   MapLayer.disable()                    关闭地图层（回主菜单等）
--   MapLayer.getShaderRenderer()          取 MapShaderRenderer（传给 MapRenderer.create）
--   MapLayer.syncRect(x, y, w, h)         视口矩形对齐到 MapWidget 的逻辑布局
--   MapLayer.isEnabled()
--
-- 视口矩形：引擎 Viewport.rect 用物理像素、原点在屏幕左上；
--   UI 布局是逻辑像素（物理 = 逻辑 × DPR），故这里乘 DPR 对齐，
--   保证 3D 地图只画在 MapWidget 的区域内（否则会跑到其它面板下面）。
------------------------------------------------------------------------

local MapShaderRenderer = require("map.MapShaderRenderer")

local MapLayer = {}

---@type Scene|nil
local scene_ = nil
---@type table|nil MapShaderRenderer
local shader_ = nil
---@type Viewport|nil
local viewport_ = nil
local enabled_ = false

--- 懒创建场景 / 渲染器 / 视口
---@param colorFn function|nil 省 id → {r,g,b} 显示色（0-255）
---@param factionKeyFn function|nil 省 id → 势力键（整数，同键不画边界）
---@param occupiedFn function|nil 省 id → boolean（被占领、尚未割让）
---@return table MapShaderRenderer
function MapLayer.ensure(colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
    if not scene_ then
        scene_ = Scene()
        scene_:CreateComponent("Octree")
        shader_ = MapShaderRenderer.create(scene_, colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
        viewport_ = Viewport:new(scene_, shader_:getCamera())
        viewport_.rect = IntRect(0, 0, graphics.width, graphics.height)

        print("[MapLayer] 地图 3D 层已创建（" .. MapPackName() .. "）")
    elseif colorFn then
        -- 已创建过但这次带了取色函数 → 刷新 LUT（势力归属变化后重进地图时会走这里）
        shader_:updateLUT(colorFn, factionKeyFn, occupiedFn, occupiedColorFn)
    end
    return shader_ --[[@as table]]
end

--- 当前地图包名（仅用于日志）
---@return string
function MapPackName()
    local ok, MapPack = pcall(require, "data.MapPack")
    if ok and MapPack and MapPack.getActive then
        local p = MapPack.getActive()
        return (p and p.name) or "?"
    end
    return "?"
end

---@return table|nil MapShaderRenderer（未创建时返回 nil）
function MapLayer.getShaderRenderer()
    return shader_
end

-- ---------------------------------------------------------------------------
-- 取色函数（供 shader 的 LUT 使用）
--   shader 每像素读到省号后，用这两张表决定"什么颜色"和"和谁同国（不画界）"
-- ---------------------------------------------------------------------------

--- 政治视图取色：省 → 当前归属势力的颜色（无主 = 米色）
---@param gs table GameState（或选国页构造的 selectGS）
---@return function colorFn 省 id → {r,g,b}
---@return function factionKeyFn 省 id → 势力键（整数；无主省用 256+id 保证各省独立）
---@return function occupiedFn 省 id → boolean（被占领、尚未割让）
function MapLayer.makePoliticalFns(gs)
    local Factions = require("data.Factions")
    -- ⚠️ isOcean / isWasteland 在**静态省份数据**里，不在 gs.provinces ——
    --   选国页的 selectGS.provinces 只有 ownerId，只查 gs 会把海洋当陆地染色。
    local Provinces = require("data.Provinces")
    -- ⚠️ 2026-10-21：无主土地与荒地**必须不同色**（用户："荒地和未被占领的土地现在
    --   是一个颜色，需要修改"）。数值对齐 2D 的 UNOWNED_* / WASTELAND_*（MapRenderer.lua）。
    --   用户最终要求"全部像当初一样" → 无主 = 灰白 206,204,199。
    --   🔴 2026-11-25：配色统一到 map/MapColors.lua（唯一定义处）。
    local MapColors = require("map.MapColors")
    local UNOWNED   = MapColors.UNOWNED   -- 无主土地（灰白，同 2D）
    -- 荒地（isWasteland）：2026-11-03 用户要求「不要显示米黄，直接露出地形底图」。
    --   shader 侧靠 TERRAIN_BASE 把「无主/荒地」判为不填色、改用 terrain_map。
    --   这里返回 nil 表示「不写 LUT 颜色」，配合 shader 的 unowned 判定生效。
    --   ⚠️ 只在 TERRAIN_BASE = 1 时走这条；=0 时保留原来的米黄（旧行为）。
    local WASTELAND = MapColors.WASTELAND   -- 荒地（米色，同 2D）

    -- 🔴 2026-11-15：地图包可声明 IGNORE_WASTELAND = true，把 isWasteland 一律当 false。
    --   用于「旧大陆（空白）」这类"整张图都能占领"的沙盒包 ——
    --   它们和 eu4 共用静态省份数据（92% 标着荒地），但语义上应该全省可占领。
    local ignoreWaste = (function()
        local ok, MP = pcall(require, "data.MapPack")
        if not ok or not MP or not MP.getActive then return false end
        local pk = MP.getActive()
        return pk and pk.IGNORE_WASTELAND == true
    end)()

    -- 势力色按 factionId 缓存（LUT 构建时逐省调用，避免重复查表）
    local colorCache = {}
    local function factionColor(fid)
        local c = colorCache[fid]
        if c then return c end
        local f = gs.factions and gs.factions[fid]
        c = (f and f.color) or Factions.neutralColor
        colorCache[fid] = c
        return c
    end

    --- 省 → **原主色**（2026-10-26 改）
    ---   原来用 `occupiedBy or ownerId`（实控方优先）→ 被占领省整块变成占领方色，
    ---   看不出原主是谁。现在改成**永远用 ownerId**：
    ---     地面 = 原主的颜色，占领方色改由 occupiedColorFn 走**条纹**。
    ---   这正是 AoH3 的做法（用户："我们学的是历史时代3"）。
    ---@param pid number
    ---@return number[]|nil
    local function colorFn(pid)
        local static = Provinces.byId and Provinces.byId[pid]
        if static and static.isOcean then return nil end   -- 海 → shader 用海色

        local p = gs.provinces and gs.provinces[pid]
        if p and p.isOcean then return nil end

        -- 🔴 2026-11-24（用户："未占领地区不应该是我们规定的颜色吗那一个颜色"）：
        --   删除了区块模式的 chunkColor 随机上色 —— 无主省必须统一用 UNOWNED 灰白。
        --   （之前每省随机取色，400 省把地图变成打翻的调色板。）

        -- 🔴 2026-11-23（用户："这些白色还有势力的颜色怎么都没有了"）：
        --   **优先级必须是一次判完**，荒地只在"无主"时才生效。
        --   原顺序是「先判荒地 → 再判归属」，于是春秋地图里 146 个
        --   isWasteland=true 的**有主**省全被涂成荒地米黄 → 势力色集体消失。
        --   正确优先级：① 有主 → 势力色  ② 无主+荒地 → 米黄  ③ 无主 → 无主灰
        --   ⚠️ ignoreWaste（空白沙盒包）时把荒地当作普通无主省。
        local fid = p and p.ownerId                        -- 只认正式归属，不看占领
        if fid then
            local c = factionColor(fid)
            return { c[1], c[2], c[3] }
        end
        local isWaste = (not ignoreWaste)
            and ((static and static.isWasteland) or (p and p.isWasteland))
        if isWaste then
            return WASTELAND
        end
        return UNOWNED                                     -- 无主陆地（≠ 荒地）
    end

    --- 势力键：同键不画边界（只在国与国之间画）
    ---
    --- ⚠️ 2026-10-29 改（用户："载入的是地图，为什么还有这些省份的边框"）：
    ---   原来无主省返回 256+pid（每省唯一键）→ 无主省之间也画界。
    ---   这在**开局后**是有意义的（无主地也需要边界感，照 P 社），
    ---   但在**编辑器里只载入地图、还没建国**时，2457 个省全是无主 →
    ---   满屏深灰框线，把地形全糊住了。
    ---   现在：无主省**统一返回同一个键**（271），彼此之间不画线；
    ---   有国家的省照常用势力 id，国界照常画。
    ---
    --- ⚠️ 2026-11-03：荒地（isWasteland）在 TERRAIN_BASE=1 时返回 TERRAIN_KEY=65535，
    ---   shader 见到该键就把该省画成 terrain_map 的地形色（用户："荒地从此显示底图"）。
    local UNOWNED_KEY = 271
    local TERRAIN_KEY = 65535
    -- 是否让荒地露地形底图（读一次，两个函数共用）
    --   ⚠️ 必须走 getActive()：MapPack 本身只是注册表，不通字段
    --      （直接写 MapPack.TERRAIN_BASE 永远是 nil，2026-11-03 踩过）
    local useTerrainBase = (function()
        local ok, MP = pcall(require, "data.MapPack")
        if not ok or not MP or not MP.getActive then return false end
        local pk = MP.getActive()
        return pk and (tonumber(pk.TERRAIN_BASE) or 0) > 0.5

    end)()
    ---@param pid number
    ---@return number
    local function factionKeyFn(pid)
        local static = Provinces.byId and Provinces.byId[pid]
        if static and static.isOcean then return 0 end
        local p = gs.provinces and gs.provinces[pid]
        if p and p.isOcean then return 0 end
        -- 荒地 → 地形键（TERRAIN_BASE=1 时），shader 据此露地形底图
        -- ⚠️ ignoreWaste（空白沙盒包）时不打地形键，当作普通无主省
        -- 🔴 2026-11-23：与 colorFn 同源修正 —— **先判归属，再判荒地**。
        --   否则有主的荒地省会拿到 TERRAIN_KEY，shader 把势力色整个跳过
        --   （用户："势力的颜色怎么都没有了"）。
        local fid = p and (p.occupiedBy or p.ownerId)
        if fid then return fid end
        if not ignoreWaste and useTerrainBase
            and ((static and static.isWasteland) or (p and p.isWasteland)) then
            return TERRAIN_KEY
        end
        return UNOWNED_KEY
    end

    --- 被占领标记（shader 据此叠斜纹）
    ---@param pid number
    ---@return boolean
    local function occupiedFn(pid)
        local p = gs.provinces and gs.provinces[pid]
        if not p then return false end
        return p.occupiedBy ~= nil and p.occupiedBy ~= p.ownerId
    end

    --- 占领方颜色（2026-10-26，用户："条纹的颜色应该是占领国的，我们学的是历史时代3"）
    ---   地面用**原主色**、条纹用**占领方色** —— 这样一眼看出"这块地原本是谁的、现在谁占着"。
    ---   未占领 → 返回 nil（shader 侧回落到原主色，不会产生色差）。
    ---@param pid number
    ---@return number[]|nil {r,g,b}
    local function occupiedColorFn(pid)
        local p = gs.provinces and gs.provinces[pid]
        if not p then return nil end
        local occ = p.occupiedBy
        if not occ or occ == p.ownerId then return nil end
        local c = factionColor(occ)
        if not c then return nil end
        return { c[1], c[2], c[3] }
    end

    return colorFn, factionKeyFn, occupiedFn, occupiedColorFn
end

--- 取 shader 渲染器；shader 编译失败时返回 nil（调用方回退旧瓦片渲染）
---@return table|nil
function MapLayer.getShaderRendererOrNil()
    local ok, sr = pcall(MapLayer.ensure)
    if not ok or not sr then return nil end
    if sr.failed then return nil end
    return sr
end

---@return boolean
function MapLayer.isEnabled()
    return enabled_
end

--- 打开地图层：把地图视口挂到 renderer 上（UI 仍叠加在其上）
function MapLayer.enable()
    MapLayer.ensure()
    if not enabled_ then
        renderer:SetNumViewports(1)
        renderer:SetViewport(0, viewport_)
        enabled_ = true
    end
end

--- 关闭地图层：摘掉视口（主菜单/纯 UI 界面时调用，避免地图画在背景）
function MapLayer.disable()
    if enabled_ then
        -- 引擎不允许 SetViewport(0, nil)，用「视口数量置 0」删除
        renderer:SetNumViewports(0)
        enabled_ = false
    end
end

--- 彻底拆除地图层（换地图包/离开地图界面时调用）
---   与 disable 的区别：disable 只摘视口（保留场景，下次快）；
---   destroy 连场景一起丢，下次 ensure 会全新建（换包必须，否则旧尺寸/位图残留）。
function MapLayer.destroy()
    if enabled_ then
        renderer:SetNumViewports(0)
        enabled_ = false
    end
    scene_ = nil
    shader_ = nil
    viewport_ = nil
end

--- 重建地图层（运行时切换地图包后调用：位图/尺寸都换了，必须重建场景与材质）
--- 调用方需重新取 getShaderRenderer() 并交给自己的 MapWidget。
---@param colorFn function|nil 省 id → {r,g,b}
---@param factionKeyFn function|nil 省 id → 势力键
---@param occupiedFn function|nil 省 id → boolean
---@return table MapShaderRenderer
function MapLayer.rebuild(colorFn, factionKeyFn, occupiedFn)
    if scene_ then
        scene_ = nil
    end
    shader_ = nil
    viewport_ = nil
    enabled_ = false
    local sr = MapLayer.ensure(colorFn, factionKeyFn, occupiedFn)
    MapLayer.enable()
    print("[MapLayer] 地图 3D 层已重建（" .. MapPackName() .. "）")
    return sr
end

--- 体检信息（手机排查用；DebugOverlay 每秒调用）
---@return string[]
function MapLayer.getStatusLines()
    local out = {}
    local dpr = graphics:GetDPR() or 1
    local lw, lh = -1, -1
    local okUI, UI = pcall(require, "urhox-libs/UI")
    if okUI and UI.GetWidth then lw, lh = UI.GetWidth(), UI.GetHeight() end
    out[#out + 1] = string.format("屏 %dx%d dpr=%.2f UI逻辑 %.0fx%.0f",
        graphics.width, graphics.height, dpr, lw, lh)
    if viewport_ then
        local r = viewport_.rect
        out[#out + 1] = string.format("3D视口 %d,%d-%d,%d %s",
            r.left, r.top, r.right, r.bottom, enabled_ and "已挂载" or "未挂载")
    else
        out[#out + 1] = "3D视口 未创建"
    end
    if shader_ then
        out[#out + 1] = string.format("判省图 %s 降级1/%d shader:%s",
            tostring(shader_.idTexInfo_ or "?"), shader_.texelDiv_ or 1,
            shader_.failed and "失败→瓦片回退" or "OK")
    else
        out[#out + 1] = "地图层 未创建"
    end
    return out
end

--- 视口矩形对齐到 MapWidget 的逻辑布局
--- ⚠️ UI 逻辑坐标 ≠ 物理像素：UI 库按 scale 把逻辑尺寸映射到物理窗口
---   （实测 800×600 窗口下逻辑空间是 876×657，scale≈0.913，与 DPR 无关），
---   因此必须用「物理尺寸 / UI 逻辑尺寸」求真实比例，直接乘 DPR 会错位。
---@param x number
---@param y number
---@param w number
---@param h number
function MapLayer.syncRect(x, y, w, h)
    if not viewport_ then return end
    if not (x == x and y == y and w == w and h == h) then return end  -- NaN 防御
    if w <= 0 or h <= 0 then return end
    local scaleW, scaleH = 1.0, 1.0
    local ok, UI = pcall(require, "urhox-libs/UI")
    if ok and UI.GetWidth and UI.GetHeight then
        local lw, lh = UI.GetWidth(), UI.GetHeight()
        if lw and lw == lw and lw > 0 then scaleW = graphics.width / lw end
        if lh and lh == lh and lh > 0 then scaleH = graphics.height / lh end
    end
    if not (scaleW == scaleW) or scaleW <= 0 then scaleW = 1.0 end
    if not (scaleH == scaleH) or scaleH <= 0 then scaleH = 1.0 end
    local l = math.floor(x * scaleW + 0.5)
    local t = math.floor(y * scaleH + 0.5)
    local r = math.floor((x + w) * scaleW + 0.5)
    local b = math.floor((y + h) * scaleH + 0.5)
    local rect = viewport_.rect
    if rect.left ~= l or rect.top ~= t or rect.right ~= r or rect.bottom ~= b then
        viewport_.rect = IntRect(l, t, r, b)
        print(string.format("[MapLayer] 视口矩形 → (%d,%d)-(%d,%d) scale=%.3f",
            l, t, r, b, scaleW))
    end
end

return MapLayer
