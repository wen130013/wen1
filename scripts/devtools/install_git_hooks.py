#!/usr/bin/env python3
"""安装本仓库的 git 钩子（幂等，可重复运行）。

用法：
    python3 scripts/devtools/install_git_hooks.py
"""
from __future__ import annotations

import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]


def main() -> int:
    git_dir = subprocess.run(["git", "rev-parse", "--git-dir"], cwd=ROOT,
                             capture_output=True, text=True, timeout=30).stdout.strip()
    if not git_dir:
        print("[hooks] 不是 git 仓库")
        return 2
    hooks_dir = (ROOT / git_dir / "hooks").resolve()
    hooks_dir.mkdir(parents=True, exist_ok=True)
    src = ROOT / "scripts" / "devtools" / "git-hooks" / "pre-commit"
    dst = hooks_dir / "pre-commit"
    shutil.copyfile(src, dst)
    dst.chmod(0o755)
    print(f"[hooks] 已安装 pre-commit → {dst}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
