"""方向分析：polygon 相对位图边界是内缩还是外凸。"""
import importlib.util
import random

import numpy as np

spec = importlib.util.spec_from_file_location(
    "pb", "/workspace/scripts/devtools/probe_border_offset.py")
pb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pb)

provs = pb.load_provinces()
ids, (W, H) = pb.load_id_bitmap()


def inpoly(x, y, poly):
    c = False
    n = len(poly)
    j = n - 1
    for i in range(n):
        xi, yi = poly[i]
        xj, yj = poly[j]
        if (yi > y) != (yj > y):
            xin = (xj - xi) * (y - yi) / (yj - yi) + xi
            if x < xin:
                c = not c
        j = i
    return c


print("=== 方向分析：多边形 vs 位图 ===")
random.seed(42)

prov_bulge = 0      # polygon 说在里面，位图说不是 → 多边形鼓出去
prov_shrink = 0     # polygon 说在外面，位图说是 → 多边形缩进去
pts_total = 0

for pid, pts in list(provs.items()):
    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    minx, maxx = min(xs), max(xs)
    miny, maxy = min(ys), max(ys)
    if maxx - minx < 20 or maxy - miny < 20:
        continue
    for _ in range(30):
        px = int(minx + (maxx - minx) * random.random())
        py = int(miny + (maxy - miny) * random.random())
        if not (0 <= px < W and 0 <= py < H):
            continue
        pin = inpoly(px, py, pts)
        is_this = (int(ids[py, px]) == pid)
        if pin and not is_this:
            prov_bulge += 1
        if (not pin) and is_this:
            prov_shrink += 1
        pts_total += 1

print("样本 %d" % pts_total)
if pts_total:
    print("polygon 鼓出去（多边形范围比位图大）: %6d (%.2f%%)"
          % (prov_bulge, 100.0 * prov_bulge / pts_total))
    print("polygon 缩进去（多边形范围比位图小）: %6d (%.2f%%)"
          % (prov_shrink, 100.0 * prov_shrink / pts_total))

# 面积对比：直接用 shoelace 算多边形面积，和位图像素数比
print("")
print("=== 面积对比（抽样 200 省）===")


def shoelace(pts):
    s = 0.0
    n = len(pts)
    for i in range(n):
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % n]
        s += x1 * y2 - x2 * y1
    return abs(s) * 0.5


# 统计每个 id 的像素数
flat = ids.ravel()
uniq, counts = np.unique(flat, return_counts=True)
pix_count = dict(zip(uniq.tolist(), counts.tolist()))

ratios = []
for pid, pts in list(provs.items())[:200]:
    if pid not in pix_count or pix_count[pid] < 100:
        continue
    a_poly = shoelace(pts)
    a_pix = pix_count[pid]
    if a_pix <= 0:
        continue
    ratios.append(a_poly / a_pix)

if ratios:
    ratios.sort()
    n = len(ratios)
    print("样本 %d 个省" % n)
    print("  polygon 面积 / 位图像素面积:")
    print("    中位数  %.4f" % ratios[n // 2])
    print("    均值    %.4f" % (sum(ratios) / n))
    print("    P10     %.4f" % ratios[int(n * 0.10)])
    print("    P90     %.4f" % ratios[int(n * 0.90)])
    below = sum(1 for r in ratios if r < 1.0)
    print("  polygon 更小的省:  %d / %d (%.1f%%)" % (below, n, 100.0 * below / n))
