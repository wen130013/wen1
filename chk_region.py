"""精确对比若干区域的陆地覆盖：地形底图 vs 省份图。

地形底图的海判据：eu4 地形图的海洋是低饱和的蓝灰色，
陆地是绿/黄/棕（R 与 G 接近或 R>G，且 B 不是主导）。
这里改用更稳的判据：把地形图转 HSV，海洋的饱和度低且色相在蓝区。
"""
import numpy as np
from PIL import Image

ID = '/workspace/assets/image/eu4/province_id.png'
TER = '/workspace/assets/image/eu4/terrain_shade.jpg'

ids = np.asarray(Image.open(ID).convert('RGB')).astype(np.int32)
H, W, _ = ids.shape
land_prov = (ids[:, :, 1] * 256 + ids[:, :, 2]) > 0

ter = Image.open(TER).convert('RGB')
if ter.size != (W, H):
    ter = ter.resize((W, H), Image.LANCZOS)
hsv = np.asarray(ter.convert('HSV')).astype(np.int32)
h, s, v = hsv[:, :, 0], hsv[:, :, 1], hsv[:, :, 2]

# 海洋：色相在蓝区(~170 in PIL 0-255 scale => 约 240deg) 且饱和度不低
# 先看海洋真实取值
print("采样海洋像素 HSV:")
for name, (x, y) in {'太平洋': (2000, 2600), '大西洋': (800, 1800), '印度洋': (3200, 2600)}.items():
    print("  %-6s H=%d S=%d V=%d" % (name, h[y, x], s[y, x], v[y, x]))
print("采样陆地像素 HSV:")
for name, (x, y) in {'撒哈拉': (1200, 2000), '西伯利亚': (3600, 900), '中国': (3100, 1700)}.items():
    print("  %-6s H=%d S=%d V=%d" % (name, h[y, x], s[y, x], v[y, x]))

# 海洋判据：蓝青色相 (PIL 0-255, 蓝色约 140-180)，且饱和度适中以上
sea_ter = ((h >= 130) & (h <= 185) & (s >= 40) & (v >= 100))
land_ter = ~sea_ter

print("\n地形图判海占比: %.1f%%" % (sea_ter.mean() * 100))
print("省份图陆占比:   %.1f%%" % (land_prov.mean() * 100))

# 分区域统计
regions = {
    '朝鲜半岛': (4180, 1120, 4360, 1330),
    '日本列岛': (4380, 1150, 4620, 1420),
    '中国东部': (3050, 1450, 3400, 1750),
    '印度':     (3150, 1750, 3500, 2050),
}
print("\n%-10s %10s %10s %10s %10s" % ("区域", "地形陆%", "省份陆%", "地形陆但无省%", "省份有但地形海%"))
for name, (x0, y0, x1, y1) in regions.items():
    lt = land_ter[y0:y1, x0:x1]
    lp = land_prov[y0:y1, x0:x1]
    tot = lt.size
    a = lt.mean() * 100
    b = lp.mean() * 100
    c = (lt & ~lp).sum() * 100.0 / tot
    d = (lp & ~lt).sum() * 100.0 / tot
    print("%-10s %9.1f%% %9.1f%% %13.1f%% %16.1f%%" % (name, a, b, c, d))
