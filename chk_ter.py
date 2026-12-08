"""验证 terrain_shade.jpg 到底是什么：灰度明暗图，还是带颜色的地形底图。"""
import numpy as np
from PIL import Image

TER = '/workspace/assets/image/eu4/terrain_shade.jpg'
t = Image.open(TER).convert('RGB')
print("尺寸:", t.size)
a = np.asarray(t).astype(np.int32)
r, g, b = a[:, :, 0], a[:, :, 1], a[:, :, 2]

print("全图 R/G/B 均值:", r.mean().round(1), g.mean().round(1), b.mean().round(1))
print("R==G==B 的像素占比(灰度): %.1f%%" % ((np.abs(r - g) < 6) & (np.abs(g - b) < 6)).mean() * 100)

# 采样几个已知位置
pts = {
    '太平洋中部(海)': (1500, 2500),
    '中国内陆(陆)': (3000, 1800),
    '大西洋(海)': (900, 1900),
    '撒哈拉(陆)': (1200, 2000),
    '日本海(海)': (4300, 1500),
    '朝鲜半岛(陆)': (4250, 1250),
}
for name, (x, y) in pts.items():
    print("%-16s 像素 %s" % (name, tuple(int(v) for v in a[y, x])))
