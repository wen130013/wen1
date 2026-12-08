------------------------------------------------------------------------
-- MapColors.lua — 地图配色的唯一定义处（2026-11-25）
--
-- 为什么要有这个文件：
--   同一组颜色原来在 5 个文件里各抄了一份（MapLayer / MapRenderer /
--   MapShaderRenderer / SaveThumb / ParadoxMapV4.shader），
--   改一处忘一处就会不一致，实际已经出现过偏差
--   （SaveThumb 的 WASTELAND 是 200,162,98，主地图是 210,196,158）。
--
--   现在所有 Lua 侧统一 require 本文件；shader 侧的颜色以本文件为准手写同步
--   （shader 无法跨语言读 Lua 常量，只能靠注释标注"与 MapColors 一致"）。
--
-- 语义约定（2026-11-25 用户拍板）：
--   UNOWNED   无主省份（有省份数据，只是没人占领）→ 灰白
--   WASTELAND 荒地（isWasteland=true，不可占领）    → 米黄
--   没有"陆地但无省份"这一档 —— 所有陆地都必须分到省份。
------------------------------------------------------------------------

local MapColors = {}

--- 海面（与主地图 LUT 海色一致：MapShaderRenderer 的 SEA_COLOR）
MapColors.SEA = { 156, 183, 212 }
--- 无主省份（灰白）
MapColors.UNOWNED = { 206, 204, 199 }
--- 荒地（米黄，不可占领）
MapColors.WASTELAND = { 210, 196, 158 }

------------------------------------------------------------------------
-- 打包成整数（部分模块用整数做快速比较 / 分组）
------------------------------------------------------------------------
---@param c integer[] {r,g,b}
---@return integer
function MapColors.key(c)
    return (c[1] or 0) * 65536 + (c[2] or 0) * 256 + (c[3] or 0)
end

MapColors.SEA_KEY = MapColors.key(MapColors.SEA)
MapColors.UNOWNED_KEY = MapColors.key(MapColors.UNOWNED)
MapColors.WASTELAND_KEY = MapColors.key(MapColors.WASTELAND)

--- 把 {r,g,b} 拆成三个返回值（很多调用点是 `local r,g,b = ...` 的形式）
---@param c integer[]
---@return integer r, integer g, integer b
function MapColors.rgb(c)
    return c[1] or 0, c[2] or 0, c[3] or 0
end

return MapColors
