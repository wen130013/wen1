"""验证：用 MAP_HANDOFF 的权威公式采样高程，能否与 province_id 对齐。

权威公式（文档）：
  x = ((lon + 180) / 360 * 1200 - CROP_X0) * 8      CROP_X0 = 495
  y = (78.54 - lat) * 3.981 * 8

反解：给定 eu4 图上的像素 (px, py)，求经纬度
  lon = ((px/8 + CROP_X0) / 1200) * 360 - 180
  lat = 78.54 - py/8/3.981
"""
import numpy as np
from PIL import Image

W, H = 5640, 3840
CROP_X0 = 495.0
SCALE = 8.0
PX_PER_DEG = 3.981
LAT_N = 78.54

# eu4 图每像素对应的经纬度
lon0 = ((0 / SCALE + CROP_X0) / 1200.0) * 360.0 - 180.0
lon1 = ((W / SCALE + CROP_X0) / 1200.0) * 360.0 - 180.0
lat0 = LAT_N - 0 / SCALE / PX_PER_DEG
lat1 = LAT_N - H / SCALE / PX_PER_DEG
print("eu4 图经纬度范围: lon %.2f .. %.2f (跨度 %.2f)" % (lon0, lon1, lon1 - lon0))
print("                  lat %.2f .. %.2f (跨度 %.2f)" % (lat0, lat1, lat0 - lat1))

e = np.load('work_tmp/terr/elev_9600.npy', mmap_mode='r')
EH, EW = e.shape
print("\nelev_9600: %d x %d" % (EW, EH))

# 假设 elev_9600 覆盖全球 360 度经度、某纬度范围
# 先假设它也是 lat 78.54..-42.03？ 用文档的 world 包对照：
#   world = 9600/360 = 26.67 px/度  纬度同样 26.67 -> 3840/26.67 = 144 度
#   但我们要验证的是它到底覆盖什么范围
ELON0, ELON1 = -180.0, 180.0
for ELAT0, ELAT1 in [(85.0, -59.0), (90.0, -54.0), (84.0, -60.0), (83.0, -61.0)]:
    dy = (ELAT0 - ELAT1) / EH
    dx = (ELON1 - ELON0) / EW
    print("假设 lat %.1f..%.1f (%.3f 度/像素), lon 跨度 %.3f 度/像素" % (ELAT0, ELAT1, dy, dx))
