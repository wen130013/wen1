#!/usr/bin/env python3
"""版图演变动画：读 year_snapshots.json + 省份多边形，逐帧画图并拼成 GIF/MP4。

用法：
  python3 tools/viz_snapshots.py year_snapshots.json out.mp4
"""
import sys, re, glob, json, os
from PIL import Image, ImageDraw, ImageFont

# 中文字体（项目自带）
FONT_PATH = "/workspace/assets/Fonts/LXGWWenKai-Regular.ttf"
FONT = ImageFont.truetype(FONT_PATH, 15) if os.path.exists(FONT_PATH) else None

MAP = "eu4"          # 地图包
W, H = 1200, 700
# 裁剪视口（聚焦中国可玩区）。设 None = 全图。
#   实测 106 个有主省中心：x 3544..4116, y 1036..1862 → 留边距
CROP = (3380, 900, 4280, 2000)   # (x0, y0, x1, y1) 逻辑坐标


def load_provinces(pack):
    """解析省份多边形。"""
    provs = {}
    for f in glob.glob(f"scripts/data/mappacks/{pack}/Provinces_*.lua"):
        t = open(f, encoding="utf-8").read()
        # 宽松匹配：id + name 开头，中间任意，到 polygon 结束
        pat = r'\{id=(\d+),name="[^"]*".*?polygon=\{(.*?)\},(?:neighbors|lodLow)'
        for m in re.finditer(pat, t, re.S):
            pid = int(m.group(1))
            poly = [(int(a), int(b)) for a, b in re.findall(r"\{(-?\d+),(-?\d+)\}", m.group(2))]
            if len(poly) >= 3:
                provs[pid] = poly
    return provs


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else "year_snapshots.json"
    out = sys.argv[2] if len(sys.argv) > 2 else "territory.gif"

    # 引擎写文件会在末尾补 \x00，读的时候要剥掉
    raw = open(src, encoding="utf-8", errors="replace").read().rstrip("\x00").strip()
    data = json.loads(raw)
    factions = data["factions"]
    snaps = data["snapshots"]
    provs = load_provinces(MAP)
    print(f"省份 {len(provs)} | 势力 {len(factions)} | 快照 {len(snaps)} 帧")

    # 裁剪 → 缩放：把 CROP 区域映射到 W×H 画布
    if CROP:
        cx0, cy0, cx1, cy1 = CROP
        sc = min(W / (cx1 - cx0), H / (cy1 - cy0))
        ox, oy = cx0, cy0
    else:
        sc, ox, oy = 0.13, 0, 0

    def tx(x, y):
        return int((x - ox) * sc), int((y - oy) * sc)

    # 预计算缩放后多边形 + 中心点
    scaled = {pid: [tx(x, y) for x, y in poly] for pid, poly in provs.items()}
    centers = {}
    for pid, pts in scaled.items():
        xs = [p[0] for p in pts]; ys = [p[1] for p in pts]
        centers[pid] = (sum(xs) // len(xs), sum(ys) // len(ys))

    def stripe_fill(poly_pts, base_col, occ_col):
        """在被占省的多边形内画占领方颜色的斜条纹。"""
        mask = Image.new("L", (W, H), 0)
        ImageDraw.Draw(mask).polygon(poly_pts, fill=255)
        stripe = Image.new("RGB", (W, H), base_col)
        sd = ImageDraw.Draw(stripe)
        step = 14
        for k in range(-H, W + H, step):
            sd.line([(k, 0), (k + H, H)], fill=occ_col, width=6)
        img.paste(stripe, (0, 0), mask)

    def draw_swords(cx, cy):
        """交战标识：两把交叉的剑（WorldBox 风格）——剑刃+护手+剑柄，两把交叉成 X。"""
        L = 15          # 剑长（半长）
        for ang in (1, -1):     # 两把剑，方向相反
            # 剑刃：从左上到右下（或镜像）
            x0, y0 = cx - L * ang, cy - L
            x1, y1 = cx + L * ang, cy + L
            # 外描边（深色，保证任何底色上都看得清）
            d.line([(x0, y0), (x1, y1)], fill=(20, 18, 16), width=6)
            # 剑刃本体（亮银）
            d.line([(x0, y0), (x1, y1)], fill=(235, 235, 240), width=3)
            # 剑尖（靠近 x0,y0 那头画个小三角，示意尖端）
            d.polygon([(x0, y0), (x0 + 5 * ang, y0 + 1), (x0 + 1, y0 + 5 * ang)],
                      fill=(255, 255, 255), outline=(20, 18, 16))
            # 护手（靠近剑柄那头的横杠）
            hx, hy = cx + (L - 4) * ang, cy + (L - 4)
            d.line([(hx - 4, hy + 3 * ang), (hx + 4, hy - 3 * ang)], fill=(180, 140, 70), width=3)
            # 剑柄
            d.line([(hx, hy), (x1, y1)], fill=(120, 85, 45), width=4)

    frames = []
    for idx, snap in enumerate(snaps):
        img = Image.new("RGB", (W, H), (14, 18, 28))
        d = ImageDraw.Draw(img)
        owner = snap.get("owner", {})
        occupied = snap.get("occupied", {})
        battles = snap.get("battles", {})

        # ① 版图底色
        for pid, pts in scaled.items():
            fid = owner.get(str(pid))
            if fid:
                fc = factions.get(str(fid)) or {}
                col = fc.get("color") or [128, 128, 128, 255]
                d.polygon(pts, fill=(col[0], col[1], col[2]), outline=(25, 28, 36))
            else:
                d.polygon(pts, fill=(52, 56, 64), outline=(36, 40, 48))

        # ② 占领斜纹（被占省）
        for pid_s, occ_fid in occupied.items():
            pid = int(pid_s)
            if pid not in scaled:
                continue
            base = (60, 64, 72)
            ofid = owner.get(pid_s)
            if ofid:
                fc = factions.get(str(ofid)) or {}
                c = fc.get("color") or [128, 128, 128, 255]
                base = (c[0], c[1], c[2])
            occ_fc = factions.get(str(occ_fid)) or {}
            oc = occ_fc.get("color") or [255, 255, 255, 255]
            stripe_fill(scaled[pid], base, (oc[0], oc[1], oc[2]))

        # ③ 国家名（只标有主省的国名，放在该国中心）
        seen_fid = {}
        for pid, pts in scaled.items():
            fid = owner.get(str(pid))
            if fid and fid not in seen_fid:
                seen_fid[fid] = []
            if fid:
                seen_fid[fid].append(centers[pid])
        for fid, cps in seen_fid.items():
            if len(cps) < 2:
                continue
            cx = sum(c[0] for c in cps) // len(cps)
            cy = sum(c[1] for c in cps) // len(cps)
            fc = factions.get(str(fid)) or {}
            nm = fc.get("name", "")
            if nm and FONT:
                bbox = d.textbbox((0, 0), nm, font=FONT)
                tw_, th_ = bbox[2] - bbox[0], bbox[3] - bbox[1]
                d.text((cx - tw_ // 2, cy - th_ // 2), nm, fill=(255, 255, 255),
                       font=FONT, stroke_width=2, stroke_fill=(0, 0, 0))

        # ④ 交战双剑（放在战斗省中心）
        for pid_s in battles:
            pid = int(pid_s)
            if pid in centers:
                draw_swords(centers[pid][0], centers[pid][1])

        # 角标：年月
        label = f"{snap['year']} nian {snap['month']} yue"
        d.rectangle([6, 6, 190, 30], fill=(0, 0, 0))
        d.text((12, 11), label, fill=(255, 255, 255))
        frames.append(img)
        if idx % 30 == 0:
            print(f"  帧 {idx + 1}/{len(snaps)}")

    if out.endswith(".gif"):
        # GIF 只有 256 色，地图会糊 → 同时输出 PNG contact sheet 供检查
        frames[0].save(out, save_all=True, append_images=frames[1:], duration=300, loop=0)
        cols, rows, tw, th = 4, 3, 300, 175
        sheet = Image.new("RGB", (cols * tw, rows * th), (10, 10, 14))
        for i, im in enumerate(frames[:12]):
            sheet.paste(im.resize((tw, th)), ((i % cols) * tw, (i // cols) * th))
        sheet.save(out.replace(".gif", "-sheet.png"))
        print(f"GIF + contact sheet 已输出")
    else:
        # 交给 ffmpeg 编码
        tmp = "/workspace/screenshots/save-state/vizframes"
        os.makedirs(tmp, exist_ok=True)
        for i, im in enumerate(frames):
            im.save(f"{tmp}/f{i:04d}.png")
        os.system(f'ffmpeg -y -framerate 4 -i {tmp}/f%04d.png -pix_fmt yuv420p "{out}" 2>/dev/null')
    print(f"完成 → {out}")


if __name__ == "__main__":
    main()
