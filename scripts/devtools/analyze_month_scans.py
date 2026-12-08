"""统计月结调用链里的全表遍历（递归展开调用图）。

识别两类：
  1. 直接遍历：pairs(gameState.provinces) / pairs(provinces) 等
  2. 间接：通过局部变量（如 local provinces = gs.provinces）
"""
import glob
import os
import re

ROOT = "/workspace"
SEARCH_DIRS = [
    "/workspace/scripts/systems", "/workspace/scripts/ai",
    "/workspace/scripts/data", "/workspace/scripts/core",
    "/workspace/mods",
]

# 遍历模式（尽量宽松）
PAT_PROV = [
    re.compile(r'for\s+[^)]*in\s+pairs\(\s*(?:gs|gameState)\.provinces'),
    re.compile(r'for\s+[^)]*in\s+ipairs\(\s*Provinces\.data'),
]
PAT_FAC = [
    re.compile(r'for\s+[^)]*in\s+pairs\(\s*(?:gs|gameState)\.factions'),
]
PAT_CHAR = [
    re.compile(r'for\s+[^)]*in\s+(?:pairs|ipairs)\(\s*\w+\.characters'),
    re.compile(r'for\s+[^)]*in\s+(?:pairs|ipairs)\(\s*charactersOf\('),
]


def index_files():
    """模块名 -> 文件路径"""
    out = {}
    for d in SEARCH_DIRS:
        for p in glob.glob(d + "/*.lua"):
            out[os.path.splitext(os.path.basename(p))[0]] = p
    return out


FILES = index_files()


def body_of(path, funcname):
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    pat = re.compile(r'^function\s+\w+[.:]' + re.escape(funcname) + r'\s*\(')
    start = None
    for i, ln in enumerate(lines):
        if pat.search(ln):
            start = i
            break
    if start is None:
        return None
    end = len(lines)
    for j in range(start + 1, len(lines)):
        if re.match(r'^function\s+\w+[.:]', lines[j]) or re.match(r'^local\s+function\s', lines[j]):
            end = j
            break
    return lines[start:end]


def count_in_text(text):
    np = sum(len(p.findall(text)) for p in PAT_PROV)
    nf = sum(len(p.findall(text)) for p in PAT_FAC)
    nc = sum(len(p.findall(text)) for p in PAT_CHAR)
    return np, nf, nc


def calls_in_text(text, selfmod):
    """找 text 里调用的其它模块函数"""
    out = set()
    for m in re.finditer(r'\b(\w+)\.(\w+)\s*\(', text):
        mod, fn = m.group(1), m.group(2)
        if mod == selfmod:
            continue
        if mod in FILES:
            out.add((mod, fn))
    # require("systems.X").fn(...)
    for m in re.finditer(r'require\("systems[./](\w+)"\)\.(\w+)\s*\(', text):
        if m.group(1) in FILES:
            out.add((m.group(1), m.group(2)))
    return out


MONTH_ENTRIES = [
    ("CharacterSystem", "processRegency"),
    ("PersonSuccession", "process"),
    ("CharacterSystem", "processMonthTraining"),
    ("CharacterSystem", "processMonthSchemes"),
    ("BuildingSystem", "processMonth"),
    ("MilitaryLedger", "buildIndex"),
    ("TaxDisposal", "settle"),
    ("QuotaSystem", "processMonth"),
    ("CommanderySystem", "regroup"),
    ("EconomySystem", "processMonth"),
    ("PersonAI", "processMonth"),
    ("WandererSystem", "processMonth"),
    ("ProvinceOrderSystem", "processMonth"),
    ("DiplomacySystem", "processMonthlyDiplomacy"),
    ("SimulationLOD", "beginMonth"),
    ("AIManager", "processAI"),
    ("MilitarySystem", "launchOffensive"),
    ("CoreSystem", "processMonthly"),
    ("EventSystem", "processMonthly"),
    ("StaggeredAI", "prepareMonth"),
]

visited = set()
rows = []
queue = list(MONTH_ENTRIES)

while queue:
    mod, fn = queue.pop(0)
    key = (mod, fn)
    if key in visited:
        continue
    visited.add(key)
    path = FILES.get(mod)
    if not path:
        continue
    body = body_of(path, fn)
    if not body:
        continue
    text = "\n".join(body)
    np, nf, nc = count_in_text(text)
    rows.append((mod, fn, np, nf, nc))
    for m2, f2 in calls_in_text(text, mod):
        if (m2, f2) not in visited:
            queue.append((m2, f2))

rows.sort(key=lambda r: -(r[2] * 10 + r[3] * 3 + r[4]))
print("=== 月结调用链（递归展开）的全表遍历 ===\n")
print("%-32s %-30s %5s %5s %6s" % ("模块", "函数", "省", "国", "人物表"))
print("-" * 82)
tp = tf = tc = 0
for mod, fn, np, nf, nc in rows:
    if np + nf + nc == 0:
        continue
    print("%-32s %-30s %5d %5d %6d" % (mod, fn, np, nf, nc))
    tp += np
    tf += nf
    tc += nc
print("-" * 82)
print("%-63s %5d %5d %6d" % ("合计（递归展开 %d 个函数）" % len(visited), tp, tf, tc))
print()
print("扫描成本估算（每省 ~0.02ms, 每国 ~0.1ms, 每人 ~0.005ms）:")
print("  省份扫描: %d 次 × 2457 = %d 次访问 ≈ %.1f ms" % (tp, tp * 2457, tp * 2457 * 0.02))
print("  国家扫描: %d 次 × 24   = %d 次访问 ≈ %.1f ms" % (tf, tf * 24, tf * 24 * 0.1))
