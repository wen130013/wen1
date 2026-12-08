"""做位移搜索：如果省份图和地形图只是平移错位，找到最佳偏移量。

对地形图取"明显是海"的区域做参考（远海一定是海），
然后比较不同偏移下两个陆地掩膜的重合度。

更稳的做法：直接看两张降采样图的边缘，用互相关找位移。
"""
import numpy as np
from PIL import Image

SCALE = 8  # 降采样倍率

ids = np.asarray(Image.open('/workspace/assets/image/eu4/province_id.png').convert('RGB')).astype(np.int32)
H, W, _ = ids.shape
land_p = ((ids[:, :, 1] * 256 + ids[:, :, 2]) > 0).astype(np.float32)

ter = Image.open('/workspace/assets/image/eu4/terrain_shade.jpg').convert('L')
if ter.size != (W, H):
    ter = ter.resize((W, H), Image.LANCZOS)
t = np.asarray(ter).astype(np.float32)

h, w = H // SCALE, W // SCALE
lp = land_p[:h*SCALE, :w*SCALE].reshape(h, SCALE, w, SCALE).mean(axis=(1, 3))
tt = t[:h*SCALE, :w*SCALE].reshape(h, SCALE, w, SCALE).mean(axis=(1, 3))

# 地形的灰度在陆地/海洋差异不明显，改用「与远离陆地的标准海洋灰度的差」作为陆地权重
# 取省份图海区的灰度均值作为"海洋灰度"
sea_mask_small = lp < 0.05
sea_gray = tt[sea_mask_small].mean() if sea_mask_small.any() else tt.mean()
print("参考海洋灰度: %.1f" % sea_gray)
lt = np.abs(tt - sea_gray).astype(np.float32)
lt = (lt - lt.min()) / max(1e-6, lt.max() - lt.min())

best = None
for dy in range(-6, 7):
    for dx in range(-6, 7):
        a = lp[max(0, dy):h + min(0, dy), max(0, dx):w + min(0, dx)]
        b = lt[max(0, -dy):h + min(0, -dy), max(0, -dx):w + min(0, -dx)]
        if a.size < 100:
            continue
        score = float((a * b).sum() / max(1e-6, a.sum()))
        if best is None or score > best[0]:
            best = (score, dx, dy)

print("最佳偏移(降采样后): dx=%d dy=%d  score=%.4f  (即原图 %d, %d 像素)" % (
    best[1], best[2], best[0], best[1] * SCALE, best[2] * SCALE))
print("(0,0) 的得分: %.4f" % float(
    (lp * lt).sum() / max(1e-6, lp.sum())))
