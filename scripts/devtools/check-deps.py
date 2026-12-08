import re
from pathlib import Path
from collections import defaultdict

# 脚本自身位置推导项目根，不写死绝对路径
root = Path(__file__).resolve().parents[1]
files = [p for p in root.rglob('*.lua') if 'tests' not in p.parts]
mod = {}
for p in files:
    # 模块名 = scripts 之后的部分，去 .lua，斜杠换点
    rel = str(p.relative_to(root))[:-4].replace('/', '.')
    mod[rel] = p

deps = defaultdict(set)
rev = defaultdict(set)
for name, p in mod.items():
    txt = p.read_text(encoding='utf-8', errors='ignore')
    for m in re.findall(r'require\("([^"]+)"\)', txt):
        m2 = m.replace('/', '.')
        if m2 in mod and m2 not in (name,):
            deps[name].add(m2)
            rev[m2].add(name)

print("模块总数:", len(mod), "| 有依赖关系的:", len(deps))
print()
print("=== 扇出最高（依赖最多模块）TOP 10 ===")
for n, d in sorted(deps.items(), key=lambda x: -len(x[1]))[:10]:
    print("  %-40s 依赖 %d 个" % (n, len(d)))
print()
print("=== 扇入最高（被最多模块依赖）TOP 10 ===")
for n, r in sorted(rev.items(), key=lambda x: -len(x[1]))[:10]:
    print("  %-40s 被 %d 个模块依赖" % (n, len(r)))
print()

seen = set(); cyc = []
def dfs(n, path):
    if n in path:
        cyc.append(path[path.index(n):] + [n]); return
    if n in seen: return
    seen.add(n)
    for m in deps[n]:
        dfs(m, path + [n])
for n in list(mod):
    dfs(n, [])
print("=== 循环依赖 ===")
print("  " + ("无" if not cyc else ""))
for c in cyc[:5]:
    print("  " + " -> ".join(c))
