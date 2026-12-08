#!/usr/bin/env python3
"""量出「省份色块边界」与「金色国境线」的像素偏差。

两套数据源：
  色块 = Provinces_*.lua 的 polygon（gen_province_rings.py，容差 0.6 简化）
  金线 = border_atlas.png  （gen_border_atlas.py，从 province_id.png 逐像素提取）

做法（纯几何，不用渲染）：
  1. 从 province_id.png 得到"真实边界像素"——相邻像素 id 不同即为边界
  2. 从 Provinces_*.lua 的 polygon 取出每条边，栅格化成线段
  3. 统计：真实边界像素到最近的 polygon 线段有多远（沿法线方向的有符号距离）
     正值 = polygon 缩在里面，负值 = polygon 鼓在外面

用法：
  python3 scripts/devtools/probe_border_offset.py
  PACK=world python3 scripts/devtools/probe_border_offset.py
"""
import glob
import math
import os
import re
import statistics

import numpy as np
from PIL import Image

ROOT = "/workspace"
PACK = os.environ.get("PACK", "eu4")
BASE = os.path.join(ROOT, "assets", "image", PACK)
IDP = os.path.join(BASE, "province_id.png")
PROV_GLOB = os.path.join(ROOT, "scripts", "data", "mappacks", PACK, "Provinces_*.lua")

MAX_DIST = 8.0          # 只看离边界 8px 以内的样本
SAMPLE_STEP = 7         # 边界像素采样步长（加速）


def load_provinces():
    """{id: [(x,y), ...]} —— 只取有 polygon 的省"""
    out = {}
    pat = re.compile(r'\{id=(\d+),.*?polygon=\{(\{.*?\})\}', re.S)
    for f in sorted(glob.glob(PROV_GLOB)):
        txt = open(f, encoding="utf-8", errors="ignore").read()
        for m in pat.finditer(txt):
            pid = int(m.group(1))
            pts = [(int(a), int(b)) for a, b in
                   re.findall(r'\{(-?\d+),(-?\d+)\}', m.group(2))]
            if len(pts) >= 3:
                out[pid] = pts
    return out


def load_id_bitmap():
    im = Image.open(IDP).convert("RGB")
    arr = np.asarray(im, dtype=np.int32)
    ids = arr[..., 1] * 256 + arr[..., 2]
    return ids, im.size


def boundary_pixels(ids):
    """相邻像素 id 不同 → 边界。返回 [(x, y, dx, dy)]，dx/dy 是法线方向（指向较大的 id 那侧）。"""
    h, w = ids.shape
    out = []
    # 垂直边：ids[y,x] != ids[y,x+1]
    dv = ids[:, :-1] != ids[:, 1:]
    ys, xs = np.where(dv)
    for y, x in zip(ys.tolist()[::SAMPLE_STEP], xs.tolist()[::SAMPLE_STEP]):
        out.append((x, y, 1, 0, ids[y, x], ids[y, x + 1]))
    # 水平边
    dh = ids[:-1, :] != ids[1:, :]
    ys, xs = np.where(dh)
    for y, x in zip(ys.tolist()[::SAMPLE_STEP], xs.tolist()[::SAMPLE_STEP]):
        out.append((x, y, 0, 1, ids[y, x], ids[y + 1, x]))
    return out


def rasterize_polygon(pts):
    """把多边形边界栅格化成点集（每 1px 一个点）"""
    segs = []
    n = len(pts)
    for i in range(n):
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % n]
        segs.append((x1, y1, x2, y2))
    return segs


def dist_to_polyline(px, py, segs):
    """点到折线的最短距离（2D 线段距离）"""
    best = 1e9
    for x1, y1, x2, y2 in segs:
        dx, dy = x2 - x1, y2 - y1
        L2 = dx * dx + dy * dy
        if L2 <= 1e-12:
            d = math.hypot(px - x1, py - y1)
        else:
            t = ((px - x1) * dx + (py - y1) * dy) / L2
            t = max(0.0, min(1.0, t))
            d = math.hypot(px - (x1 + t * dx), py - (y1 + t * dy))
        if d < best:
            best = d
    return best


def main():
    print("地图包:", PACK)
    provs = load_provinces()
    print("载入省份:", len(provs), "个有 polygon")

    ids, (W, H) = load_id_bitmap()
    print("ID 位图: %dx%d" % (W, H))

    bps = boundary_pixels(ids)
    print("边界采样点:", len(bps))
    print("")

    # 只看"两侧都是可玩省"的边界（海陆交界由地形图决定，另有偏差）
    samples = []
    skipped = 0
    for (x, y, dx, dy, a, b) in bps:
        pa = provs.get(a)
        pb = provs.get(b)
        if pa is None and pb is None:
            skipped += 1
            continue
        # 取有 polygon 的那一侧
        if pa is not None:
            segs = rasterize_polygon(pa)
            d = dist_to_polyline(x, y, segs)
            samples.append((d, a, x, y))
        if pb is not None:
            segs = rasterize_polygon(pb)
            d = dist_to_polyline(x, y, segs)
            samples.append((d, b, x, y))

    print("可用样本:", len(samples), "（跳过 %d）" % skipped)
    if not samples:
        return

    ds = [s[0] for s in samples]
    ds_sorted = sorted(ds)
    n = len(ds_sorted)

    def pct(p):
        return ds_sorted[min(n - 1, int(n * p))]

    near = [d for d in ds if d <= MAX_DIST]
    print("")
    print("=== 真实边界像素 → polygon 折线的最短距离（像素）===")
    print("  均值      %.2f" % (sum(ds) / n))
    print("  中位数    %.2f" % pct(0.50))
    print("  P75       %.2f" % pct(0.75))
    print("  P90       %.2f" % pct(0.90))
    print("  P95       %.2f" % pct(0.95))
    print("  P99       %.2f" % pct(0.99))
    print("  最大      %.2f" % ds_sorted[-1])
    print("")
    print("  距离分布：")
    for lo, hi, label in [(0, 0.5, "≤0.5px 完全重合"),
                          (0.5, 1, "0.5~1px"),
                          (1, 2, "1~2px"),
                          (2, 3, "2~3px"),
                          (3, 5, "3~5px"),
                          (5, 1e9, ">5px")]:
        c = sum(1 for d in ds if lo <= d < hi)
        print("    %-18s %6d  (%.1f%%)" % (label, c, 100.0 * c / n))

    # 只看 8px 内的（真正"应该重合却没重合"的样本）
    if near:
        near.sort()
        m = len(near)
        print("")
        print("=== 只统计 %gpx 以内的样本（%d 个）===" % (MAX_DIST, m))
        print("  中位数    %.2f px" % near[m // 2])
        print("  均值      %.2f px" % (sum(near) / m))
        print("  P90       %.2f px" % near[min(m - 1, int(m * 0.90))])

    # 按省份统计：偏差最大的 10 个省
    per_prov = {}
    for d, pid, x, y in samples:
        per_prov.setdefault(pid, []).append(d)
    ranked = sorted(per_prov.items(), key=lambda kv: -statistics.mean(kv[1]))
    print("")
    print("=== 偏差最大的 10 个省（均值）===")
    for pid, lst in ranked[:10]:
        print("  省 %-6d 均值 %.2f px  样本 %d" % (pid, statistics.mean(lst), len(lst)))
    print("")
    print("=== 偏差最小的 10 个省（均值）===")
    for pid, lst in ranked[-10:]:
        print("  省 %-6d 均值 %.2f px  样本 %d" % (pid, statistics.mean(lst), len(lst)))


if __name__ == "__main__":
    main()
