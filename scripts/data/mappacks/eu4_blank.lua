-- ============================================================
-- 地图包：**旧大陆**（id 仍是 eu4）（由 gen_eu4_map.py 生成，勿手改）
-- 数据源：data/eu4/eu4_provinces.svg（MapChart EU4，3360 省裁剪后 2457 省）
-- 投影：等距圆柱 lon∈[-180,180] → x∈[0,1200] 裁剪后映射画布
--       lat∈[78.54,-42.03] → y∈[0,480]（MapChart EU4 纬度标定）
--
-- 🏷 名字（2026-09-15 用户拍板）：显示名改成「**旧大陆**」，将来那张全球图叫「**新世界**」。
--    ⚠️ **id 不动**（还是 "eu4"）—— 铁律：显示名随便改，id 永不变
--      （存档里的 mapPack、游玩集里的 map 记的都是 id，改名字不影响任何已有存档）
-- ============================================================
return {
  id = "eu4_blank",
  name = "旧大陆（空白）",
  desc = "欧亚非三个大陆的地图（2457 省），完全空白，没有任何势力",
  MAP_W = 5640,
  MAP_H = 3840,
  BITMAP_W = 5640,
  BITMAP_H = 3840,
  BITMAP_SCALE = 1.0,
  BITMAP_PATH = "image/eu4/map_political.png",
  PROVINCE_ID_PATH = "image/eu4/province_id.png",
  PROVINCE_LUT_PATH = "image/eu4/province_lut.png",
  TILE_PATH_PATTERN = "image/eu4/tiles/map_%d_%d.png",
  TILE_PX = 1024,

  -- 整图底图（2026-09-12 起主线）：地图画面直接铺一张完整成品图，不再分块瓦片。
  -- 半分辨率版给低倍率（全图视角）用：显存 1/4、缩小采样更少摩尔纹；
  -- 放大到 ≥1.0 才切全分辨率。两图内容一致，只是尺寸不同。
  -- （由 work_tmp/make_whole_images.py 拼接/缩放生成）
  WHOLE_IMAGE_PATH      = "image/eu4/map_political.png",
  WHOLE_IMAGE_HALF_PATH = "image/eu4/map_political_half.png",
  -- 编辑器"无主底图"（省份全部按无主色渲染，方便涂抹分封）
  -- ⚠️ 2026-11-11：这两张图原先随"地形底图移出主工程"被删，配置没清 → 报资源缺失。
  --   当时我注释掉配置让它回退 `neutral_tiles` 瓦片，**结果引出更严重的问题**：
  --   编辑器走的是**旧矢量渲染路径**（`MapRenderer.create(editorGS)` 没传
  --   shaderRenderer），该路径会"先铺位图底图、再叠逐省矢量色"。
  --   底图换成瓦片后，两者叠加出来是淡彩大色块，且缩放时观感突变
  --   （用户："远处看是第一张，近处看是第二张"）。
  --
  --   正解：用 gen_neutral_tiles.py 重新生成整图（脚本本来就会顺带出整图）。
  --   ⚠️ 千万不要自己拼 neutral_tiles —— 每张瓦片是 1024 + **4px 出血** = 1032，
  --      按 1032 硬拼会得到 6192×4128（比 MAP_W/H 大 10%），
  --      底图和省界整体错位，海色会盖到陆地上（2026-11-11 踩过，截图是一堆蓝色省）。
  --   正确尺寸：5640×3840，与 MAP_W/MAP_H 严格一致。
  --   重新生成：python3 gen_neutral_tiles.py
  NEUTRAL_WHOLE_IMAGE_PATH      = "image/eu4/map_neutral.png",
  NEUTRAL_WHOLE_IMAGE_HALF_PATH = "image/eu4/map_neutral_half.png",
  PROVINCE_FILES = { "data.mappacks.eu4.Provinces_%d" },
  -- 🔴 2026-11-15（用户："旧大陆空白是所有的地图都空白，而不是只有这一块"）：
  --   这个包和 eu4 共用同一份省份静态数据，那份数据里 2259/2457 个省标着
  --   isWasteland=true（西伯利亚/撒哈拉等不可开发荒地）。
  --   但「空白地图」的语义是**整张图都能占领**，不是"大部分不能碰"。
  --   置 true 后：isWasteland 一律按 false 处理（取色/势力键/玩法全部生效），
  --   整张图统一显示为"无主可占领"的灰白。
  IGNORE_WASTELAND = true,
  -- 地形明暗（2026-10-27）：把真实地形起伏乘到国家色上（P 社式）。
  --   ⚠️ 这张图**不带省界**，省界仍由 shader 用 province_id.png 现算。
  --   强度 0 = 关闭（回到纯色块）；建议 0.35~0.55，太高会压住国家色。
  -- 地形明暗图：2026-11-21 起「真实地形底图」已删除，本字段暂时无人提供，
  --   保持注释即可（没有地形图时 shader 走中性底色）。
  -- TERRAIN_SHADE_PATH = "image/eu4/terrain_shade.jpg",
  TERRAIN_STRENGTH = 0.45,
  TERRAIN_FLOOR = 0.62,
  INITIAL_ZOOM = 0.160,  -- 全图视角（按 900px 视口宽估）
  MIN_ZOOM = 0.05,
  -- 最大缩放 2026-09-13 由 16 降到 4（F0 症状③）：
  -- 底图是 5640×3840 位图、与逻辑坐标 1:1，倍率 N 就等于把位图放大 N 倍。
  -- 16 倍时一个地图像素铺满 16 个屏幕像素 → 省界糊成一片（用户反馈"放大发虚"）。
  -- 4 倍是"看得清省界 / 又能贴近看局部"的平衡点（P 社也不给无限放大）。
  MAX_ZOOM = 4,
  LUT_W = 4096,
  -- 投影：lon/lat → 逻辑像素（等距圆柱，纬度 78.54°N..-42.03°S 标定）
  project = function(lon, lat)
    local x = ((lon + 180.0) / 360.0 * 1200.0 - 495) * 8
    local y = (78.54 - lat) * 3.981 * 8
    return x, y
  end,
}
