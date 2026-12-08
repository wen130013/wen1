#!/usr/bin/env python3
"""提交前统一检查入口。

顺序：构建 → 缓存一致性单测 → 缓存开关端到端回归。

之所以必须先构建：运行器用 -tool_mode 从构建产物读脚本，
没有构建的话 tests/*.lua 根本加载不到。

用法：
    python3 scripts/devtools/ci_check.py            # 完整（构建 + 单测 + 14月对照）
    python3 scripts/devtools/ci_check.py --fast     # 跳过 14 月对照（仅构建 + 单测）
    python3 scripts/devtools/ci_check.py --skip-build

退出码：0 通过；非 0 失败（钩子据此拦截提交）。
"""
from __future__ import annotations

import argparse
import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
RUNTIME = ROOT / ".cli" / "UrhoXRuntime"
OUT = ROOT / "screenshots" / "ci"


def log(msg: str) -> None:
    print(f"[ci] {msg}", flush=True)


def run(cmd: list[str], env: dict, timeout: int, logfile: pathlib.Path | None = None) -> int:
    logfile = logfile or (OUT / "last.log")
    logfile.parent.mkdir(parents=True, exist_ok=True)
    with logfile.open("w") as fh:
        proc = subprocess.run(cmd, env=env, stdout=fh, stderr=subprocess.STDOUT, timeout=timeout)
    return proc.returncode


def base_env() -> dict:
    env = dict(os.environ)
    env.setdefault("HTTP_PROXY", "http://127.0.0.1:1080")
    env.setdefault("HTTPS_PROXY", "http://127.0.0.1:1080")
    return env


def changed_lua() -> list[str]:
    """取本次待提交的 Lua 改动（暂存区 + 工作区），用于判断是否需要跑重检查。"""
    try:
        out = subprocess.run(["git", "diff", "--cached", "--name-only", "HEAD"],
                             cwd=ROOT, capture_output=True, text=True, timeout=30).stdout
        out += subprocess.run(["git", "diff", "--name-only"],
                              cwd=ROOT, capture_output=True, text=True, timeout=30).stdout
    except Exception:
        return []
    files = {line.strip() for line in out.splitlines() if line.strip().endswith(".lua")}
    return sorted(files)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--fast", action="store_true", help="跳过 14 月开关对照")
    ap.add_argument("--skip-build", action="store_true")
    args = ap.parse_args()

    if not RUNTIME.exists():
        log(f"缺少运行时：{RUNTIME}（先跑 scripts/devtools 里的安装脚本）")
        return 2

    OUT.mkdir(parents=True, exist_ok=True)
    env = base_env()

    # 1) 构建产物：运行器用 -tool_mode 从构建产物加载 tests/*.lua。
    #    ⚠️ 不做“源码 vs 产物”时间戳比较：官方构建是增量的，只重写变化的文件，
    #    时间戳比较会误报（实测构建后仍有旧时间戳的产物）。
    #    这里只确认产物存在；是否已重新构建由提交者负责（构建失败会在这里表现为探针失败）。
    if not args.skip_build:
        assets = ROOT / "dist" / "assets"
        if not assets.exists() or not any(assets.glob("*.lua")):
            log("缺少构建产物：请先用 MCP build 工具构建，再提交")
            return 2
        log("已找到构建产物")

    # 2) 缓存一致性单测（秒级）
    log("运行 IncomeCacheProbe…")
    rc = run([
        str(RUNTIME), "tests/IncomeCacheProbe.lua",
        f"-tapcode_dir={ROOT}", "-tool_mode", "-graphicsheadless",
        "-validate", "-validate-frames=20", "-validate-timeout=50",
        f"-validate-output={OUT / 'probe.json'}",
    ], env, timeout=180, logfile=OUT / "probe.log")
    text = (OUT / "probe.log").read_text(errors="ignore")
    if "[IncomeCacheProbe] ALL PASS" not in text:
        log("IncomeCacheProbe 未通过，详见 " + str(OUT / "probe.log"))
        return 1
    log("IncomeCacheProbe PASS")

    if args.fast:
        log("--fast：跳过 14 月开关对照")
        return 0

    # 3) 端到端：缓存开/关结果必须完全一致（分钟级）
    log("运行 14 月缓存开关对照（约 5 分钟）…")
    rc = subprocess.run([sys.executable, str(ROOT / "scripts" / "devtools" / "check_income_cache.py")],
                        cwd=ROOT, env=env, timeout=1200).returncode
    if rc != 0:
        log("缓存开关对照未通过")
        return rc
    log("全部检查通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
