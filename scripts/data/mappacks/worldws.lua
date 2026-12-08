-- ============================================================
-- 地图包：新世界（地形版） —— 用分水岭切省（2026-12-05）
--
-- 与 world 包的关系：
--   · 陆地轮廓、底图、投影 **完全复用 world**（同一份 province_id 的海陆边界）
--   · 区别只在**省界**：world 是 EU4 的 3359 省行政区划，
--     本包是分水岭切出来的 592 省（区域加权密度 + 小省合并 + 填湖）
--   · 小岛策略：碎岛按 48px 网格聚成「群岛省」，全部保留（2026-12-05 用户拍板）
--
-- 群岛阈值 250px²（低于此删海）；大陆省最小 1200px²（低于此并入邻省）
-- 生成脚本：_tmp_worldscheme/gen_ws4.py + export.py
-- ============================================================
return {
  id = "worldws",
  name = "新世界（地形版）",
  desc = "全球地图 · 分水岭切省 · 592 省（区域密度 + 群岛省）",
  MAP_W = 9600,
  MAP_H = 3840,
  BITMAP_W = 9600,
  BITMAP_H = 3840,
  BITMAP_SCALE = 1.0,
  BITMAP_PATH = "image/worldws/province_id.png",
  PROVINCE_ID_PATH = "image/worldws/province_id.png",
  PROVINCE_LUT_PATH = "image/worldws/province_lut.png",

  WHOLE_IMAGE_PATH      = "image/worldws/map_terrain.jpg",
  WHOLE_IMAGE_HALF_PATH = "image/worldws/map_terrain_half.jpg",
  NEUTRAL_WHOLE_IMAGE_PATH      = "image/worldws/map_terrain.jpg",
  NEUTRAL_WHOLE_IMAGE_HALF_PATH = "image/worldws/map_terrain_half.jpg",

  PROVINCE_FILES = { "data.mappacks.worldws.Provinces_%d" },
  INITIAL_ZOOM = 0.094,
  MIN_ZOOM = 0.05,
  MAX_ZOOM = 4,
  LUT_W = 4096,

  -- 投影与 world 完全一致
  project = function(lon, lat)
    local x = ((lon + 180.0) / 360.0 * 1200.0 - 0) * 8
    local y = (78.54 - lat) * 3.981 * 8
    return x, y
  end,
}
