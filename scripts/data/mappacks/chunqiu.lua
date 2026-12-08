-- ============================================================
-- 地图包：春秋（前 685 年，齐桓公即位）
-- 由 gen_chunqiu_map.py 生成
--
-- 与 eu4 / world 的区别：
--   · 覆盖范围只到**中国及周边**（东经 70-140，北纬 15-55）
--   · 省界来自**真实高程**的 watershed 切分（形状自然，沿山脉走）
--   · 势力疆域据谭其骧《中国历史地图集》第一册（前 685 年）
--
-- ⚠️ 地图尺寸 2800×2080（只覆盖春秋诸侯国实际范围：东经95-130，北纬20-46）
-- ============================================================
return {
  id = "chunqiu",
  name = "春秋",
  desc = "春秋时期（前685年，齐桓公即位）· 中国及周边 · 1400 省",
  -- ⚠️ 2026-11-09：2800×2080 → 5600×4160（用户："这个边界怎么两层…电脑版也出于损失"）。
  --   位图分辨率决定放大后的台阶高度：MAX_ZOOM=10 时 2800 宽 = 1 texel 铺 10 屏幕像素
  --   → 省界台阶 10px（截图里看到的锯齿）；5600 宽时降到 5px，配合 shader 抗锯齿就不明显。
  MAP_W = 5600,
  MAP_H = 4160,
  BITMAP_W = 5600,
  BITMAP_H = 4160,
  BITMAP_SCALE = 1.0,

  -- ⚠️ 2026-11-11：BITMAP_PATH / PROVINCE_LUT_PATH 是**过期字段** ——
  --   全工程没有任何代码读取它们（真实用的是 PROVINCE_ID_PATH + 运行时 LUT 纹理），
  --   而这两个文件从来没生成过。留着只会在资源引用检查里报"缺失"。
  -- BITMAP_PATH = "image/chunqiu/map_political.png",
  PROVINCE_ID_PATH = "image/chunqiu/province_id.png",
  -- PROVINCE_LUT_PATH = "image/chunqiu/province_lut.png",

  -- 整图底图：直接用生成的地形图（与省位图同源，海岸线严格对齐）
  WHOLE_IMAGE_PATH      = "image/chunqiu/terrain_shade.jpg",
  WHOLE_IMAGE_HALF_PATH = "image/chunqiu/terrain_shade_half.jpg",
  NEUTRAL_WHOLE_IMAGE_PATH      = "image/chunqiu/terrain_shade.jpg",
  NEUTRAL_WHOLE_IMAGE_HALF_PATH = "image/chunqiu/terrain_shade_half.jpg",

  -- 地形明暗（与 province_id 同源，海岸线严格对齐）
  TERRAIN_SHADE_PATH = "image/chunqiu/terrain_shade.jpg",
  TERRAIN_STRENGTH = 0.45,
  TERRAIN_FLOOR = 0.35,
  -- 地形色混入国家色的比例（2026-11-07 用户："保留地形"）：
  --   0 = 国家色纯色块；0.28 让戈壁偏黄、雪山偏白、草原偏绿，主权仍可辨。
  TERRAIN_TINT = 0.28,

  PROVINCE_FILES = { "data.mappacks.chunqiu.Provinces_%d" },
  INITIAL_ZOOM = 0.22,
  MIN_ZOOM = 0.06,
  -- 最大缩放：2026-11-07 从 4 提到 10（用户："放大被限制了没法放很大"）
  MAX_ZOOM = 10,
  LUT_W = 4096,

  -- 投影：等距圆柱
  --   经度 95..130 → x 0..5600
  --   纬度 46..20  → y 0..4160
  --   ⚠️ 2026-11-09：系数必须与 MAP_W/MAP_H 一致（位图翻倍后这里也要翻倍），
  --      否则经纬度标注、首都定位、省份中心全部错位一半。
  project = function(lon, lat)
    local x = (lon - 95.0) / 35.0 * 5600.0
    local y = (46.0 - lat) / 26.0 * 4160.0
    return x, y
  end,
}
