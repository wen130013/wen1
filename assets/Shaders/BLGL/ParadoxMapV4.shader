// ParadoxMapV4.shader — P 社式 GPU 逐像素地图着色（屏幕色精确版，2026-09-12）
//
// 管线：省 ID 位图(NEAREST) → 解码省 ID → 查 LUT(省ID→显示色)
//        → 4 邻比较「势力键」画边界（同势力同键不画；无主省每省唯一键必画）
//        → 海陆交界画海岸线 → hover / 选中高亮 → 整国高亮
//
// V4 修复（对齐 2026-09-12 实测引擎行为）：
//   1. 省 ID 解码修正：位图字节 (R=0, G=id>>8, B=id&0xFF) 采样后是 0-1 归一化浮点，
//      正确解码 = G*255*256 + B*255（V3 写成 G*256+B，id 被压到 0..17，全图米色）
//   2. 输出色彩补偿：引擎最终输出现为「ACES 色调映射 + sRGB 编码」，且
//      Zone.tonemapMode / renderer HDR 开关均无法关闭（实测 4 组对照）。
//      故本 shader 末尾做逆变换：ALBEDO = aces_inverse(srgb_to_linear(显示色))，
//      屏幕显示色 == LUT 里的 sRGB 值 == UI(NanoVG) 直显色（误差 ±1/255；
//      显示上限 231 —— ACES 高光压缩所致，纯白不可达）。
//      ⚠️ 若将来引擎关闭了 tonemap，需同步去掉这段逆变换，否则会过亮。
//   3. LUT 一律 NEAREST 采样、不加 source_color（解码由本 shader 显式做）。
//
// 数据约定：位图像素 RGB = (R=0, G=id>>8, B=id&0xFF)；id=0 为海洋
//           province_lut 索引 = 省 ID（0=海洋色），存「显示色」(sRGB)
//           faction_lut  索引 = 省 ID（0=海洋），RGB 编码势力键（0-65535）
//             有主省 = faction_id；无主省 = 256 + id（唯一，不与势力键冲突）
shader_type spatial;
render_mode shading_model_unlit, cull_disabled, depth_draw_never;

uniform sampler2D province_map;
uniform sampler2D province_lut;
uniform sampler2D faction_lut;
// ── 地形底图（2026-10-27 新增）──
// 把真实地形的明暗乘到省色上，得到「国家色 + 地形起伏」的 P 社式效果。
// ⚠️ terrain_strength = 0 时**完全不生效**（col 原样输出），保证默认行为与旧版一致。
//    要开就把 Lua 侧 MapShaderRenderer:setTerrainStrength(0..1) 调上去。
// 说明：地形图是 2:1 等距圆柱、与 province_map 同尺寸，可直接用同一个 mUV 采样。
uniform sampler2D terrain_map;
uniform float terrain_strength : hint_range(0.0, 1.0, 0.01) = 0.0;

// ── 高程法线光照（2026-11-03 新增，性能测试用）──
// 与 terrain_map 的区别：terrain_map 是烘焙好的明暗图（一张 RGB），
// elevation_map 存的是**海拔数值**，由 shader 现算法线 → 运行时改高程就能变地形。
// ⚠️ elevation_mode = 0 时完全不采样、不计算，行为与旧版逐位一致。
uniform sampler2D elevation_map;
uniform float elevation_mode : hint_range(0.0, 1.0, 1.0) = 0.0;
// 高程纹理的归一化：shade = clamp((elev - elev_min) / (elev_max - elev_min), 0, 1)
uniform float elev_min = -500.0;
uniform float elev_max = 9000.0;
// 法线强度：越大起伏越明显（对应离线脚本的 EX 参数）
uniform float elev_exaggerate = 260.0;
// 光照方向（单位向量，西北 45°）
uniform vec3 elev_light_dir = vec3(-0.6, -0.6, 0.53);

// ── 无主省份显示地形底图（2026-11-03）──
//   terrain_base = 0 → 无主省份用 LUT 米黄（旧行为）
//   terrain_base = 1 → 无主省份不填色，直接用 terrain_map 的地形色
//   "无主" 判定：faction_lut 的势力键 = 256 + pid（见 Lua 侧约定）
uniform float terrain_base : hint_range(0.0, 1.0, 1.0) = 0.0;
// 无省陆地是否直接显示地形图（2026-12-05）：
//   1 = 运行时「生成地图」生成的地形版（没有省份时也能看到山脉/河谷/群系颜色）
//   0 = 内置地图包 / 区块大陆 —— 无省陆地涂荒地米色（旧行为）
uniform float terrain_land_show : hint_range(0.0, 1.0, 1.0) = 0.0;
// 纯地形模式（2026-11-04）：整张图直接画 terrain_map，不叠省份色/边界/海岸线。
//   1 = 纯地形（连海洋也用图里的颜色）；0 = 正常政治地图。
uniform float terrain_pure : hint_range(0.0, 1.0, 1.0) = 0.0;
// 地形最暗处保留多少亮度：越小越"重"、越像浮雕；太大就看不出起伏。
uniform float terrain_floor : hint_range(0.0, 1.0, 0.01) = 0.62;
// 地形色混入国家色的比例（2026-11-07 用户："保留地形"）：
//   0 = 只压明暗（旧行为，国家色是纯色块）；1 = 地形色完全盖住国家色。
//   0.22 左右能让戈壁偏黄、雪山偏白、草原偏绿，同时国家色仍是主色。
uniform float terrain_tint : hint_range(0.0, 1.0, 0.01) = 0.0;
// 海面是否也压地形（1 = 海也压；0 = 海保持 LUT 纯色，海面干净）
uniform float terrain_on_sea : hint_range(0.0, 1.0, 0.01) = 0.0;
uniform float lut_width : hint_range(2.0, 65536.0, 1.0) = 4096.0;
uniform vec2 map_texel = vec2(0.000244140625, 0.0003841728774);   // 1/位图宽, 1/位图高
// 边界线宽（texel；采样偏移 = border_width 个 texel，屏幕上线宽 = 2*border_width*zoom px
//  → Lua 传 0.6/zoom 即「屏幕上恒定约 1.2px 细线」，拉远拉近一样清楚）
uniform float border_width : hint_range(0.05, 16.0, 0.05) = 1.0;
// 2026-11-13: 政治边界与省界使用**完全相同**的颜色/不透明度。
//   用户诉求："所有边界都统一成细线"——几何宽度已一致，
//   颜色也必须一致，否则纯黑在浅色底图上看起来比灰色粗得多。
uniform vec3 border_color = vec3(0.22, 0.20, 0.18);
uniform float border_mix : hint_range(0.0, 1.0, 0.05) = 0.72;
uniform vec3 coast_color = vec3(0.42, 0.53, 0.66);                // 海岸线（显示色）
uniform float coast_mix : hint_range(0.0, 1.0, 0.05) = 0.45;
// ⚠️ 用 float 而非 int：实测 Variant(int) 无法绑定到 int uniform（会保持 0），
//    导致 hover/选中高亮误作用到 id=0 的海洋上（整片海被染成黄褐色）
uniform float hover_id = -1.0;
uniform vec4 hover_tint : source_color = vec4(1.0, 1.0, 0.78, 0.30);
uniform float selected_id = -1.0;
uniform vec4 selected_tint = vec4(1.0, 0.92, 0.45, 0.42);  // 金光（2026-10-21 用户："最好是金光"）
uniform float selected_faction = -1.0;  // 整国高亮：势力键等于此值的省统一染亮
// 选中描边宽度倍数（2026-10-21 用户："描边太细了，加粗一点" → "3倍太粗，调回2倍"）。
//   独立于 border_width（国界）—— 国界保持细线，选中轮廓更粗才醒目。
uniform float selected_border_scale = 2.0;

// ⚠️ 临时诊断（2026-10-21）：1 = 跳过 ACES 补偿。验证完删。
uniform float diag_raw = 0.0;
// ACES 补偿后的额外提亮（1.0 = 不加）。实测全补偿后仍偏暗 ~18% → 用 boost 补足。
uniform float color_boost : hint_range(1.0, 1.6, 0.01) = 1.22;

// 省界开关（2026-11-13）：默认 1 = 所有模式都画省界。
//   Lua 侧 MapRenderer 也会显式下发 true，这里只是保证首帧就有正确默认值。
uniform float province_border = 1.0;
uniform vec3 province_border_color = vec3(0.22, 0.20, 0.18);      // 省界（2026-11-13：向国界靠拢，统一细线观感）
uniform float province_border_mix : hint_range(0.0, 1.0, 0.05) = 0.72;

// 被占领斜纹（2026-10-21）：地面已换占领方色（LUT 侧），这里叠 EU4 式"被占未割让"符号。
//   occ_screen_px = zoom × 位图/世界比 → 把位图 texel 换算成屏幕像素，
//   让条纹宽度在屏幕上恒定（放大不变成大色块、缩小不糊成一片）。
uniform float occ_screen_px = 1.0;
// 一个屏幕物理像素覆盖多少个 map texel（由 Lua 按 zoom/位图尺寸算好下发）。
//   用于色块边缘的抗锯齿：NEAREST 取 id 时，屏幕 1 像素内其实跨了好几个 texel，
//   只取一个 → 边缘成块跳变（手机上的"方块台阶"）。按这个值扩采样距离才能平滑。
uniform float texel_per_px = 1.0;
uniform vec3  occ_stripe_color = vec3(0.10, 0.09, 0.08);          // 近黑（显示色空间）
uniform float occ_stripe_alpha : hint_range(0.0, 1.0, 0.01) = 0.42;
// 条纹周期（位图 texel）与"每省独立"开关 —— 由 Lua 设置页下发
uniform float occ_stripe_period : hint_range(6.0, 200.0, 1.0) = 14.0;
uniform float occ_stripe_per_province : hint_range(0.0, 1.0, 1.0) = 0.0;
// 暗带占一个周期的比例（2026-10-25）：0.58 时暗带比亮带还宽 → 看上去是"大色块"，
//   用户反馈"还是粗的"。改成 0.3 左右才是"细斜线"的观感。
uniform float occ_stripe_duty : hint_range(0.05, 0.9, 0.01) = 0.30;

// ── 色彩变换：抵消引擎的 ACES + sRGB 输出编码 ──
vec3 srgb_to_linear(vec3 c) {
    vec3 lo = c / 12.92;
    vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
    return mix(lo, hi, step(vec3(0.04045), c));
}

// Narkowicz ACES 拟合的解析反函数
vec3 aces_inverse(vec3 y) {
    vec3 A = vec3(2.51) - y * 2.43;
    vec3 B = vec3(0.03) - y * 0.59;
    vec3 C = -y * 0.14;
    vec3 disc = sqrt(max(B * B - 4.0 * A * C, vec3(0.0)));
    return clamp((-B + disc) / (2.0 * A), vec3(0.0), vec3(1.0));
}

// 解码省 ID：G 通道 = id>>8，B 通道 = id&0xFF（字节值还原）
float decode_id(vec4 px) {
    return floor(px.g * 255.0 + 0.5) * 256.0 + floor(px.b * 255.0 + 0.5);
}

// 解码势力键：R = k>>8, G = k&0xFF
float decode_key(vec4 px) {
    return floor(px.r * 255.0 + 0.5) * 256.0 + floor(px.g * 255.0 + 0.5);
}

// 解码「被占领」标记（faction_lut 的 B 通道，0/1）
float decode_occ(vec4 px) {
    return step(0.5, px.b);
}

// 被占斜纹：45° 斜条，**图案钉在地图上**（随地图缩放，不随屏幕变）。
//   ⚠️ 2026-10-25 修（用户："条纹钉在地图上"，拉远拉近条纹数量在变 → 眼花）：
//      原来乘 occ_screen_px 把周期固定成 12 屏幕像素 —— 缩放时省变小而条纹间距不变，
//      一个省里塞进的条纹数量随之变化，密度忽密忽疏。
//      现在直接用**位图 texel 坐标**取模：条纹钉在地图上，
//      缩放时与地图一起缩放，省内条纹数量恒定（EU4 的做法）。
//
//   参数（都由 Lua 侧下发，可在设置里改）：
//     occ_stripe_period : 条纹周期（位图 texel）。越大条纹越宽越疏。
//     occ_stripe_per_province : 1 = **每个省各画一套**（条纹对齐到省包围盒左上角，
//                            省与省之间不连续）；0 = 全图连续（EU4/HOI4 的做法）。
//
//   ⚠️ 不要再改回"乘 occ_screen_px"——那会让密度随缩放变，就是这个 bug 的成因。
//   返回 0..1 的覆盖率（调用方乘 alpha）：细线在缩小到 1px 以下时按覆盖率
//   平滑淡出，否则会出现摩尔纹/闪烁。
float occ_stripe(vec2 mUV, float pid) {
    // 位图 texel 坐标（全图连续时的基准）
    vec2 p = mUV * vec2(1.0 / map_texel.x, 1.0 / map_texel.y);
    if (occ_stripe_per_province > 0.5) {
        // 按省：给每个省一个**由 id 决定的固定相位偏移**。
        // 这样相邻省的条纹不会接成一条直线（各自"断开"），但同一省在任何缩放下
        // 偏移恒定 → 不会闪、不会游动。
        // 纯视觉偏移，不改 geo 数据、不依赖包围盒。
        p += vec2(mod(pid * 137.0, occ_stripe_period),
                  mod(pid * 211.0, occ_stripe_period));
    }
    float d = p.x + p.y;                                        // 45° 斜向，地图空间
    // 抗锯齿带宽（以 **相位** 为单位，0..1 = 一个周期）：
    //   1 屏幕像素 = 1/occ_screen_px 个 texel；d = x+y 沿 45° 梯度，1 texel 走 √2。
    //   ⚠️ 方向别写反：放大时 occ_screen_px 大 → aa 小（锐利）；
    //      缩小时 aa 大（模糊过渡）。写反了会让放大糊成一片。
    float aa = clamp(1.41421356 / max(occ_screen_px * occ_stripe_period, 1e-4), 1e-4, 0.5);
    float phase = fract(d / occ_stripe_period);
    // 暗带 [0, duty)，两端各用 aa 做软边
    float s = smoothstep(0.0, aa, phase) * (1.0 - smoothstep(occ_stripe_duty - aa,
                                                             occ_stripe_duty + aa, phase));
    // 条纹细到亚像素时，整块的平均覆盖率就是 duty —— 用它替代抖动的细线
    float cover = clamp(occ_stripe_duty / max(2.0 * aa, 1e-4), 0.0, 1.0);
    return mix(occ_stripe_duty, s, cover);
}

// 边界单点采样：相对中心偏移 o 处是否属于"别的省/势力"。
//   返回 (势力边界命中, 海岸命中)，各 0/1。
//   cLandNP = 中心像素是否是「无省份的陆地」（省 ID 位图 R 通道，2026-11-07）
vec2 border_tap(vec2 mUV, float pid, float key, vec2 o, float cLandNP) {
    vec4 npx = texture(province_map, mUV + o);
    float nid = decode_id(npx);
    float nLandNP = step(0.5, npx.r);          // 邻居是否也是无省陆地

    // 海陆判定：R 通道标记的陆地 pid 恒为 0，必须优先识别，否则被当成海
    float cSea = (cLandNP > 0.5) ? 0.0 : step(pid, 0.5);
    float nSea = (nLandNP > 0.5) ? 0.0 : step(nid, 0.5);

    // ── 外围无省陆地（青藏、西域、蒙古…）──
    //   ⚠️ 2026-11-07：这些地方没有省份归属，绝不能画省界/国界，
    //      否则整片高原会被切成碎块（用户："没有颜色的地方…不应该有这么多黑线"）。
    //   但「省 ↔ 外围陆地」的接缝要保留一条国界线 —— 那是领土边缘。
    if (cLandNP > 0.5 && nLandNP > 0.5) return vec2(0.0);  // 外围内部：什么都不画

    if (cSea > 0.5 && nSea > 0.5) return vec2(0.0);        // 海对海：无边界
    if (cSea > 0.5 || nSea > 0.5) return vec2(0.0, 1.0);   // 海陆交界（含外围海岸）

    if (cLandNP > 0.5 || nLandNP > 0.5) return vec2(1.0, 0.0);  // 省 ↔ 外围：领土边缘

    if (abs(nid - pid) < 0.5) return vec2(0.0);          // 同省
    float nk = decode_key(texture(faction_lut, vec2((nid + 0.5) / lut_width, 0.5)));
    if (abs(nk - key) >= 0.5) return vec2(1.0, 0.0);     // 异势力
    return vec2(0.0);                                    // 同势力异省（不画国界）
}

void fragment() {
    // ⚠️ 2026-10-27 纹素中心对齐（用户："边界有的地方双层有的地方没有，几乎都有重影"）：
    //   province_map 是 NEAREST 采样，UV=0 落在**第 0 个纹素的左边缘**。
    //   当采样点正好压在两个纹素的交界上时，"取左边还是右边"是**未定义行为**，
    //   不同 GPU/驱动给不同结果 → 边界判定在相邻像素间乱跳 →
    //   表现就是断线、空洞、宽度忽宽忽窄、看起来有重影。
    //
    //   电脑上 1 屏幕像素 ≈ 1 位图纹素，采样点碰巧落在中心附近，所以看不出问题；
    //   手机上缩放比不同（DPR 2.03 + 视口比例），采样点大量落在纹素边界上 → 全暴露。
    //
    //   标准修法（图形学通用）：把 UV 偏移半个纹素，保证永远采到**纹素中心**。
    //   参考：pixel-perfect / texel-center sampling 的常规做法。
    vec2 halfTexel = map_texel * 0.5;
    vec2 mUV = UV + halfTexel;

    // ── 当前省：ID / 显示色 / 势力键 ──
    vec4 idpx = texture(province_map, mUV);
    float pid = decode_id(idpx);
    // ⚠️ province_lut 现在是 **2 行**（2026-10-26）：
    //   y=0.25 → 原主色（地面）  y=0.75 → 占领方色（条纹）
    //   写 0.5 会落在两行交界处（NEAREST 取到哪行不确定）→ 必须用 0.25。
    vec3 col = texture(province_lut, vec2((pid + 0.5) / lut_width, 0.25)).rgb;
    float key = decode_key(texture(faction_lut, vec2((pid + 0.5) / lut_width, 0.5)));

    // ── 地形底图作为陆地（2026-11-04 用户决定）──
    //   terrain_base = 1 时：**所有陆地**直接显示 terrain_map，不再用省份色/荒地色。
    //   海洋仍由 LUT 的海色控制（pid < 0.5 时不进这个分支）。
    //   ⚠️ 不再做任何键值判断 —— faction_lut 是运行时纹理会被块压缩，
    //      65535 解码成 65278 导致判定失败（2026-11-04 踩过）。
    float terrain_pixel = 0.0;
    // 🔴 2026-11-24（B 方案）：矢量填色层已撤销，本 shader 是地图的**唯一**渲染者
    //   （逐像素查 LUT 上色）。原来 terrian_pure=2 的"中性底色"分支只为矢量填充服务，
    //   已删除；terrain_pure 只保留 0=政治地图 / 1=纯地形 两种语义。
    float flat_land = 0.0;
    if (terrain_pure > 0.5) {
        // 纯地形：整张图（含海）都用 terrain_map
        col = texture(terrain_map, mUV).rgb;
        terrain_pixel = 1.0;
    } else if (terrain_base > 0.5 && pid >= 0.5) {
        col = texture(terrain_map, mUV).rgb;
        terrain_pixel = 1.0;
    }

    // ── 无省份的陆地：直接画地形（2026-11-07）──
    //   用户给的参考图：外围（青藏、西域、蒙古、朝鲜、日本）有完整地形，
    //   但**没有省份分化** —— 「并不是把他们给切割掉，而是无法放大」。
    //   做法：省 ID 位图的 **R 通道**存陆地掩膜（R=255 → 陆地但无省，见 gen_chunqiu_map.py）。
    //     R 原本恒为 0（decode_id 只用 G/B），正好空着，不占额外纹理。
    //   ⚠️ 必须在边界检测**之前**设置，让这些像素走 isLandNoProv 分支跳过省界/国界。
    float land_no_prov = step(0.5, idpx.r);
    if (land_no_prov > 0.5 && terrain_pure < 0.5) {
        // ⚠️ 2026-11-09 用户："这两个颜色感觉和它们不太一样，这是之前存留的吧"。
        //   原来是 `col = texture(terrain_map, mUV).rgb` —— 画真实地形色，
        //   于是海里的无省碎岛呈灰蓝色，与省份/荒地色系格格不入。
        //   2D 路线对这些区域用的是**荒地米色**（MapRenderer 的 WASTELAND_*），
        //   这里改成同色，两条路线观感一致。
        //
        // 2026-12-05（用户："生成地图后直接显示地形颜色，不要覆盖米黄；
        //   区块大陆生成的保持米黄"）：加 terrain_land_show 开关。
        //   · 运行时「生成地图」（有地形图、非区块）→ 1：无省陆地直接采样地形图
        //   · 磁盘地图包 / 区块大陆 → 0：仍是荒地米色（旧行为不变）
        if (terrain_land_show > 0.5) {
            col = texture(terrain_map, mUV).rgb;
        } else {
            col = vec3(210.0, 196.0, 158.0) / 255.0;
        }
        terrain_pixel = 1.0;
    }

    // ── 地形起伏乘到省色上（2026-10-27）──
    //   做法：取地形灰度，映射到 [terrain_floor, 1.0] 的乘数，再按 terrain_strength 混合。
    //   · 不改变色相（纯乘，国家色仍然是原来的颜色，只是明暗跟着地形走）
    //   · terrain_strength = 0 时 mix 返回 1.0 → col 不变（默认行为与旧版完全一致）
    //   · 海面默认不压（terrain_on_sea = 0），免得海面出现陆地的阴影
    if (terrain_strength > 0.001) {
        vec3 terr = texture(terrain_map, mUV).rgb;
        // 感知亮度（Rec.601 权重），比均值更贴合人眼对明暗的感受
        float shade = dot(terr, vec3(0.299, 0.587, 0.114));
        // ⚠️ 不要把这个变量叫 mul —— 引擎的 shader 预处理里有 mul() 宏（矩阵乘），
        //    宏先于变量展开，写 `float mul = ...` 会报 "Macro "mul" needs arguments"
        //    让整个 shader 编译失败（2026-10-27 踩过）。
        float shadeMul = mix(terrain_floor, 1.0, shade);
        // pid == 0 → 海洋或无省陆地；terrain_pixel → 已经直接用 terrain_map，
        // 它自带烘焙好的明暗，再乘一次会双重打光。
        float isSea = max(step(pid, 0.5), terrain_pixel * (1.0 - flat_land));
        // 🔴 2026-11-23：低倍率 LOD 下 shader 要自己按 LUT 画省份色（terrain_pure=0 且
        //   terrain_base=0）。这时国家色是**主视角信息**，不能被地形明暗/色相压掉 ——
        //   否则整张图看起来就是一张地形图（用户："势力颜色全没了，变成土黄"）。
        //   地形只保留很轻的明暗，tint 完全关掉。
        float politicalFill = (terrain_pure < 0.5 && terrain_base < 0.5) ? 1.0 : 0.0;
        // ⚠️ 2026-11-24（B 方案）：politicalFill 现在永远是 1.0（没有矢量填色了），
        //   保留这个变量只为让下面的地形强度逻辑保持可读。
        //   地形起伏照常乘到省份色上 —— 这是"政治地图也有地形感"的来源。
        float strengthEff = terrain_strength;
        float tintEff = terrain_tint;
        float k = strengthEff * mix(1.0, 1.0 - isSea, 1.0 - terrain_on_sea);
        // ⚠️ 2026-11-07（用户："保留地形"）：原来只把亮度乘到国家色上，
        //    国家色仍然是**平的色块**，山脉起伏只有明暗、看不出地貌（草地/戈壁/雪山）。
        //    现在分两步：
        //      ① 亮度（shadeMul）照旧 —— 保证山脊阴影，国家色不跑偏
        //      ② 再按 terrain_tint 把地形色**淡淡混进来** —— 让戈壁偏黄、草原偏绿、
        //         雪线偏白，但国家色仍是主色（混合比例上限 0.35，主权一眼可辨）
        col *= mix(1.0, shadeMul, k);
        // ⚠️ 2026-11-07 修：原来把地形色整个混进来，国家色被冲成灰绿 ——
        //    参考图的国家色是**饱和的**，地形只在明暗上体现。
        //    改成：地形只提供**色相偏移**（很小）+ 明暗，国家色保持主色。
        //    做法：取地形色的**归一化色相方向**（除以自身灰度，得到纯色倾向），
        //    再按 terrain_tint 很小地乘到国家色上 —— 戈壁微黄、草原微绿，
        //    但饱和度不下降（单纯 mix 会把饱和色拉向灰）。
        //   ⚠️ 系数再降到 0.30：实测 0.55 时楚的紫红(170,80,100)被拉成(94,117,75)橄榄绿，
        //      国家色完全失真。0.30 只能带来可辨的色相偏移（戈壁微黄/草原微绿），
        //      不会改变主色。
        vec3 terrNorm = terr / max(dot(terr, vec3(0.299, 0.587, 0.114)), 0.05);
        vec3 tinted = col * mix(vec3(1.0), terrNorm, tintEff * 0.30);
        col = mix(col, tinted, step(0.001, tintEff));
    }

    // ── 高程法线光照（2026-11-03 性能测试）──
    //   elevation_mode = 0 时整段跳过（GPU 不会有额外开销）
    //   开启后：采样 5 次高程（中心 + 上下左右），算法线 → 点积光照
    //   ⚠️ 这是性能测试：正式 5 次采样 vs 现有 terrain_map 的 1 次
    //   ⚠️ 纯地形模式（terrain_pixel）必须跳过：terrain_map 离线已烘焙过光照，
    //      再叠一次会双重打光；且高程图在北极含海冰厚度，会在本该是纯色的海面
    //      上压出一层灰色碎纹（2026-11-04 用户截图里的"上方那一带"）。
    if (elevation_mode > 0.5 && terrain_pixel < 0.5) {
        float eC = texture(elevation_map, mUV).r;
        float eL = texture(elevation_map, mUV - vec2(map_texel.x, 0.0)).r;
        float eR = texture(elevation_map, mUV + vec2(map_texel.x, 0.0)).r;
        float eU = texture(elevation_map, mUV - vec2(0.0, map_texel.y)).r;
        float eD = texture(elevation_map, mUV + vec2(0.0, map_texel.y)).r;

        // 归一化后的高程差 → 法线 XY 分量（Z 固定 1）
        float inv = 1.0 / max(elev_max - elev_min, 1.0);
        float gx = (eR - eL) * inv * elev_exaggerate;
        float gy = (eD - eU) * inv * elev_exaggerate;
        vec3 n = normalize(vec3(-gx, -gy, 1.0));

        vec3 L = normalize(elev_light_dir);
        float diff = clamp(dot(n, L), 0.0, 1.0);

        // 与离线脚本一致：0.42 + 0.95*diff，再按均值 0.85 归一（避免整体压暗）
        float sh = (0.42 + 0.95 * diff) / 0.85;
        float isSea2 = step(pid, 0.5);
        col *= mix(sh, 1.0, isSea2);   // 海面不加光照
    }

    // ── 边界检测：屏幕空间自适应（2026-12-02 重写）──
    //
    // 用户的两个要求：
    //   ① 不要闪烁（缩放时线不能时有时无）② 不要模糊，只要一条硬边
    //
    // 旧实现（环采样 + 手算半径）的根因：
    //   半径按 **texel** 定义，但 texel 相对屏幕的大小随地图分辨率剧烈变化 ——
    //   区块大陆 1 texel = 8 地图像素（半径足够，稳定）；春秋 1 texel = 1 像素
    //   （半径不足半个屏幕像素，判定在临界值反复翻转 = 闪）。
    //   而且为了"不消失"把下限钉在 0.5 texel，在块网格上被放大成几十个屏幕像素
    //   = 那一大片半透明蓝色模糊带。
    //
    // 新实现用 GPU 自带的屏幕空间导数 fwidth()：
    //   fwidth(uv) 直接告诉你「1 个屏幕像素跨多少 UV」，与地图分辨率、缩放全部无关。
    //   → 线宽恒为 1 屏幕像素，既不会闪也不会糊。
    //   → 不再需要 Lua 下发 texel_per_px / map_texel 那套手算比例。
    vec2 cov = vec2(0.0);
    {
        // 🔴 2026-12-03：**不用 fwidth**。实测该后端返回的值是理论值的 221 倍
        //   （3x 缩放时 fwidth.x = 0.048，理论应为 0.000217）—— 量纲错误，
        //   半径会跨过几十个省，判定永远命中。
        //   改用 Lua 下发的 texel_per_px（1 屏幕像素 = 多少 texel），纯算术，可信。
        //   1 屏幕像素半径 = texel_per_px 个 texel。
        // 🔴 2026-12-04（用户："靠近有势力的地方只有横线亮、竖线没有，缩放像随机刷新"）：
        //   根因：半径按"半个屏幕像素"算，放大时远小于 1 texel
        //   （春秋放大 6 倍 → 0.083 texel），NEAREST 采样**跨不过格子**，
        //   取到谁取决于浮点舍入 → 横竖不一致、缩放时随机变化。
        //   修法：**判定半径下限 1 个完整 texel**（永远跨格 → 判定绝对确定）。
        //   代价：放大时线会跟着 texel 变粗。这是"稳定"必须付的代价。
        vec2 r = map_texel * max(max(texel_per_px, 0.001) * 0.5, 1.0);
        float d = 0.7071;
        cov += border_tap(mUV, pid, key, vec2( r.x, 0.0), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2(-r.x, 0.0), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2(0.0,  r.y), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2(0.0, -r.y), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2( r.x * d,  r.y * d), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2(-r.x * d,  r.y * d), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2( r.x * d, -r.y * d), land_no_prov);
        cov += border_tap(mUV, pid, key, vec2(-r.x * d, -r.y * d), land_no_prov);
        cov /= 8.0;
    }
    // 硬边阈值：只要有一个邻居不同就画满，不做渐变（用户："只要一个边儿"）。
    //   ⚠️ 用 step 而不是 smoothstep —— smoothstep 会产生半透明过渡带 = 模糊。
    //   这里 cov 已经是"8 个采样点里有多少个异类"，1/8 即命中。
    cov.x = step(0.001, cov.x);
    cov.y = step(0.001, cov.y);
    float et = (cov.y > 0.5) ? 2.0 : ((cov.x > 0.5) ? 1.0 : 0.0);

    // 边界/海岸上色：按锐化后的覆盖率淡入。海岸优先于国界。
    if (terrain_pure < 0.5) {
        // ── 色块边缘抗锯齿（2026-11-08）──
        //   ⚠️ 手机实测：领土边缘是 3~5 px 的硬方块台阶，不是糊。
        //      根因：色块颜色由 NEAREST 采样省 ID 得到；屏幕 1 像素实际覆盖
        //      texel_per_px 个 texel（实测桌面 5.33，手机更高），只取其中一个
        //      → 颜色成块跳变，边缘就是台阶。
        //   ⚠️ fwidth 在该后端不生效（加完后台阶宽度一点没变），已移除。
        //   ⚠️ 不能用 cov.x 做触发条件：cov.x 只在 border_width(1 texel) 范围内
        //      非零，而台阶有 5+ texel 宽 —— 台阶上大部分像素 cov.x=0，
        //      混合根本不执行（第一版就栽在这）。
        //   现在：用 texel_per_px*0.5 作为采样距离（跨半个屏幕像素），
        //      4 邻任一异省就按权重混入邻省色。非边界像素 4 个邻点同省，
        //      直接跳过 LUT 查询，只多 4 次 id 采样。
        {
            // ⚠️⚠️ 2026-11-09 关键修正（用户反复反馈"边界两层 / 电脑版也有问题"）：
            //
            //   位图的省界是**离散台阶**：放大时 1 个 texel 铺满好几个屏幕像素，
            //   所以台阶宽度 = 1 texel = (1/texel_per_px) 屏幕像素。
            //
            //   ❌ 原来用 `texel_per_px * 0.5` 当采样半径，还被 clamp 到下限 0.5：
            //      放大时 texel_per_px≈0.17 → 半径 0.5 texel，
            //      **连 1 个 texel 都跨不过去**，采样点永远落在同一个 texel 里，
            //      4 个邻点全和自己同省 → diff=0 → 混色从不执行。
            //      这就是 6 倍放大下海岸线仍是硬方块的真正原因。
            //
            //   ✅ 正确量级：要检测"我贴着另一个 texel"，采样半径必须 ≥ 1 texel。
            //      缩小时（texel_per_px>1）则按 texel_per_px 跨半个像素，避免糊成一片。
            //      即 `clamp(texel_per_px, 1.0, 3.0)` —— 下限**必须 ≥1 texel**，
            //      否则放大的台阶永远检测不到。
            // 🔴 2026-12-03：改用 texel_per_px（fwidth 在本后端量纲错误）
            vec2 sr = map_texel * max(texel_per_px, 0.001) * 0.5;
            float pidL = decode_id(texture(province_map, mUV - vec2(sr.x, 0.0)));
            float pidR = decode_id(texture(province_map, mUV + vec2(sr.x, 0.0)));
            float pidU = decode_id(texture(province_map, mUV - vec2(0.0, sr.y)));
            float pidD = decode_id(texture(province_map, mUV + vec2(0.0, sr.y)));
            // 对角 4 点（2026-11-09）：只取 4 正邻的话，斜向台阶检测不到 → 仍有锯齿。
            float dg = 0.7071;
            float pidTL = decode_id(texture(province_map, mUV - vec2(sr.x * dg, sr.y * dg)));
            float pidTR = decode_id(texture(province_map, mUV + vec2(sr.x * dg, -sr.y * dg)));
            float pidBL = decode_id(texture(province_map, mUV + vec2(-sr.x * dg, sr.y * dg)));
            float pidBR = decode_id(texture(province_map, mUV + vec2(sr.x * dg, sr.y * dg)));
            float diff = 0.0;
            if (abs(pidL - pid) >= 0.5) diff += 1.0;
            if (abs(pidR - pid) >= 0.5) diff += 1.0;
            if (abs(pidU - pid) >= 0.5) diff += 1.0;
            if (abs(pidD - pid) >= 0.5) diff += 1.0;
            if (abs(pidTL - pid) >= 0.5) diff += 1.0;
            if (abs(pidTR - pid) >= 0.5) diff += 1.0;
            if (abs(pidBL - pid) >= 0.5) diff += 1.0;
            if (abs(pidBR - pid) >= 0.5) diff += 1.0;
            //   ⚠️ 只在**陆地**像素上做（pid >= 0.5）：海洋侧不做羽化，
            //      否则陆地色会被混进海里，沿海出现一圈陆色。
            //
            // ⚠️⚠️ 2026-11-09 彻底重写（用户第三次反馈"边界还是两层"）：
            //
            //   之前几版一直在"给跨势力邻居留一点权重"（0.35）上打转，
            //   结果就是**燕国紫色内侧糊出一圈山戎的灰**，加上外面的黑线
            //   看起来是两层描边。截图证据明确：灰边内侧紧贴黑线。
            //
            //   这次把规则定死：**只有同势力的邻居才参与混色**。
            //   跨势力、无主荒地、海洋 —— 一律不混，边界交给黑线画。
            //   这样治本：色块永远不会被邻国颜色污染，也就不可能出现"双层"。
            //
            //   代价：跨势力边界的色块台阶不做抗锯齿（放大时略有方块感）。
            //   但那些位置本来就有 2px 黑线压着，视觉上被线盖住了；
            //   而"色块边缘糊一圈外国色"是明显得多的错误。
            // ⚠️⚠️ 2026-11-09（用户："一直是有两层，一个比较平滑另一个比较陡峭"）：
            //   整段混色**只在缩小时做**（texel_per_px > 1，即 1 个屏幕像素覆盖
            //   多于 1 个 texel —— 那才是"色块跳变"的场景）。
            //
            //   放大时（texel_per_px < 1）**完全跳过**：
            //     每个 texel 已经铺满多个屏幕像素，边缘本来就有黑线挡着，
            //     再混 1 texel 宽的一圈，就会在色块与黑线之间多出一条
            //     "比较平滑"的过渡带 —— 和外面那条"比较陡峭"的黑线一起，
            //     看起来就是两层边。这正是用户反馈的现象。
            // 🔴 2026-12-03：只在缩小时混色（1 屏幕像素跨 >1 texel）
            if (diff > 0.5 && pid >= 0.5 && texel_per_px > 1.0) {
                vec3 acc = vec3(0.0);
                float wsum = 0.0;
                // 逐个邻居：同势力才纳入（key 相同）
                if (abs(pidL - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidL + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidL + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidR - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidR + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidR + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidU - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidU + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidU + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidD - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidD + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidD + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidTL - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidTL + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidTL + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidTR - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidTR + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidTR + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidBL - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidBL + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidBL + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (abs(pidBR - pid) >= 0.5 && abs(decode_key(texture(faction_lut, vec2((pidBR + 0.5) / lut_width, 0.5))) - key) < 0.5) {
                    acc += texture(province_lut, vec2((pidBR + 0.5) / lut_width, 0.25)).rgb; wsum += 1.0;
                }
                if (wsum > 0.5) {
                    // 同势力内部的省界平滑（同色系，天然不会出现"异色边"）
                    col = mix(col, acc / wsum, clamp(diff / 8.0 * 0.5, 0.0, 0.35));
                }
            }
        }
        // 🔴 2026-12-04（用户："最外圈直接把这个黑边变成金边不就行了吗"）：
        //   **金边不再另画一套**，而是直接给已有的国界线换色。
        //
        //   为什么这样能解决问题：
        //     · 国界（cov.x）本身是稳定的 —— 横竖都对、缩放不闪
        //     · 选中判定只用**中心像素**的 key/pid，不做任何采样
        //       → 不存在"偏移量太小导致 NEAREST 舍入不确定"的问题
        //   之前反复失败全是因为另外写了一套采样判定，与国界互不相干。
        bool selBorder = (selected_faction >= 0.5 && key >= 0.5
                          && abs(key - selected_faction) < 0.5)
                      || (selected_id >= 0.5 && land_no_prov < 0.5
                          && abs(pid - selected_id) < 0.5);
        if (cov.x > 0.5) col = selBorder ? selected_tint.rgb : border_color;
        // 🔴 2026-12-06：海岸线改由 Lua 的矢量层画（VectorBorderOverlay 按 coast 边描蓝灰）。
        //   shader 这层继续画会和矢量线叠着 —— 位置略差就露出像素台阶
        //   （用户："海岸线还是像素"）。这里彻底关掉。
        //   矢量层的 coast 数据：预生成地图由 tools 离线算好；
        //   运行时生成的世界由 RuntimeWorldPack.buildProvinceTable 现算。
    }

    // 省界（2026-10-21）：「地区」模式下，同国内部的省与省之间也画浅色线。
    //   为什么单独一段：上面的环采样比较用的是**势力键**（同国不画）；
    //   这里改用**省号**比较，两者互不干扰。同样按覆盖率淡入（软边）。
    //   ⚠️ 2026-11-07：外围无省陆地（land_no_prov）没有省号，pid 恒为 0，
    //      这里必须排除，否则它和任意省号都不相等 → 整片高原被画满省界。
    // 2026-11-13: et < 0.5 (原 < 1.5) —— 跨势力的边界已经由上面政治边界画过一笔，
    //   这里再叠一笔会让它明显更粗更深（用户反馈：代北/上谷/雁门是细线，其他地方粗）。
    //   现在：政治边界画政治色，同势力内部画省界色，两者不再叠加。
    if (terrain_pure < 0.5 && province_border > 0.5 && et < 0.5 && land_no_prov < 0.5) {
        // 🔴 2026-12-04：与国界同一套半径，下限 1 texel（判定稳定优先）。
        vec2 r = map_texel * max(max(texel_per_px, 0.001) * 0.5, 1.0);
        float d = 0.7071;
        float pv = 0.0;
        if (abs(decode_id(texture(province_map, mUV + vec2( r.x, 0.0))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2(-r.x, 0.0))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2(0.0,  r.y))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2(0.0, -r.y))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2( r.x * d,  r.y * d))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2(-r.x * d,  r.y * d))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2( r.x * d, -r.y * d))) - pid) >= 0.5) pv += 1.0;
        if (abs(decode_id(texture(province_map, mUV + vec2(-r.x * d, -r.y * d))) - pid) >= 0.5) pv += 1.0;
        pv /= 8.0;
        // 🔴 2026-12-02：硬边 —— 1/8 命中即画满，不透明。
        if (pv > 0.001) col = province_border_color;
    }

    // 交互高亮：hover（单省）
    //   ⚠️ 2026-11-07：land_no_prov 的 pid 恒为 0，hover_id=0 会误命中整片高原。
    if (hover_id >= 0.5 && land_no_prov < 0.5 && abs(pid - hover_id) < 0.5) {
        col = mix(col, hover_tint.rgb, hover_tint.a);
    }

    // 被占领斜纹（2026-10-26 改，用户："条纹的颜色应该是占领国的，我们学的是历史时代3"）
    //   AoH3 的做法：**地面保留原主色**、**条纹用占领方色** ——
    //     一眼看出"这块地原本是谁的、现在谁占着"。
    //   为此 province_lut 改成两行：
    //     y=0 → 原主色（地面）
    //     y=1 → 占领方色（条纹）
    //   未占领省的 y=1 与 y=0 相同 → 不会产生色差。
    if (pid >= 0.5 && decode_occ(texture(faction_lut, vec2((pid + 0.5) / lut_width, 0.5))) > 0.5) {
        float sc = occ_stripe(mUV, pid);
        if (sc > 0.002) {
            vec3 stripeCol = texture(province_lut, vec2((pid + 0.5) / lut_width, 0.75)).rgb;
            col = mix(col, stripeCol, occ_stripe_alpha * sc);
        }
    }


    // ⚠️ 亮度补偿已移到 Lua 侧（只提亮势力色，不动荒地/无主）。
    //   原因（2026-10-21）：这里是**全局乘** —— 会把荒地、无主、海色一起提亮，
    //   用户明确要求"不要改变荒地"。改在 LUT 生成时按省类型分别处理。

    // ⚠️ 临时诊断开关（2026-10-21）：1 = 跳过 ACES 补偿，直接输出原色。
    //   诊断结论：跳过会整体过亮/白蒙蒙（荒地也被冲白）→ 补偿**必要**。
    //   color_boost：补偿后的**额外提亮**（1.0 = 不加）。
    //   实测：全补偿后势力色仍比目标暗约 18%（东胡 110,125,95 → 89,102,79）
    //   → 引擎的 ACES 比 Narkowicz 拟合更强，用 boost 补足。
    vec3 corrected = aces_inverse(srgb_to_linear(col));
    // ⚠️ 地形底图像素：JPEG 的 sRGB 值已经是「想显示的最终色」，
    //    如果再让它走 aces_inverse 就会被二次提亮（实测全变 255,255,0）。
    //    这里对它只做一次补偿（保持和 LUT 同一通路），但不再乘 color_boost。
    if (diag_raw > 0.5) {
        ALBEDO = col;
    } else if (terrain_pixel > 0.5) {
        // 地形底图：只做线性化，**不做 aces_inverse**。
        //   ⚠️ 原因（2026-11-03 实测）：aces_inverse 在高亮区会把通道推到饱和
        //      —— 浅蓝海岸 (220,235,245) → (177,255,255)，画面上变纯黄。
        //   配套：terrain_precomp.jpg 已在离线预压暗（k=0.84）抵消引擎 ACES 的提亮，
        //      实测往返误差 5.5/255。
        ALBEDO = srgb_to_linear(col);
    } else {
        ALBEDO = clamp(corrected * color_boost, vec3(0.0), vec3(1.0));
    }
    ALPHA = 1.0;
}
