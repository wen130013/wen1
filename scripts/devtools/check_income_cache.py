#!/usr/bin/env python3
"""省收入缓存回归：缓存开 / 缓存关 各跑一次 14 月基准，比对最终世界状态。

判据（用户定义）：缓存开关两种跑法，最终国库 / 粮食 / 人口必须完全相等。
不相等说明某个“会改变收入输入”的写入没有通知缓存失效。

用法：
    python3 scripts/devtools/check_income_cache.py
    python3 scripts/devtools/check_income_cache.py --months 14 --frames 6000

注意：两次运行是串行的，避免并发抢占 CPU 影响帧数准备度。
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
RUNTIME = ROOT / ".cli" / "UrhoXRuntime"
OUT = ROOT / "screenshots" / "cache-audit"


def run_once(label: str, cache_on: bool, months: int, frames: int) -> dict:
    OUT.mkdir(parents=True, exist_ok=True)
    log = OUT / f"regress-{label}.log"
    report = OUT / f"regress-{label}.json"
    env = dict(os.environ)
    env.update({
        "SHOT_MODE": "1",
        "MONTH_BENCH_MONTHS": str(months),
        "MONTH_BENCH_SEED": "20261031",
        "MONTH_BENCH_SLICED": "1",
        "MONTH_BENCH_DIRECT_PEOPLE": "1",
        "MONTH_BENCH_FOG": "0",
        "HTTP_PROXY": "http://127.0.0.1:1080",
        "HTTPS_PROXY": "http://127.0.0.1:1080",
    })
    if cache_on:
        env.pop("MONTH_BENCH_INCOME_CACHE", None)
    else:
        env["MONTH_BENCH_INCOME_CACHE"] = "0"

    cmd = [
        str(RUNTIME), "tests/MonthPerfBenchmark.lua",
        f"-tapcode_dir={ROOT}", "-tool_mode", "-graphicsheadless",
        "-validate", f"-validate-frames={frames}", "-validate-timeout=180",
        f"-validate-output={report}",
    ]
    with log.open("w") as fh:
        subprocess.run(cmd, env=env, stdout=fh, stderr=subprocess.STDOUT, timeout=300)

    for line in log.read_text(errors="ignore").splitlines():
        if "[MonthBench] SUMMARY " in line:
            data = json.loads(line.split(" SUMMARY ", 1)[1])
            state = data["samples"][-1]["state"]
            return {"gold": state["gold"], "food": state["food"],
                    "population": state["population"], "log": str(log)}
    raise SystemExit(f"[cache-check] {label} 未产生 SUMMARY，见 {log}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--months", type=int, default=14)
    ap.add_argument("--frames", type=int, default=6000)
    args = ap.parse_args()

    if not RUNTIME.exists():
        print(f"[cache-check] 缺少运行时：{RUNTIME}")
        return 2

    on = run_once("on", True, args.months, args.frames)
    off = run_once("off", False, args.months, args.frames)

    keys = ("gold", "food", "population")
    same = all(on[k] == off[k] for k in keys)

    print(f"[cache-check] 缓存开： gold={on['gold']!r} food={on['food']!r} pop={on['population']!r}")
    print(f"[cache-check] 缓存关： gold={off['gold']!r} food={off['food']!r} pop={off['population']!r}")
    if same:
        print("[cache-check] PASS：缓存开关结果完全一致")
        return 0
    for k in keys:
        if on[k] != off[k]:
            print(f"[cache-check] DIFF {k}: {on[k]!r} vs {off[k]!r}")
    print("[cache-check] FAIL：缓存改变了世界结果，说明有收入输入变化未通知失效")
    return 1


if __name__ == "__main__":
    sys.exit(main())
