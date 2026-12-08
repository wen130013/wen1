"""列出所有全表遍历及其所在函数（不做调用链推断，只列事实）。"""
import glob
import os
import re

DIRS = ["/workspace/scripts/systems", "/workspace/scripts/ai",
        "/workspace/scripts/data", "/workspace/scripts/core", "/workspace/mods"]

PATTERNS = {
    "省份": [
        re.compile(r'for\s+[^)]*in\s+pairs\(\s*(?:gs|gameState)\.provinces'),
        re.compile(r'for\s+[^)]*in\s+pairs\(\s*provinces\b'),
        re.compile(r'for\s+[^)]*in\s+ipairs\(\s*Provinces\.data'),
    ],
    "国家": [
        re.compile(r'for\s+[^)]*in\s+pairs\(\s*(?:gs|gameState)\.factions'),
        re.compile(r'for\s+[^)]*in\s+pairs\(\s*factions\b'),
    ],
    "人物": [
        re.compile(r'for\s+[^)]*in\s+(?:pairs|ipairs)\(\s*\w+\.characters'),
        re.compile(r'for\s+[^)]*in\s+(?:pairs|ipairs)\(\s*charactersOf\('),
    ],
}

results = []
for d in DIRS:
    for path in glob.glob(d + "/*.lua"):
        fname = os.path.basename(path)
        lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
        curfunc = "(顶层)"
        for i, ln in enumerate(lines, 1):
            m = re.match(r'^function\s+(\w+)[.:](\w+)', ln)
            if m:
                curfunc = "%s.%s" % (m.group(1), m.group(2))
            m2 = re.match(r'^local\s+function\s+(\w+)', ln)
            if m2:
                curfunc = "local " + m2.group(1)
            for kind, pats in PATTERNS.items():
                for p in pats:
                    if p.search(ln):
                        results.append((kind, fname, i, curfunc))
                        break

by_kind = {}
for kind, fname, line, fn in results:
    by_kind.setdefault(kind, []).append((fname, line, fn))

for kind in ("省份", "国家", "人物"):
    items = by_kind.get(kind, [])
    print("\n=== %s遍历：共 %d 处 ===" % (kind, len(items)))
    per_file = {}
    for fname, line, fn in items:
        per_file.setdefault(fname, []).append((line, fn))
    for fname in sorted(per_file, key=lambda f: -len(per_file[f])):
        entries = per_file[fname]
        print("\n  %s  (%d 处)" % (fname, len(entries)))
        for line, fn in entries[:12]:
            print("      L%-5d  %s" % (line, fn))
        if len(entries) > 12:
            print("      ... 还有 %d 处" % (len(entries) - 12))
