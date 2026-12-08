"""查「不咸山」这个省的实际情况。"""
import re
import numpy as np
from PIL import Image

src = open('/workspace/scripts/data/mappacks/eu4/Provinces_1.lua', encoding='utf-8').read()
for f in range(2, 6):
    src += open('/workspace/scripts/data/mappacks/eu4/Provinces_%d.lua' % f, encoding='utf-8').read()

# 找名字含"不咸山"的省
for m in re.finditer(r'\{id=(\d+),name="([^"]*)"', src):
    if '不咸山' in m.group(2):
        print("找到:", m.group(1), m.group(2))
        pid = int(m.group(1))
        break
else:
    print("未找到「不咸山」，列出所有含'山'的省名：")
    names = re.findall(r'\{id=(\d+),name="([^"]*)"', src)
    for pid, nm in names:
        if '山' in nm:
            print("  ", pid, nm)
    raise SystemExit

# 该省的面积与形状
ids = np.asarray(Image.open('/workspace/assets/image/eu4/province_id.png').convert('RGB')).astype(np.int32)
idmap = ids[:, :, 1] * 256 + ids[:, :, 2]
m = (idmap == pid)
ys, xs = np.where(m)
print("面积:", int(m.sum()), "像素")
print("包围盒: x %d-%d (宽 %d), y %d-%d (高 %d)" % (
    xs.min(), xs.max(), xs.max() - xs.min() + 1,
    ys.min(), ys.max(), ys.max() - ys.min() + 1))
print("长宽比: %.2f" % ((ys.max() - ys.min() + 1) / max(1, xs.max() - xs.min() + 1)))

area_all = np.bincount(idmap.ravel(), minlength=2458)
sizes = area_all[1:]
sizes = sizes[sizes > 0]
rank = int((sizes < m.sum()).sum()) + 1
print("面积排名: 第 %d 小 / 共 %d" % (rank, len(sizes)))
