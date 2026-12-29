#!/usr/bin/env python3
"""本地发布前自检：检查 .app 的架构、ad-hoc/Developer ID 签名状态与可选公证信息。

用法：
  python3 scripts/check-release.py build/MacXterm.app
  python3 scripts/check-release.py build/MacXterm.app --require-universal
退出码 0 表示基础自检通过（不代替正式签名/公证）；1 表示发现不符合要求项。
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path


def run(*cmd: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(list(cmd), capture_output=True, text=True)


def archs_of(path: Path) -> set[str]:
    result = run("lipo", "-archs", str(path))
    if result.returncode != 0:
        return set()
    return set(result.stdout.split())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--require-universal", action="store_true", help="要求主程序同时含 arm64 与 x86_64")
    parser.add_argument("--require-developer-id", action="store_true", help="要求非 ad-hoc 的 Developer ID 签名")
    parser.add_argument("--require-notarized", action="store_true", help="要求 stapler 校验通过")
    args = parser.parse_args()

    app = args.app.resolve()
    exe = app / "Contents/MacOS/MacXterm"
    if not exe.is_file():
        print(f"✗ 找不到主程序：{exe}")
        return 1
    problems: list[str] = []
    notes: list[str] = []

    verify = run("codesign", "--verify", "--deep", "--strict", str(app))
    if verify.returncode != 0:
        problems.append(f"codesign --verify 失败：{verify.stderr.strip()[:300]}")
    else:
        notes.append("codesign --verify --deep --strict 通过")

    archs = archs_of(exe)
    notes.append(f"主程序架构：{', '.join(sorted(archs)) or '未知'}")
    if args.require_universal and not {"arm64", "x86_64"} <= archs:
        problems.append("主程序不是 Universal（需同时含 arm64 与 x86_64）；请用 Universal FreeRDP 打包")

    info = run("codesign", "-dv", str(app))
    detail = info.stderr + info.stdout
    signature = "ad-hoc" if "Signature=adhoc" in detail else ("Developer ID" if "Authority=Developer ID Application" in detail else "未识别/未签名")
    notes.append(f"签名类型：{signature}")
    if args.require_developer_id and "Authority=Developer ID Application" not in detail:
        problems.append("未使用 Developer ID Application 正式签名（当前为 ad-hoc 或未签名）")

    if args.require_notarized:
        staple = run("xcrun", "stapler", "validate", str(app))
        if staple.returncode != 0:
            problems.append("未通过 stapler 公证校验（需要先 notarytool 提交并 staple）")
        else:
            notes.append("stapler validate 通过")

    freerdp_bin = app / "Contents/Resources/FreeRDP/bin"
    clients = [freerdp_bin / name for name in ("sdl-freerdp3", "sdl-freerdp", "xfreerdp3", "xfreerdp")
               if (freerdp_bin / name).is_file() and os.access(freerdp_bin / name, os.X_OK)]
    for client in clients:
        client_archs = archs_of(client)
        notes.append(f"内置 FreeRDP（{client.name}）架构：{', '.join(sorted(client_archs)) or '未知'}")
        if args.require_universal and not {"arm64", "x86_64"} <= client_archs:
            problems.append(f"内置 FreeRDP（{client.name}）不是 Universal；需用同时含 arm64/x86_64 的 FreeRDP 构建")
    if args.require_universal:
        for library in sorted((freerdp_bin.parent / "lib").glob("*.dylib")):
            if not {"arm64", "x86_64"} <= archs_of(library):
                problems.append(f"FreeRDP 依赖 {library.name} 不是 Universal")
    if freerdp_bin.is_dir() and not clients:
        problems.append("内置 FreeRDP 目录没有可用的客户端")
    elif not clients:
        notes.append("未内置 FreeRDP（仅 CLI 或按需使用系统安装）")

    for note in notes:
        print("•", note)
    for problem in problems:
        print("✗", problem)
    if problems:
        print(f"自检未通过（{len(problems)} 项）；详见 README 发布前检查")
        return 1
    print("✓ 基础自检通过（正式签名/公证仍需按发布要求单独完成）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
