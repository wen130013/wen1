#!/usr/bin/env python3
"""生成模组接口清单（只读分析，输出 Markdown）"""
import os
import re
import json
from collections import defaultdict

ROOT = '/workspace/scripts'

# 已拆分的模组 → 对应系统模块
MODULES = {
    '100004 科技树': ['TechSystem'],
    '100006 阴谋': ['Interactions', 'CovertActions', 'CovertSystem'],
    '100007 人物与官制': ['CharacterSystem', 'FamilySystem', 'FamilyActions',
                          'PersonAI', 'PersonSuccession', 'AssessmentSystem',
                          'CommanderySystem', 'LocalFinance',
                          'WandererSystem', 'WandererWork', 'WandererHost',
                          'WandererTravel', 'WandererTrade', 'WandererService',
                          'WandererRaid', 'WandererFound'],
    '100008 变法与国策': ['PolicySystem'],
    '100009 建筑与营造': ['BuildingSystem'],
    '100012 历史事件': ['EventSystem'],
    '100013 治安与民心': ['ProvinceOrderSystem', 'MoodRevoltSystem'],
    '100015 外交与联盟': ['DiplomacySystem'],
}

def find_module_file(name):
    for sub in ('systems', 'map', 'ui', 'core', 'ai', 'save', 'data'):
        p = os.path.join(ROOT, sub, name + '.lua')
        if os.path.exists(p):
            return p
    return None

def public_funcs(path):
    """提取模块对外函数（形如 function X.y(...)）"""
    out = []
    with open(path, encoding='utf-8') as f:
        src = f.read()
    for m in re.finditer(r'^function\s+([A-Za-z_]\w*)\.([A-Za-z_]\w*)\s*\(([^)]*)\)', src, re.M):
        out.append((m.group(2), m.group(3).strip()))
    if not out:
        # 有的模块用 M.xxx
        for m in re.finditer(r'^function\s+M\.([A-Za-z_]\w*)\s*\(([^)]*)\)', src, re.M):
            out.append((m.group(1), m.group(2).strip()))
    return out

def callers_of(name):
    """统计生产代码里引用该模块的文件"""
    hits = []
    pat = re.compile(r'require\(\s*["\'](?:[\w.]*\.)?' + re.escape(name) + r'["\']')
    for dirpath, _, files in os.walk(ROOT):
        rel = os.path.relpath(dirpath, ROOT)
        if rel.split(os.sep)[0] in ('tests', 'dev'):
            continue
        for fn in files:
            if not fn.endswith('.lua'):
                continue
            p = os.path.join(dirpath, fn)
            try:
                with open(p, encoding='utf-8') as f:
                    src = f.read()
            except Exception:
                continue
            if pat.search(src):
                hits.append(os.path.relpath(p, ROOT).replace(os.sep, '/'))
    return sorted(hits)

print('# 模组接口清单')
print()
print('> 自动生成，用于第二阶段「接口层整修」。')
print('> 生成脚本：`scripts/devtools/gen_interface_list.py`')
print()

total_mod = 0
total_fn = 0
for mod_name, systems in MODULES.items():
    print('## ' + mod_name)
    print()
    for sysname in systems:
        path = find_module_file(sysname)
        if not path:
            print('- `%s` —— **文件不存在**' % sysname)
            continue
        funcs = public_funcs(path)
        callers = callers_of(sysname)
        lines = sum(1 for _ in open(path, encoding='utf-8'))
        print('### `%s`（%d 行，%d 个对外函数，被 %d 个文件引用）'
              % (sysname, lines, len(funcs), len(callers)))
        print()
        if funcs:
            print('**对外函数**：')
            print()
            print('| 函数 | 参数 |')
            print('|---|---|')
            for fn, args in funcs:
                print('| `%s` | `%s` |' % (fn, args.replace('|', '\\|')))
            print()
        if callers:
            print('**调用方**：' + '、'.join('`%s`' % c for c in callers[:20])
                  + ('…等 %d 个' % len(callers) if len(callers) > 20 else ''))
            print()
        total_fn += len(funcs)
    total_mod += 1

print('---')
print()
print('**合计**：%d 个模组，%d 个对外函数' % (total_mod, total_fn))
