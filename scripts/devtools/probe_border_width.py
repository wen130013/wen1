"""量出边界线在不同 zoom 下的实际屏幕宽度（像素）。

做法：取三张同位置、不同 zoom 的截图，沿一条水平扫描线统计深色边界像素的连续宽度。
"""
import glob
import os

import numpy as np
from PIL import Image

SHOTS = {
    0.6: "/tmp/shots/sel_z0.6.png",
    1.5: "/tmp/shots/sel_z1.5.png",
    3.0: "/tmp/shots/sel_z3.0.png",
}


def load(path):
    im = Image.open(path).convert("RGB")
    return np.asarray(im, dtype=np.int16)


def dark_runs(img, y, x0, x1, thresh=90):
    """沿 y 行扫描 x0..x1，返回连续"暗"像素段的长度列表。
    边界线是深灰（约 52,50,44）或金色（约 214,176,92）。"""
    row = img[y, x0:x1]
    lum = row.mean(axis=1)
    # 深色边界：亮度低于 thresh
    dark = lum < thresh
    runs = []
    cur = 0
    for v in dark:
        if v:
            cur += 1
        else:
            if cur > 0:
                runs.append(cur)
            cur = 0
    if cur > 0:
        runs.append(cur)
    return runs


def gold_runs(img, y, x0, x1):
    """统计金色像素段（R>170, G>140, B<140）"""
    row = img[y, x0:x1]
    r, g, b = row[:, 0], row[:, 1], row[:, 2]
    gold = (r > 170) & (g > 130) & (b < 150) & (b < g - 30)
    runs = []
    cur = 0
    for v in gold:
        if v:
            cur += 1
        else:
            if cur > 0:
                runs.append(cur)
            cur = 0
    if cur > 0:
        runs.append(cur)
    return runs


print("=== 边界线实际屏幕宽度（像素）===")
print("扫描：图像中间若干行，统计深色/金色连续段宽度\n")

for z in sorted(SHOTS):
    p = SHOTS[z]
    if not os.path.exists(p):
        print("缺图:", p)
        continue
    img = load(p)
    h, w, _ = img.shape
    dark_widths = []
    gold_widths = []
    for y in range(h // 3, h * 2 // 3, 17):
        dark_widths += dark_runs(img, y, 0, w)
        gold_widths += gold_runs(img, y, 0, w)

    def stat(name, arr):
        if not arr:
            print("  %-8s 无样本" % name)
            return
        a = np.array(arr)
        print("  %-8s 段数=%-5d 中位=%.1f px  均值=%.1f px  P90=%.1f px"
              % (name, len(a), np.median(a), a.mean(), np.percentile(a, 90)))

    print("zoom=%.1f  (%dx%d)" % (z, w, h))
    stat("深色边界", dark_widths)
    stat("金色边", gold_widths)
    print()
