#!/usr/bin/env python3
"""生成新世界实验用 100 国（按地理聚集分配省份）。

只生成数据文件，不改正式游戏数据。
用法：python3 scripts/devtools/gen_world_lab_factions.py
输出：scripts/data/WorldLabFactions.lua
"""
import re, glob, json, math, random, os

random.seed(20261018)   # 固定种子，可复现

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
NUM_FACTIONS = 100


def load_provinces():
    provs = {}
    for f in glob.glob(os.path.join(ROOT, "scripts/data/mappacks/world/Provinces_*.lua")):
        t = open(f, encoding="utf-8").read()
        # 每个记录：id + center + 可选 neighbors
        for m in re.finditer(
            r'\{id=(\d+),name="([^"]*)",center=\{(-?\d+),(-?\d+)\}(.*?)(?=\},\{id=|\}\s*$|,?\}\})',
            t, re.S):
            pid = int(m.group(1))
            name = m.group(2)
            cx, cy = int(m.group(3)), int(m.group(4))
            tail = m.group(5)
            nbrs = []
            nm = re.search(r'neighbors=\{([^}]*)\}', tail)
            if nm:
                nbrs = [int(x) for x in re.findall(r'\d+', nm.group(1))]
            provs[pid] = {"name": name, "c": (cx, cy), "nbrs": nbrs}
    return provs


def cluster(provs, k):
    """按地理坐标做 k 个簇（简单 k-means，用省份中心）。"""
    pts = [(pid, p["c"]) for pid, p in provs.items()]
    # 初始中心：均匀撒点
    xs = [c[0] for _, c in pts]; ys = [c[1] for _, c in pts]
    cx0, cx1, cy0, cy1 = min(xs), max(xs), min(ys), max(ys)
    cents = []
    side = int(math.sqrt(k)) + 1
    for i in range(side):
        for j in range(side):
            if len(cents) >= k: break
            cents.append((cx0 + (cx1 - cx0) * (i + 0.5) / side,
                          cy0 + (cy1 - cy0) * (j + 0.5) / side))
    # 迭代
    assign = {}
    for _ in range(12):
        assign = {}
        for pid, c in pts:
            best, bd = 0, 1e18
            for i, ce in enumerate(cents):
                d = (c[0] - ce[0]) ** 2 + (c[1] - ce[1]) ** 2
                if d < bd: bd, best = d, i
            assign[pid] = best
        # 更新中心
        for i in range(len(cents)):
            members = [c for pid, c in pts if assign[pid] == i]
            if members:
                cents[i] = (sum(m[0] for m in members) / len(members),
                            sum(m[1] for m in members) / len(members))
    return assign


def main():
    provs = load_provinces()
    print(f"解析省份 {len(provs)} 个")
    assign = cluster(provs, NUM_FACTIONS)

    # 按簇归并
    groups = {}
    for pid, gi in assign.items():
        groups.setdefault(gi, []).append(pid)
    # 只保留非空簇，重新编号成 1..N
    nonempty = [g for g in groups.values() if g]
    nonempty.sort(key=len, reverse=True)
    print(f"非空簇 {len(nonempty)} 个（目标 {NUM_FACTIONS}）")

    lines = ["-- 新世界实验用势力（由 gen_world_lab_factions.py 生成，勿手改）",
             "-- 100 国按地理聚集分配 3359 省；仅供测试，正式游戏不加载。",
             "return {"]
    for i, pids in enumerate(nonempty, start=1):
        # 首都 = 该簇中心最近的省
        cxs = [provs[p]["c"][0] for p in pids]
        cys = [provs[p]["c"][1] for p in pids]
        mx, my = sum(cxs) / len(cxs), sum(cys) / len(cys)
        cap = min(pids, key=lambda p: (provs[p]["c"][0] - mx) ** 2 + (provs[p]["c"][1] - my) ** 2)
        # 颜色：HSL 均匀分布
        h = (i * 360 / len(nonempty)) % 360
        r, g, b = hsv_to_rgb(h, 0.55, 0.85)
        prov_str = ",".join(str(p) for p in sorted(pids))
        lines.append(
            f'{{id={i},name="势力{i}",fullName="势力{i}",'
            f'color={{{r},{g},{b},255}},provinces={{{prov_str}}},capitalId={cap},'
            f'gold=1500,food=1200,armySize=5000,prestige=50,taxRate=2,stability=70,'
            f'traits={{"春秋"}},aiPersonality="{random.choice(["霸者","守成","求存","掠夺"])}",'
            f'diplomacyBonus=0,militaryPenalty=0}},')
    lines.append("}")

    out = os.path.join(ROOT, "scripts/data/WorldLabFactions.lua")
    open(out, "w", encoding="utf-8").write("\n".join(lines))
    print(f"已写出 {out}：{len(nonempty)} 国，共 {sum(len(p) for p in nonempty)} 省")


def hsv_to_rgb(h, s, v):
    c = v * s
    x = c * (1 - abs((h / 60) % 2 - 1))
    m = v - c
    if h < 60: r, g, b = c, x, 0
    elif h < 120: r, g, b = x, c, 0
    elif h < 180: r, g, b = 0, c, x
    elif h < 240: r, g, b = 0, x, c
    elif h < 300: r, g, b = x, 0, c
    else: r, g, b = c, 0, x
    return int((r + m) * 255), int((g + m) * 255), int((b + m) * 255)


if __name__ == "__main__":
    main()
