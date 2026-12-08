"""精确求 elev_9600 → eu4 图的映射参数。

搜索仿射变换 ri = a * p_row + b，使 elev>0 与 province 陆地的 Jaccard 最大。
这是最直接的解法：不管源数据是什么投影，找到能对上的映射即可。
"""
import numpy as np
from PIL import Image

W, H = 5640, 3840
ids = np.asarray(Image.open('/workspace/assets/image/eu4/province_id.png').convert('RGB')).astype(np.int32)
land_p = (ids[:, :, 1] * 256 + ids[:, :, 2]) > 0

e = np.load('/workspace/work_tmp/terr/elev_9600.npy', mmap_mode='r')
EH, EW = e.shape

S = 8
hh, ww = H // S, W // S
lp = land_p[::S, ::S]

# 水平方向：eu4 图从经度 -31.5 开始，宽 211.5°
LON0 = -31.5
DEG_X = 211.50 / W
p_lon = LON0 + (np.arange(ww) * S) * DEG_X
ci = np.clip(((p_lon + 180.0) / (360.0 / EW)).astype(np.int32), 0, EW - 1)

rows = (np.arange(hh) * S).astype(np.float64)

best = None
for a in np.arange(0.85, 1.20, 0.01):
    for b in np.arange(-600, 601, 20):
        ri = np.clip((a * rows + b).astype(np.int32), 0, EH - 1)
        sub = np.asarray(e[np.ix_(ri, ci)])
        lt = sub > 0
        inter = float((lt & lp).sum())
        union = float((lt | lp).sum())
        j = inter / max(1.0, union)
        if best is None or j > best[2]:
            best = (a, b, j)

print("粗搜最佳: a=%.3f b=%.0f Jaccard=%.4f" % best)

# 细化
a0, b0 = best[0], best[1]
best2 = None
for a in np.arange(a0 - 0.02, a0 + 0.021, 0.002):
    for b in np.arange(b0 - 30, b0 + 31, 2):
        ri = np.clip((a * rows + b).astype(np.int32), 0, EH - 1)
        sub = np.asarray(e[np.ix_(ri, ci)])
        lt = sub > 0
        inter = float((lt & lp).sum())
        union = float((lt | lp).sum())
        j = inter / max(1.0, union)
        if best2 is None or j > best2[2]:
            best2 = (a, b, j)

print("细搜最佳: a=%.4f b=%.1f Jaccard=%.4f" % best2)
print("\n对照：当前脚本用的是 a=1.0, b=0")
a, b = best2[0], best2[1]
ri = np.clip((a * rows + b).astype(np.int32), 0, EH - 1)
sub = np.asarray(e[np.ix_(ri, ci)])
lt = sub > 0
inter = float((lt & lp).sum()); union = float((lt | lp).sum())
print("当前 a=1,b=0 的 Jaccard: %.4f" % (inter / max(1.0, union)))
