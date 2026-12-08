"""从真实高程一次性生成「省份 + 地形」——两者同源，保证完全一致。

设计要点（2026-11-07）：
  ① 切省用**山脉/河流做权重**，不靠质心随机 → 省份自然沿 ridge 分开
  ② 每个省的 terrain 由**省内像素投票**得出，不是质心采样
  ③ 省份边界、地形图、地形标注三者都从同一份 elev 派生

输出：
  assets/image/<pack>/province_id.png     省 ID 位图（R=id>>16, G=id>>8, B=id）
  assets/image/<pack>/terrain_shade.jpg   地形明暗图（不带省界）
  scripts/data/TerrainReal_<pack>.lua     逐省地形（供 gen_terrain 合并）

用法：python3 gen_map_from_elev.py [--pack world|eu4|both]
"""
import argparse
import math
import os

import numpy as np
from PIL import Image
from scipy import ndimage

ROOT = '/workspace'
ELEV = os.path.join(ROOT, 'work_tmp/terr/elev_9600.npy')

# 投影（与现有地图包一致）
LAT_NORTH = 78.54
PX_PER_DEG_LAT = 3.981      # SVG 单位（1200 宽基准）
SCALE = 8                   # SVG → 位图
SVG_W = 1200.0
CROP_X0 = 495.0             # eu4 裁剪起点（SVG 单位）

# 输出尺寸（与 MapPack 配置一致）
PACKS = {
    'world': dict(w=9600, h=3840, x0=0),
    'eu4':   dict(w=5640, h=3840, x0=3960),   # (-31.5+180)/360*9600
}

# 切省参数
PROVINCE_TARGET = {'world': 2500, 'eu4': 1700}   # 目标省数
MIN_PROVINCE_PX = 200                            # 小于此面积的碎块并入邻省

# 地形判定阈值（米）
MTN_ABOVE = 1500        # ≥ 此海拔算山地像素
HILL_ABOVE = 700        # ≥ 此海拔算丘陵像素
MTN_RATIO = 0.35        # 省内有 35% 山地像素 → 山地
HILL_RATIO = 0.50       # 有 50% 丘陵以上 → 丘陵

# biome 编号（WWF）→ 地形名
#   ⚠️ 0 表示「生态区未覆盖」，不是冻土！
#      陆地上有 36% 落在 0（格陵兰冰盖、高山雪线以上、部分内陆盆地）。
#      这些交给 classify_terrain 按海拔补判，不在这里一刀切。
BIOME2TERRAIN = {
    1: '冻土', 2: '针叶林', 3: '森林', 4: '草原',
    5: '草原', 6: '草原', 7: '沙漠', 8: '丛林', 9: '山地',
    10: '山地', 11: '冻土', 12: '森林', 13: '沙漠', 14: '沼泽',
}


def load_elev():
    e = np.load(ELEV).astype(np.float32)
    print('源高程 %dx%d' % (e.shape[1], e.shape[0]), flush=True)
    return e


def build_biome():
    """栅格化 WWF 生态区 → biome 索引图（与高程同尺寸 9600x3840）"""
    import glob
    import json
    from PIL import ImageDraw

    OW, OH = 9600, 3840
    SCALE_B = 8
    MW, MH = 360 * SCALE_B, 170 * SCALE_B
    img = Image.new('L', (MW, MH), 0)
    d = ImageDraw.Draw(img)
    files = glob.glob(os.path.expanduser(
        '~/ne_tmp/eco/ecoregions-geojson-master/data/*/*/*/*.json'))
    print('生态区文件 %d' % len(files), flush=True)
    n = 0
    for fn in files:
        try:
            dd = json.load(open(fn))
        except Exception:
            continue
        for f in dd.get('features', []):
            num = (f.get('properties') or {}).get('BIOME_NUM')
            if num is None:
                continue
            geo = f.get('geometry') or {}
            t = geo.get('type')
            polys = ([geo['coordinates']] if t == 'Polygon'
                     else (geo['coordinates'] if t == 'MultiPolygon' else []))
            for poly in polys:
                for ring in poly[:1]:
                    pts = [((c[0] + 180.0) * SCALE_B, (85.0 - c[1]) * SCALE_B) for c in ring]
                    if len(pts) >= 3:
                        d.polygon(pts, fill=int(num))
                        n += 1
    print('栅格化 %d 环' % n, flush=True)
    ball = np.asarray(img)
    xs = np.clip(((np.arange(OW) + 0.5) / OW * 360.0) * SCALE_B, 0, MW - 1).astype(int)
    lats = LAT_NORTH - (np.arange(OH) + 0.5) / OH * (LAT_NORTH - (-42.03))
    ys = np.clip(((85.0 - lats) * SCALE_B), 0, MH - 1).astype(int)
    return ball[np.ix_(ys, xs)].astype(np.uint8)


def cut_provinces(elev, land, target_n, seed=0):
    """按地形切省：**分水岭算法**，山脊天然成为省界。

    ⚠️ 2026-11-07：从手写 BFS 换成 skimage.watershed
        - 手写 BFS 在 3686 万像素上要几分钟，watershed 只要几秒
        - 而且 watershed 的数学定义就是「沿高程/代价的脊线分割」，
          正好对应「山脉两侧分属不同省」的需求
    代价图 = 1 + 7×坡度：平地便宜（易扩散），陡坡昂贵（被山脊挡住）
    """
    from skimage.segmentation import watershed

    rng = np.random.default_rng(seed)
    H, W = elev.shape

    sm = ndimage.gaussian_filter(elev, 2.0)
    gy, gx = np.gradient(sm)
    slope = np.sqrt(gx * gx + gy * gy)
    p95 = np.percentile(slope[land], 95) if land.any() else 1.0
    slope_n = np.clip(slope / max(p95, 1e-6), 0, 1)
    print('坡度归一化完成 (p95=%.1f m/px)' % p95, flush=True)

    # 种子：**等间距网格 + 抖动**，保证疏密均匀
    #   ⚠️ 2026-11-07：原来用 rng.choice 随机采样 → 有的地方种子扎堆、有的地方空着，
    #      watershed 后出现大量 <800 像素的碎块（3600 个合并掉 2564 个，71%）。
    #      改成：把陆地按面积折算成网格，每格放一个种子（位置带随机抖动，避免死板）。
    ys, xs = np.nonzero(land)
    if len(ys) == 0:
        raise RuntimeError('没有陆地')

    land_px = len(ys)
    # 网格边长 = 目标每省平均面积的平方根
    #   ⚠️ 补偿系数 2.2（2026-11-07 实测）：
    #      watershed 后总有约 54% 的省因面积过小被并入邻省，
    #      所以种子要按目标的 2.2 倍撒（target 2500 → 种子约 5400 → 最终约 2500 省）。
    SEED_OVERSAMPLE = 2.2
    cell = max(1.0, math.sqrt(land_px / max(target_n * SEED_OVERSAMPLE, 1)))

    H_, W_ = elev.shape
    # 网格坐标 → 只保留落在陆地上的格
    gy = np.arange(0, H_, cell)
    gx = np.arange(0, W_, cell)
    markers = np.zeros((H_, W_), dtype=np.int32)
    nseed = 0
    for y0 in gy:
        for x0 in gx:
            # 格内随机一点
            py = int(y0 + rng.random() * cell)
            px = int(x0 + rng.random() * cell)
            py = min(max(py, 0), H_ - 1)
            px = min(max(px, 0), W_ - 1)
            if not land[py, px]:
                # 格中心不在陆地 → 该格内找最近的陆地像素
                y1 = min(int(y0 + cell), H_)
                x1 = min(int(x0 + cell), W_)
                sub = land[int(y0):y1, int(x0):x1]
                if not sub.any():
                    continue
                sy, sx = np.nonzero(sub)
                k = rng.integers(len(sy))
                py, px = int(y0) + int(sy[k]), int(x0) + int(sx[k])
            nseed += 1
            markers[py, px] = nseed
    print('种子 %d 个（网格 %.0f px，目标 %d）' % (nseed, cell, target_n), flush=True)

    cost = 1.0 + 7.0 * slope_n
    labels = watershed(cost, markers, mask=land)
    print('watershed 完成，切出 %d 省' % labels.max(), flush=True)

    labels = merge_small(labels, land, MIN_PROVINCE_PX)
    # 重新编号 1..N（0 留给海）
    uniq = np.unique(labels[labels > 0])
    remap = {int(old): i + 1 for i, old in enumerate(uniq)}
    out = np.zeros((H, W), dtype=np.int32)
    for old, new in remap.items():
        out[labels == old] = new
    print('最终 %d 个省' % len(uniq), flush=True)
    return out


def merge_small(ids, land, min_px):
    """面积过小的省并入最大邻居（全向量化，一次搞定）。

    ⚠️ 2026-11-07：原实现逐省 `ids == pid` 扫全图，1559 个小碎块 → 卡死。
       现在一次性算出所有 (省, 邻居) 对的计数，再查表合并。
    """
    from scipy import ndimage

    labs = np.unique(ids)
    labs = labs[labs > 0]
    if len(labs) == 0:
        return ids
    sizes = ndimage.sum(np.ones(ids.shape, dtype=np.float64), ids, index=labs)
    small = set(int(l) for l, s in zip(labs, sizes) if s < min_px)
    if not small:
        print('  无需合并小碎块', flush=True)
        return ids
    print('  合并 %d 个小碎块' % len(small), flush=True)

    # ⚠️ 不要一次 np.stack 4 个方向（4×3686万×8字节 = 1.2GB，会 OOM/超时）。
    #    逐方向累加 bincount，内存只占一份直方图。
    nmax = int(ids.max()) + 1
    hist = np.zeros(nmax * nmax, dtype=np.int64)
    pad = np.pad(ids, 1, mode='constant', constant_values=0)
    dirs = [pad[:-2, 1:-1], pad[2:, 1:-1], pad[1:-1, :-2], pad[1:-1, 2:]]
    for d in dirs:
        m = (d > 0) & np.not_equal(d, ids)
        if not m.any():
            continue
        key = (ids.astype(np.int64) * nmax + d.astype(np.int64))[m]
        hist += np.bincount(key, minlength=nmax * nmax)
        del key, m
    nz = np.nonzero(hist)[0]
    if nz.size == 0:
        return ids
    selfs = nz // nmax
    others = nz % nmax
    uc = hist[nz]
    print('  邻居对 %d 个' % len(nz), flush=True)

    # 每个小省：选一个"不小"的邻居里出现最多的
    best = {}
    for s_, o_, c_ in zip(selfs, others, uc):
        s_, o_, c_ = int(s_), int(o_), int(c_)
        if s_ not in small:
            continue
        if o_ in small:
            continue        # 先只考虑并入大省
        if s_ not in best or c_ > best[s_][1]:
            best[s_] = (o_, c_)
    # 第二轮：找不到大邻居的，允许并入任意邻居
    for s_, o_, c_ in zip(selfs, others, uc):
        s_, o_, c_ = int(s_), int(o_), int(c_)
        if s_ in small and s_ not in best:
            if s_ not in best or c_ > best[s_][1]:
                best[s_] = (o_, c_)

    # 一次性替换（用查找表）
    lut = np.arange(ids.max() + 2, dtype=np.int32)
    changed = 0
    for s_, (t_, _) in best.items():
        if 0 <= s_ < len(lut) and s_ != t_:
            lut[s_] = t_
            changed += 1
    out = lut[np.clip(ids, 0, len(lut) - 1)]
    print('  实际合并 %d 个' % changed, flush=True)
    return out


def classify_terrain(ids, elev, biome, n):
    """逐省投票得地形（不用质心）。

    ⚠️ 2026-11-07：原来每个省扫一次全图（2400 × 3686 万 → 卡死）。
       改成一次遍历：用 ndimage.sum 按标签聚合山地/丘陵像素数。
    """
    from scipy import ndimage

    labs = np.arange(1, n + 1, dtype=np.int32)
    flat = np.ones(ids.shape, dtype=np.float64)

    sizes = ndimage.sum(flat, ids, index=labs)
    mtn = ndimage.sum((elev >= MTN_ABOVE).astype(np.float64), ids, index=labs)
    hill = ndimage.sum((elev >= HILL_ABOVE).astype(np.float64), ids, index=labs)

    out = {}
    # biome 众数：对每个 biome 值统计其像素在各省的分布
    biome_cnt = {}
    for bv in np.unique(biome):
        arr = ((biome == bv) & (ids > 0)).astype(np.float64)
        biome_cnt[int(bv)] = ndimage.sum(arr, ids, index=labs)

    # biome=0（未覆盖）的省按海拔兜底
    avg_elev = ndimage.sum(np.where(ids > 0, elev, 0.0), ids, index=labs)

    for i, pid in enumerate(labs):
        c = sizes[i]
        if c <= 0:
            continue
        # ① 高海拔优先（长白山这类「省内有座山」也能抓到）
        if mtn[i] / c >= MTN_RATIO:
            out[int(pid)] = '山地'
            continue
        if hill[i] / c >= HILL_RATIO:
            out[int(pid)] = '丘陵'
            continue
        # ② biome 众数（排除 0）
        best_b, best_n = None, -1
        for bv, counts in biome_cnt.items():
            if bv == 0:
                continue
            if counts[i] > best_n:
                best_b, best_n = bv, counts[i]
        cover = best_n / c if best_n > 0 else 0.0
        if best_b is not None and cover >= 0.30:
            out[int(pid)] = BIOME2TERRAIN.get(best_b, '平原')
            continue
        # ③ 生态区没覆盖到（或覆盖率过低）→ 按平均海拔
        ae = avg_elev[i] / c
        if ae >= MTN_ABOVE:
            out[int(pid)] = '山地'
        elif ae >= HILL_ABOVE:
            out[int(pid)] = '丘陵'
        elif ae <= 200:
            out[int(pid)] = '平原'
        else:
            out[int(pid)] = '草原'
    return out


def write_id_png(ids, path):
    """省 ID → RGB：R=id>>16, G=(id>>8)&255, B=id&255"""
    H, W = ids.shape
    rgb = np.zeros((H, W, 3), dtype=np.uint8)
    v = ids.astype(np.int32)
    rgb[:, :, 0] = ((v >> 16) & 0xFF).astype(np.uint8)
    rgb[:, :, 1] = ((v >> 8) & 0xFF).astype(np.uint8)
    rgb[:, :, 2] = (v & 0xFF).astype(np.uint8)
    Image.fromarray(rgb).save(path, optimize=True)
    print('  %s  %.2f MB' % (os.path.basename(path), os.path.getsize(path) / 1048576), flush=True)


def write_terrain_shade(ids, elev, biome, path):
    """生成地形明暗图（不带省界，纯地形）"""
    H, W = elev.shape
    land = elev > 0
    # 基础色：按 biome
    PALETTE = {
        0: (232, 236, 242), 1: (176, 184, 172), 2: (58, 104, 76),
        3: (88, 140, 84), 4: (158, 186, 104), 5: (124, 160, 100),
        6: (150, 152, 66), 7: (216, 186, 128), 8: (44, 110, 62),
        9: (150, 138, 126), 10: (252, 252, 255), 11: (176, 184, 172),
        12: (110, 140, 90), 13: (216, 186, 128), 14: (100, 130, 90),
    }
    rgb = np.zeros((H, W, 3), dtype=np.float32)
    for k, c in PALETTE.items():
        m = land & (biome == k)
        if m.any():
            rgb[m] = c
    # ⚠️ biome=0（生态区未覆盖，占陆地 36%）不能一律灰色 —— 会变成大片白/灰。
    #    按海拔给个合理底色：低海拔草绿、中海拔黄绿、高海拔灰褐。
    unset = land & (biome == 0)
    if unset.any():
        h = np.clip(elev / 3000.0, 0, 1)[unset][:, None]
        low = np.array([150, 170, 120], dtype=np.float32)     # 低地：草绿
        mid = np.array([186, 178, 130], dtype=np.float32)     # 中地：黄绿
        high = np.array([170, 162, 152], dtype=np.float32)    # 高地：灰褐
        t1 = np.clip(h * 2.0, 0, 1)
        col = low * (1 - t1) + mid * t1
        t2 = np.clip((h - 0.5) * 2.0, 0, 1)
        col = col * (1 - t2) + high * t2
        rgb[unset] = col
    # 其它未分类（按说不会有）→ 中性灰
    rest = land & (rgb.sum(axis=2) == 0)
    if rest.any():
        rgb[rest] = (150, 150, 150)

    # 光照（西北 45°）
    sm = ndimage.gaussian_filter(elev, 0.6)
    gy, gx = np.gradient(sm)
    EX = 260.0
    nx, ny = -gx / EX, -gy / EX
    ln = np.sqrt(nx * nx + ny * ny + 1.0)
    LX, LY, LZ = -0.6, -0.6, 0.53
    ll = math.sqrt(LX * LX + LY * LY + LZ * LZ)
    LX, LY, LZ = LX / ll, LY / ll, LZ / ll
    diff = np.clip((nx * LX + ny * LY + 1.0 * LZ) / ln, 0, 1)
    sh = 0.42 + 0.95 * diff
    shm = float(sh[land].mean()) if land.any() else 1.0
    sh = sh / max(shm, 1e-6)

    rgb = rgb * np.where(land, sh, 1.0)[..., None]
    # 海
    rgb[~land] = (118, 166, 204)
    # 高原白化
    # 高原白化：从 3500m 起才明显变白（原来 2200m 起，把整个青藏外围都刷白了）
    hi = np.clip((elev - 3500) / 2000, 0, 0.65) * land
    rgb = rgb * (1 - hi[..., None] * 0.45) + np.array([204, 202, 198]) * (hi[..., None] * 0.45)

    out = np.clip(rgb, 0, 255).astype(np.uint8)
    Image.fromarray(out).save(path, quality=88, optimize=True, progressive=True)
    print('  %s  %.2f MB' % (os.path.basename(path), os.path.getsize(path) / 1048576), flush=True)


def write_terrain_lua(terrains, path, pack):
    lines = ['-- 自动生成：从真实高程 + 生态区投票得出（gen_map_from_elev.py）',
             '-- 勿手改', 'return {', '  %s = {' % pack]
    items = sorted(terrains.items())
    for i in range(0, len(items), 10):
        chunk = items[i:i + 10]
        lines.append('    ' + ' '.join('[%d]="%s",' % (k, v) for k, v in chunk))
    lines += ['  },', '}', '']
    with open(path, 'w', encoding='utf-8') as f:
        f.write('\n'.join(lines))
    print('  %s  %d 省' % (os.path.basename(path), len(terrains)), flush=True)


def trace_contours(ids):
    """从标签图提取每个省的外轮廓。

    ⚠️ 2026-11-07：不能对每个省都调 find_contours(全图掩膜)
       —— 1000 省 × 3686 万像素 = 不可行。
       改成：先用找边界像素的方式得到每省包围盒，只在盒内跑 find_contours。
    """
    from scipy import ndimage
    from skimage import measure

    out = {}
    labs = np.unique(ids)
    labs = labs[labs > 0]
    print('  追踪 %d 个省的轮廓…' % len(labs), flush=True)

    # 一次算出每省包围盒
    objs = ndimage.find_objects(ids)
    for i, pid in enumerate(labs):
        sl = objs[int(pid) - 1] if int(pid) - 1 < len(objs) else None
        if sl is None:
            continue
        sub = (ids[sl] == pid)
        if sub.sum() < 20:
            continue
        # ⚠️ 2026-11-07：先给掩膜补一圈 0（海），再找轮廓。
        #    原因：find_contours 对「贴着图像边缘的区域」返回**开放曲线**
        #    （沿边界出去、从另一处进来，不闭合）。实测贴边块：
        #      首(0,49.5) 末(0,9.5) —— 中间缺了沿 y=0 那段。
        #    游戏按闭合多边形填充 → 画出遍地三角形碎片。
        #    补 1 像素边后，所有轮廓都变成闭合的，且坐标要减回 1。
        sub_padded = np.pad(sub.astype(np.float32), 1, mode='constant', constant_values=0)
        cs = measure.find_contours(sub_padded, 0.5)
        if not cs:
            continue
        c = max(cs, key=len)
        y0, x0 = sl[0].start, sl[1].start
        pts = [(int(round(col)) - 1 + x0, int(round(row)) - 1 + y0) for row, col in c]

        if len(pts) > 96:
            step = max(1, len(pts) // 96)
            pts = pts[::step]
        # 抽稀后强制闭合
        if len(pts) >= 3 and pts[0] != pts[-1]:
            pts.append(pts[0])
        if len(pts) >= 3:
            out[int(pid)] = pts
    return out


def build_province_records(ids, elev, terrains, pack, W, H):
    """生成 Provinces_N.lua 需要的记录"""
    from scipy import ndimage

    labs = np.arange(1, int(ids.max()) + 1, dtype=np.int32)
    sizes = ndimage.sum(np.ones(ids.shape, dtype=np.float64), ids, index=labs)
    sx = ndimage.sum(np.tile(np.arange(W, dtype=np.float64), (H, 1)), ids, index=labs)
    sy = ndimage.sum(np.tile(np.arange(H, dtype=np.float64)[:, None], (1, W)), ids, index=labs)

    # 邻接
    nb = {}
    pad = np.pad(ids, 1, constant_values=0)
    for dy, dx in ((-1, 0), (1, 0), (0, -1), (0, 1)):
        d = pad[1 + dy:1 + dy + H, 1 + dx:1 + dx + W]
        m = (d > 0) & (d != ids)
        if not m.any():
            continue
        a = ids[m].astype(np.int64)
        b = d[m].astype(np.int64)
        lo = np.minimum(a, b)
        hi = np.maximum(a, b)
        key = lo * 100000 + hi
        uk = np.unique(key)
        for k in uk:
            p, q = int(k // 100000), int(k % 100000)
            nb.setdefault(p, set()).add(q)
            nb.setdefault(q, set()).add(p)

    contours = trace_contours(ids)

    recs = []
    for i, pid in enumerate(labs):
        c = sizes[i]
        if c <= 0:
            continue
        cx, cy = sx[i] / c, sy[i] / c
        lon = (cx / W) * 360.0 - 180.0
        lat = 90.0 - (cy / H) * 180.0
        poly = contours.get(int(pid), [])
        recs.append(dict(
            id=int(pid), name='Region %d' % pid,
            cx=int(cx), cy=int(cy), lon=lon, lat=lat,
            area=int(c), poly=poly,
            neighbors=sorted(nb.get(int(pid), [])),
            terrain=terrains.get(int(pid), '平原'),
        ))
    return recs


def write_provinces_lua(recs, outdir, pack, per_file=600):
    """按数据分片写出 Provinces_N.lua"""
    import glob
    os.makedirs(outdir, exist_ok=True)
    for old in glob.glob(os.path.join(outdir, 'Provinces_*.lua')):
        os.remove(old)
    n = 0
    for k in range(0, len(recs), per_file):
        chunk = recs[k:k + per_file]
        lines = ['-- 由 gen_map_from_elev.py 生成（%s 地图包）' % pack, 'return {']
        for r in chunk:
            poly = ','.join('{%d,%d}' % (x, y) for x, y in r['poly'])
            nbs = ','.join(str(v) for v in r['neighbors'])
            lines.append(
                '{id=%d,name="%s",center={%d,%d},centerLon=%.4f,centerLat=%.4f,'
                'area=%d,polygon={%s},neighbors={%s},terrain="%s"},'
                % (r['id'], r['name'], r['cx'], r['cy'], r['lon'], r['lat'],
                   r['area'], poly, nbs, r['terrain']))
        lines += ['}', '']
        p = os.path.join(outdir, 'Provinces_%d.lua' % (n + 1))
        with open(p, 'w', encoding='utf-8') as f:
            f.write('\n'.join(lines))
        n += 1
    print('  写出 %d 个分片文件，共 %d 省' % (n, len(recs)), flush=True)


def process(pack):
    cfg = PACKS[pack]
    W, H, X0 = cfg['w'], cfg['h'], cfg['x0']
    print('\n=== %s (%dx%d, x0=%d) ===' % (pack, W, H, X0), flush=True)

    e_full = load_elev()
    biome_full = build_biome()
    elev = e_full[:, X0:X0 + W]
    biome = biome_full[:, X0:X0 + W]
    land = elev > 0

    ids = cut_provinces(elev, land, PROVINCE_TARGET[pack], seed=hash(pack) % 10000)
    n = int(ids.max())
    terrains = classify_terrain(ids, elev, biome, n)

    img_dir = os.path.join(ROOT, 'assets/image', pack)
    os.makedirs(img_dir, exist_ok=True)
    write_id_png(ids, os.path.join(img_dir, 'province_id.png'))
    write_terrain_shade(ids, elev, biome, os.path.join(img_dir, 'terrain_shade.jpg'))
    write_terrain_lua(terrains, os.path.join(ROOT, 'scripts/data', 'TerrainReal_%s.lua' % pack), pack)

    # 省份数据（geometry）——必须与 id 位图完全对应
    recs = build_province_records(ids, elev, terrains, pack, W, H)
    write_provinces_lua(recs, os.path.join(ROOT, 'scripts/data/mappacks', pack), pack)

    vals, cnts = np.unique(list(terrains.values()), return_counts=True)
    print('  地形分布:')
    for v, c in sorted(zip(vals, cnts), key=lambda t: -t[1]):
        print('    %-5s %d' % (v, c), flush=True)


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--pack', default='both', choices=['world', 'eu4', 'both'])
    a = ap.parse_args()
    packs = ['world', 'eu4'] if a.pack == 'both' else [a.pack]
    for p in packs:
        process(p)
    print('\n完成')
