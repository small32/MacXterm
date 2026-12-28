#!/usr/bin/env python3
"""把 MacXterm 与 FreeRDP 及其依赖打包成可独立分发的 .app。

用法：
  python3 scripts/bundle-app.py --freerdp-prefix "$(brew --prefix freerdp)" --app build/MacXterm.app
  python3 scripts/bundle-app.py --freerdp-prefix /path/to/unpacked/prefix --freerdp-only --force

只复制 Mach-O 依赖与 FreeRDP 数据目录，不接触凭据、钥匙串或系统信任。
"""
import argparse
import os
import plistlib
import shutil
import subprocess as sp
import sys
from collections import deque
from pathlib import Path

NAMES = ("sdl-freerdp3", "sdl-freerdp", "xfreerdp3", "xfreerdp")
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")


def run(*args):
    sp.run([str(a) for a in args], check=True)


def install_names(path):
    out = sp.run(["otool", "-L", str(path)], check=True, capture_output=True, text=True).stdout
    return [line.strip().split(" (compatibility version")[0]
            for line in out.splitlines()[1:] if line.strip()]


def rpaths(path):
    out = sp.run(["otool", "-l", str(path)], check=True, capture_output=True, text=True).stdout
    return [line.strip().split(" ", 1)[1].split(" (")[0]
            for line in out.splitlines() if line.strip().startswith("path ")]


def resolve(name, owner, owner_rpaths):
    if name.startswith("@rpath/"):
        suffix = name[len("@rpath/"):]
        for rpath in owner_rpaths:
            base = rpath.replace("@loader_path", str(owner.parent))
            candidate = (Path(base) / suffix).resolve()
            if candidate.is_file():
                return candidate
        raise RuntimeError(f"未解析的 @rpath 依赖：{name}（来自 {owner}）")
    if name.startswith("@loader_path/"):
        return (owner.parent / name[len("@loader_path/"):]).resolve()
    if name.startswith("@executable_path/"):
        raise RuntimeError(f"未支持的 @executable_path 依赖：{name}")
    resolved = Path(name).resolve()
    if not resolved.is_file():
        raise RuntimeError(f"依赖不存在：{name}")
    return resolved


def find_client(prefix):
    for bin_dir in (prefix / "bin", prefix / "opt/freerdp/bin"):
        for name in NAMES:
            candidate = bin_dir / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return candidate
    raise RuntimeError(f"在 {prefix} 中找不到 FreeRDP 客户端")


def collect_dependencies(client):
    seen = {}  # realpath -> basename
    edges = {}  # realpath -> [(install_name, target_basename)]
    queue = deque([client.resolve()])
    while queue:
        owner = queue.popleft()
        owner_rpaths = rpaths(owner)
        deps = []
        for name in install_names(owner):
            if name.startswith(SYSTEM_PREFIXES):
                continue
            target = resolve(name, owner, owner_rpaths)
            key = str(target)
            if key not in seen:
                seen[key] = target.name
                queue.append(target)
            deps.append((name, target.name))
        edges[owner.name] = deps
    duplicates = {}
    for path, basename in seen.items():
        duplicates.setdefault(basename, []).append(path)
    conflicts = {k: v for k, v in duplicates.items() if len(v) > 1}
    if client.name in duplicates:
        conflicts[client.name] = duplicates[client.name] + ["客户端自身"]
    if conflicts:
        raise RuntimeError(f"依赖 basename 冲突：{conflicts}")
    return seen, edges


def find_share(prefix):
    candidates = [prefix / "opt/freerdp/share/freerdp", prefix / "share/freerdp"]
    candidates += sorted((prefix / "Cellar/freerdp").glob("*/share/freerdp"))
    for path in candidates:
        if path.is_dir():
            return path
    return None


def rewrite(path, is_dylib, basename, edges):
    if is_dylib:
        run("install_name_tool", "-id", "@loader_path/" + basename, path)
    for old, target in edges.get(basename, []):
        new = "@loader_path/" + target if is_dylib else "@loader_path/../lib/" + target
        run("install_name_tool", "-change", old, new, path)
    for old in rpaths(path):
        run("install_name_tool", "-delete_rpath", old, path)
    run("codesign", "--force", "--sign", "-", "--timestamp=none", path)


def verify(client, lib_dir):
    for name in install_names(client):
        if name.startswith(SYSTEM_PREFIXES):
            continue
        if not name.startswith("@loader_path/../lib/"):
            raise RuntimeError(f"客户端仍含非内置依赖：{name}")
        if not (lib_dir / name.removeprefix("@loader_path/../lib/")).is_file():
            raise RuntimeError(f"缺少内置依赖：{name}")
    for dylib in (p for p in lib_dir.iterdir() if p.is_file()):
        for name in install_names(dylib):
            if name.startswith(SYSTEM_PREFIXES):
                continue
            if not name.startswith("@loader_path/"):
                raise RuntimeError(f"{dylib.name} 仍含非内置依赖：{name}")


def bundle_freerdp(prefix, resources):
    client_src = find_client(prefix)
    deps, edges = collect_dependencies(client_src)
    bin_dir = resources / "FreeRDP/bin"
    lib_dir = resources / "FreeRDP/lib"
    bin_dir.mkdir(parents=True, exist_ok=True)
    lib_dir.mkdir(parents=True, exist_ok=True)
    client = bin_dir / client_src.name
    shutil.copy2(client_src, client)
    for source, basename in deps.items():
        shutil.copy2(source, lib_dir / basename)
    share = find_share(prefix)
    if share:
        dest = resources / "FreeRDP/share/freerdp"
        if dest.exists():
            shutil.rmtree(dest)
        shutil.copytree(share, dest)
    rewrite(client, False, client.name, edges)
    for source, basename in deps.items():
        rewrite(lib_dir / basename, True, basename, edges)
    verify(client, lib_dir)
    print(f"已打包 FreeRDP：{client.name}，依赖 {len(deps)} 个动态库", flush=True)
    return client, len(deps)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--freerdp-prefix", required=True, type=Path,
                        help="FreeRDP 安装前缀（含 bin/sdl-freerdp* 或 opt/freerdp/bin）")
    parser.add_argument("--app", type=Path, default=Path("build/MacXterm.app"))
    parser.add_argument("--executable", type=Path, default=Path(".build/out/Products/Debug/MacXterm"))
    parser.add_argument("--freerdp-only", action="store_true", help="仅打包 FreeRDP 到现有 .app")
    parser.add_argument("--no-build", action="store_true", help="跳过 swift build")
    parser.add_argument("--force", action="store_true", help="覆盖已有 .app")
    args = parser.parse_args()

    app = args.app.resolve()
    if not app.name.endswith(".app"):
        parser.error("--app 必须以 .app 结尾")
    resources = app / "Contents/Resources"
    if args.freerdp_only:
        if not resources.is_dir():
            parser.error(f"目标 .app 不存在：{app}")
    else:
        if app.exists():
            if not args.force:
                parser.error(f"目标已存在，使用 --force 覆盖：{app}")
            shutil.rmtree(app)
        if not args.no_build:
            run("swift", "build")
        if not args.executable.is_file():
            parser.error(f"找不到 MacXterm 可执行文件：{args.executable}")
        (app / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
        resources.mkdir(parents=True, exist_ok=True)
        icon = Path(__file__).resolve().parents[1] / "Artwork/MacXterm.icns"
        shutil.copy2(icon, resources / icon.name)
        shutil.copy2(args.executable, app / "Contents/MacOS/MacXterm")
        with (app / "Contents/Info.plist").open("wb") as f:
            plistlib.dump({
                "CFBundleIdentifier": "local.small32.MacXterm",
                "CFBundleName": "MacXterm",
                "CFBundleDisplayName": "MacXterm",
                "CFBundleExecutable": "MacXterm",
                "CFBundleIconFile": icon.name,
                "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "13.0",
                "NSHighResolutionCapable": True,
            }, f)
        # SwiftPM 把资源包生成在可执行文件旁；Bundle.module 在 .app 中只查找 Contents/Resources。
        product_dir = args.executable.resolve().parent
        resource_bundles = sorted(p for p in product_dir.glob("*.bundle") if p.is_dir())
        if not any(p.name == "MacXterm_MacXterm.bundle" for p in resource_bundles):
            raise RuntimeError(f"缺少 SwiftPM 资源包 MacXterm_MacXterm.bundle（{product_dir}）")
        for bundle in resource_bundles:
            dest = resources / bundle.name
            if dest.exists():
                shutil.rmtree(dest)
            shutil.copytree(bundle, dest, symlinks=True)
        print(f"已打包资源包：{', '.join(p.name for p in resource_bundles)}", flush=True)
    bundle_freerdp(args.freerdp_prefix.resolve(), resources)
    if not args.freerdp_only:
        run("codesign", "--force", "--deep", "--sign", "-", "--timestamp=none", app)
    print(f"完成：{app}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"打包失败：{exc}", file=sys.stderr)
        sys.exit(1)
