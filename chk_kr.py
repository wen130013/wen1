from PIL import Image

im = Image.open('/workspace/screenshots/kr.png').convert('RGB')
print("size:", im.size)
px = im.load()
w, h = im.size
for y in (400, 700, 1000):
    transitions = []
    prev = None
    for x in range(150, w - 1):
        c = px[x, y]
        is_sea = c[2] > c[0] + 20
        if prev is None or is_sea != prev:
            transitions.append((x, 'SEA' if is_sea else 'LAND', c))
        prev = is_sea
    print("y=%d:" % y, transitions[:8])
