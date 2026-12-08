------------------------------------------------------------------------
-- MapPack.lua — 地图包管理器（2026-08-31）
--
-- "地图包" = 一套完整地图数据（ID 位图 / 成品图瓦片 / 省份数据 / LUT / 投影）。
-- 游戏可选择加载哪套地图包；每个包独立，无继承关系。
--
-- 已注册地图包：
--   * eu4    **旧大陆**（显示名，2026-09-15 用户拍板）—— 欧亚非，2457 省，data/eu4/eu4_provinces.svg 生成
--              将来要加的全球图叫「**新世界**」
--
-- ⚠️ 2026-09-14 删掉了 legacy（旧手绘欧亚非，用户拍板）：
--   它和 eu4 **都是欧亚非**（所以看着像），但省份划分/底图/投影都不同，定位只是"回退用"。
--   删之前查出一个 bug：legacy 的 project() 和它自己的底图对不上
--   （公式只覆盖 24 个经度，底图却是整个世界 → 中国会画到大西洋里）。见制作清单。
--
-- 未来新增地图包（如维多利亚3模组）：
--   1. scripts/data/mappacks/<id>.lua 描述配置
--   2. scripts/data/mappacks/<id>/Provinces_N.lua 省份数据分片
--   3. assets/image/<id>/ 位图/成品图/LUT/瓦片
--   4. 注册进 MapPack.registry 即可
--
-- 用法：
--   local MapPack = require("data.MapPack")
--   MapPack.MAP_W / MapPack.BITMAP_PATH / ...（转发当前包字段）
--   MapPack.project(lon, lat) → x, y
--   MapPack.getActive() / MapPack.setActive("eu4")
------------------------------------------------------------------------

local GameConfig = require("config.GameConfig")

local MapPack = {}

-- 地图包注册表（key = 包 id，与主菜单/存档选择一致）
--
-- 🗺 两张图的关系（2026-09-15）：
--   eu4   = 「旧大陆」—— 源 SVG 裁掉西经 31.5° 以西（欧亚非，2457 省，5640×3840）
--   world = 「新世界」—— 同一份源 SVG **不裁**（全球含美洲/大洋洲，3359 省，9600×3840）
--
--   ⚠️ 两包**共用同一个投影**，只差一个裁剪常数（eu4.lua `CROP_X0 = 495` / world.lua `= 0`）。
--      投影的 x 是纯线性的，所以同一个省在两包里**形状完全一样，只是整体平移 +3960**。
--      但它们仍是**两套独立的省份数据**（id 各自从 1 开始），存档按 mapPack id 区分。
--
-- ⚠️ 铁律：**id 永不变**。显示名随便改（eu4 包现在的显示名是「旧大陆」），
--    存档 / 游玩集里记的都是 id。
-- 🔴 可选字段清单（2026-10-28）
--   这些字段**不是每个包都有**。切包时必须先清空再覆盖，
--   否则上一个包的值会残留 → 渲染用错资源。
--   ⚠️ 以后给地图包加新的可选字段，**必须加进这个清单**。
local OPTIONAL_PACK_FIELDS = {
    "TERRAIN_SHADE_PATH",     -- 地形明暗图（只有有势力的包才需要）
    "TERRAIN_STRENGTH",
    "TERRAIN_FLOOR",
    -- 2026-11-19：运行时世界会把这两个设成 BASE=1 / PURE=0（无主省露地形底图）。
    --   不进清单的话，切回磁盘包时会残留 BASE=1 → 真实包的荒地也改成露底图了。
    "TERRAIN_BASE",
    "TERRAIN_PURE",
    -- 2026-12-05：运行时「地形世界」= 1（无省陆地直接显示地形图，不涂荒地米黄）；
    --   区块大陆 / 磁盘包 = 0。不登记的话切回磁盘包会残留 1。
    "TERRAIN_LAND_SHOW",
    "PROVINCE_ASSET",
    "TILE_PATH_PATTERN",
    "TILE_PX",
}

MapPack.registry = {
    -- 🔵 项目内部用的那张（**有势力**）：我们自己的剧本，玩家下载不到
    eu4   = require("data.mappacks.eu4"),
    -- 🟢 模组提供给玩家的空白图（100010 旧大陆地图）—— 同一份地理数据，**无势力**
    eu4_blank = require("data.mappacks.eu4_blank"),
    -- 🟢 模组提供给玩家的世界地图（100011 世界地图）—— 3359 省，**无势力**
    world = require("data.mappacks.world"),
    -- 春秋（前685年）：中国及周边，1392 省，省界由真实高程切分
    chunqiu = require("data.mappacks.chunqiu"),
    -- 新世界（地形版，2026-12-05）：全球，3157 省，省界由真实高程切分
    worldws = require("data.mappacks.worldws"),
    -- ⚠️ 2026-10-28：这里**只放真正的、磁盘上的地图包**。
    --    运行时生成的世界（编辑器「随机地形」）**不要注册进来** ——
    --    它是一次性的、没保存的，注册了会出现在选国页地图列表里（用户反馈）。
    --    运行时世界走 MapPack.runtimeProvinces / runtimeIdTexture 等字段注入。
}

-- 当前激活地图包 id（开局/存档选择；默认 EU4 主线）
MapPack.activeId = GameConfig.MapPack or "eu4"

---@type table
local active = MapPack.registry[MapPack.activeId]
if not active then
    print("[MapPack] ⚠️ 未知地图包 '" .. MapPack.activeId .. "'，回退 eu4")
    MapPack.activeId = "eu4"
    active = MapPack.registry.eu4
end

-- 转发当前包的全部配置字段（除函数）
for k, v in pairs(active) do
    if k ~= "project" then
        MapPack[k] = v
    end
end

--- 当前包已登记的所有数据分片前缀（require 用，形如 "data.mappacks.eu4.Provinces_%d"）
---@type string[]
MapPack.provincePrefixes = active.PROVINCE_FILES or {}

--- 当前包的「资源型」省份数据路径（assets 下 JSON，按需下载；无则 nil）
--- 大数据包用这个把省份数据搬出首包（如旧 legacy 把 3.9MB 省份数据塞进 assets/data/）
---@type string|nil
MapPack.provinceAsset = active.PROVINCE_ASSET

--- 投影：经纬度 → 地图逻辑像素
---@param lon number
---@param lat number
---@return number x
---@return number y
function MapPack.project(lon, lat)
    return active.project(lon, lat)
end

--- 当前地图包对象（含全部字段与方法）
---@return table
function MapPack.getActive()
    return active
end

-- ---------------------------------------------------------------------------
-- 地图包启用/禁用（2026-10-29）
--
-- 用户要求：载入界面「地图」栏前两格放内置两张图，可以删除；
-- 删掉后去模组里能重新下载回来。
--
-- 实现方式：**不删文件**（文件在包里，删了就没法下载回来），
-- 只维护一份「被禁用的包 id」清单，存到本地。
--   - 禁用 = 从可选列表里消失、不能 switchTo
--   - 恢复 = 从清单移除
-- ⚠️ 至少要留一张可用地图，否则游戏无法开局 —— 由 canDisable() 拦。
-- ---------------------------------------------------------------------------
local DISABLED_PATH = "map_packs_disabled.json"

---@type table<string, boolean>|nil  缓存：id -> true 表示已被禁用
local disabledCache_ = nil

--- 读禁用清单
---@return table<string, boolean>
local function loadDisabled()
    if disabledCache_ then return disabledCache_ end
    local out = {}
    local fs = GetFileSystem()
    if fs and fs:FileExists(DISABLED_PATH) then
        local f = File(DISABLED_PATH, FILE_READ)
        if f and f:IsOpen() then
            local text = f:ReadString()
            f:Close()
            if text and text ~= "" then
                local ok, data = pcall(cjson.decode, text)
                if ok and type(data) == "table" and type(data.ids) == "table" then
                    for _, id in ipairs(data.ids) do out[id] = true end
                end
            end
        end
    end
    disabledCache_ = out
    return out
end

--- 存禁用清单
local function saveDisabled()
    local ids = {}
    for id in pairs(loadDisabled()) do ids[#ids + 1] = id end
    table.sort(ids)
    local okEnc, text = pcall(cjson.encode, { version = 1, ids = ids })
    if not okEnc then return false end
    local f = File(DISABLED_PATH, FILE_WRITE)
    if not f or not f:IsOpen() then return false end
    f:WriteString(text)
    f:Close()
    return true
end

--- 该地图包是否被禁用
---@param id string
---@return boolean
function MapPack.isDisabled(id)
    -- 2026-11-14：地图现在是**数据模组**（100010 旧大陆 / 100011 新世界）。
    --   两个来源任一成立就算"不可用"：
    --     ① mods 里这套地图模组被关掉了（游玩集里取消勾选）
    --     ② 旧的"在载入界面删除地图"记录（map_packs_disabled.json，继续兼容老档/老操作）
    --   这样模组开关能直接控制地图列表，不必再往 MapPack 里加一套新机制。
    local okF, Features = pcall(require, "core.Features")
    if okF and type(Features) == "table" and type(Features.onMap) == "function" then
        local okM, on = pcall(Features.onMap, id)
        if okM and not on then return true end
    end
    return loadDisabled()[id] == true
end

--- 是否还能禁用（至少留一张可用）
---@param id string
---@return boolean ok
---@return string|nil reason
function MapPack.canDisable(id)
    local dis = loadDisabled()
    if dis[id] then return false, "已经是禁用状态" end
    -- ⚠️ 2026-11-14：不能只看 map_packs_disabled.json，还要看模组开关。
    --   否则"模组里关掉的地图"会被算作"还留着的那张"，导致误判可以删。
    local remain = 0
    for pid in pairs(MapPack.registry) do
        if pid ~= id and not MapPack.isDisabled(pid) then remain = remain + 1 end
    end
    if remain <= 0 then
        return false, "至少要保留一张地图，否则无法开局"
    end
    return true, nil
end

--- 禁用（删除）一张地图
---@param id string
---@return boolean ok
---@return string|nil reason
function MapPack.disable(id)
    if not MapPack.registry[id] then return false, "没有这张地图" end
    local ok, reason = MapPack.canDisable(id)
    if not ok then return false, reason end
    loadDisabled()[id] = true
    if not saveDisabled() then return false, "写入失败" end
    print("[MapPack] 已禁用地图包: " .. id)
    return true, nil
end

--- 恢复（下载）一张地图
---@param id string
---@return boolean ok
function MapPack.enable(id)
    if not MapPack.registry[id] then return false, "没有这张地图" end
    local dis = loadDisabled()
    if not dis[id] then return true end
    dis[id] = nil
    disabledCache_ = dis
    local ok = saveDisabled()
    print("[MapPack] 已恢复地图包: " .. id .. " ok=" .. tostring(ok))
    return ok
end

--- 可用地图包列表（按 registry 声明顺序，排除已禁用）
---@return table[] 每项 { id, name, entry }
function MapPack.listAvailable()
    local out = {}
    -- registry 是普通表，顺序不可靠 → 用固定优先序（eu4 在前，world 在后）
    local ORDER = { "eu4", "world", "worldws" }
    local seen = {}
    for _, id in ipairs(ORDER) do
        local p = MapPack.registry[id]
        -- ⚠️ 2026-11-14：必须走 isDisabled（含模组开关判定），
        --   不能直接读 loadDisabled() —— 否则模组关掉的地图仍会出现在列表里。
        if p and not MapPack.isDisabled(id) then
            out[#out + 1] = { id = id, name = tostring(p.name or id), entry = p }
            seen[id] = true
        end
    end
    for id, p in pairs(MapPack.registry) do
        if not seen[id] and not MapPack.isDisabled(id) then
            out[#out + 1] = { id = id, name = tostring(p.name or id), entry = p }
        end
    end
    return out
end

--- 全部地图包（含被禁用的），供模组下载界面用
---@return table[] 每项 { id, name, disabled, entry }
function MapPack.listAll()
    local out = {}
    local ORDER = { "eu4", "world", "worldws" }
    local seen = {}
    for _, id in ipairs(ORDER) do
        local p = MapPack.registry[id]
        if p then
            out[#out + 1] = { id = id, name = tostring(p.name or id), disabled = MapPack.isDisabled(id), entry = p }
            seen[id] = true
        end
    end
    for id, p in pairs(MapPack.registry) do
        if not seen[id] then
            out[#out + 1] = { id = id, name = tostring(p.name or id), disabled = MapPack.isDisabled(id), entry = p }
        end
    end
    return out
end

--- 清缓存（测试用）
function MapPack._resetDisabledCache()
    disabledCache_ = nil
end

--- 切换到指定地图包（运行时热切换需调用方重建 Provinces 索引与渲染器）
---@param id string
---@return boolean 是否成功
function MapPack.setActive(id)
    local p = MapPack.registry[id]
    if not p then
        return false
    end
    -- ⚠️ 被禁用（在载入界面删除）的包不能激活
    if MapPack.isDisabled and MapPack.isDisabled(id) then
        print("[MapPack] ⚠️ 地图包已被禁用: " .. tostring(id))
        return false
    end
    MapPack.activeId = id
    active = p
    -- ⚠️ 2026-10-28：先清掉**可选**字段，再覆盖。
    --   否则上一个包声明的字段会残留（实测：从 eu4 切到 random1 后，
    --   MapPack.TERRAIN_SHADE_PATH 仍是 eu4 的路径 → shader 把 5640×3840 的
    --   地形图贴到 1200×600 的世界包上，纹理错位）。
    for _, k in ipairs(OPTIONAL_PACK_FIELDS) do
        MapPack[k] = nil
    end
    for k, v in pairs(active) do
        if k ~= "project" then
            MapPack[k] = v
        end
    end
    MapPack.provincePrefixes = active.PROVINCE_FILES or {}
    MapPack.provinceAsset = active.PROVINCE_ASSET
    print("[MapPack] 切换到地图包: " .. p.name)
    return true
end

--- 换地图包 —— **完整流程**（2026-09-15）
---
--- 为什么不能只调 `setActive`：地图包不只是"几个字段"。省份数据、渲染器的模块级常量、
--- 空间索引，全都是**加载时按当时那个包算好**的。只切字段会出现：
---   ① 省份数据还是旧包的（形状/数量都不对）
---   ② 渲染常量还是旧包的 → **画面压扁 + 点击命中错位**（用户实测"点不了"就是这个）
---
--- 本函数负责"包里这套数据"的四件事，**别的不管**：
---   ① 包的字段（setActive）→ ② 省份数据（Provinces.reload）
---   → ③ 势力数据（Factions.reload，按包给；如新世界无势力）→ ④ 渲染常量+空间索引
---
--- ⚠️ 调用方**还要自己处理**依赖地图的东西：底图缓存、现有的 MapWidget、GameState 里的省份表…
--- ⚠️ **局内（已经开局）不要调**：世界数据全按**省份 id** 存，换包 = 换整套 id 空间，必然对不上。
---    只有"还没开局"的地方（选国页 / 编辑器）能换。业界也一样（P 社换图 mod = 旧存档报废）。
---@param id string 目标包 id
---@return boolean ok
function MapPack.switchTo(id)
    if not MapPack.registry[id] then
        print("[MapPack] ⚠️ switchTo：没有这个包 " .. tostring(id))
        return false
    end
    -- 🔴 2026-11-15 修（用户："我的地图怎么变成这个样子了"，截图显示的是上次生成的随机世界）：
    --   编辑器「生成地图」会写 MapPack.runtimeIdTexture / runtimeProvinces，
    --   而 RuntimeWorldPack.clearRuntime() **全项目零调用** → 运行时世界永久残留。
    --   这里统一交给 clearRuntime（它同时会 reload 省份数据、重置渲染常量）。
    --   ⚠️ 必须放在下面「id == activeId 直接 return」**之前** ——
    --      生成随机世界时 activeId 不变（仍是 eu4），那条幂等判断会把清理挡掉。
    --
    -- 🔴 2026-11-19：clearRuntime 会把 provincePrefixes 清成 {}（运行时世界没有分片前缀）。
    --   若目标包就是当前包，下面的幂等 return 会把前缀留在空表上 →
    --   Provinces.data = 0（整个地图空白）。所以先记下是否需要重铺字段，
    --   走 return 分支时必须再 setActive 一次。
    local clearedRuntime = false
    do
        local okR, RWP = pcall(require, "systems.RuntimeWorldPack")
        if okR and RWP and RWP.clearRuntime then
            clearedRuntime = RWP.clearRuntime() and true or false
        end
    end

    if id == MapPack.activeId then
        -- 已经是这个包：字段不用重设（clearRuntime 已把省份数据还原）
        -- ⚠️ 但清过运行时世界的话，包字段（provincePrefixes / 尺寸 / 投影 / 底图路径）
        --    全被清空了，必须重新铺一遍，否则省份数据加载不到。
        if clearedRuntime then
            MapPack.setActive(id)
            require("data.Provinces").reload()
            require("data.Factions").reload()
            require("map.MapRenderer").refreshMapConstants()
            print("[MapPack] 已清除运行时世界，包字段已重铺：" .. tostring(id))
        end
        return true
    end
    -- ⚠️ 用 require 而不是文件顶部的局部变量：MapPack ↔ Provinces ↔ MapRenderer 三者互相引用，
    --    顶部 require 会成环；放在函数里（调用时才加载）就没这个问题。
    --
    -- 🔴 2026-10-11 实测补充：**这几行是循环依赖的安全阀，不要挪到文件顶部。**
    --    `tools/check-deps.py` 报出 5 处循环依赖（GameState→Factions→MapPack→MapRenderer→GameState 等），
    --    实测三种加载顺序 + 清缓存单独加载均**无半成品**（GameState.provinces / MapRenderer.create 都正常）——
    --    原因就是这里用「函数内 require」延迟加载，打破了环。
    --    一旦挪到顶部 → 循环 require 会返回**未构造完的表** → 地图初始化崩。
    --    回归脚本：scripts/tests/CycleStrictCheck.lua（改 require 结构后跑一次）。
    MapPack.setActive(id)                                  -- ① 字段
    require("data.Provinces").reload()                     -- ② 整套省份数据
    require("data.Factions").reload()                      -- ③ 势力数据（按包：新世界 = 无势力）
    require("map.MapRenderer").refreshMapConstants()       -- ④ 渲染常量 + 空间索引
    return true
end


-- ⚠️ 启动兜底：如果当前激活的地图包被禁用了，自动切到第一个可用的
do
    if MapPack.isDisabled(MapPack.activeId) then
        local avail = MapPack.listAvailable()
        if #avail > 0 then
            MapPack.activeId = avail[1].id
            active = MapPack.registry[MapPack.activeId]
            print("[MapPack] ⚠️ 原地图包已被禁用，自动切到: " .. MapPack.activeId)
        end
    end
end

print("[MapPack] 激活地图包: " .. active.name)

return MapPack
