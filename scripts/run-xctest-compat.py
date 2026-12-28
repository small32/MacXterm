#!/usr/bin/env python3
"""在仅有 Command Line Tools（无 Xcode XCTest 模块）的 macOS 上运行测试源。

这是仓库的轻量 XCTest 兼容驱动：把 `.build` 产物与 Tests/MacXtermTests 中的测试源链接为独立
driver 并执行。它会运行所有 test* 方法；需要 lrzsz/隔离 sshd/FreeRDP/物理串口的集成测试在
环境变量未配置时会按各自 XCTSkip 跳过。正式发布前仍应在 Xcode / 完整 XCTest 环境跑一次。
"""
from __future__ import annotations

import os
import platform
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = Path(os.environ.get("MACXTERM_BUILD_DIR", ROOT / ".build"))
ARCH = "arm64" if platform.machine() == "arm64" else "x86_64"
PRODUCTS = BUILD / "out/Products/Debug"
OBJECTS = BUILD / f"out/Intermediates.noindex/MacXterm.build/Debug/MacXterm-p.build/Objects-normal/{ARCH}"


def die(message: str, code: int = 1) -> None:
    print(message, file=sys.stderr)
    sys.exit(code)


def main() -> None:
    if not PRODUCTS.is_dir() or not OBJECTS.is_dir():
        die("请先执行 `swift build`，确保 .build/out 产物存在")
    shim = r'''@_exported import Foundation
open class XCTestCase {
    public required init() {}
    open func setUp() {}
    open func tearDown() {}
    open func setUpWithError() throws {}
    open func tearDownWithError() throws {}
    private var mxTeardownBlocks: [() throws -> Void] = []
    func addTeardownBlock(_ block: @escaping () throws -> Void) { mxTeardownBlocks.append(block) }
    func mxRunTeardownBlocks() {
        for block in mxTeardownBlocks.reversed() { try? block() }
        mxTeardownBlocks.removeAll()
    }
}
struct Missing: Error {}
struct XCTSkip: Error { let reason: String; init(_ reason: String) { self.reason = reason } }
var skips = 0
var failures = 0
func XCTFail(_ message: String = "", file: StaticString = #file, line: UInt = #line) {
    print("FAIL \(file):\(line) \(message)")
    failures += 1
}
func _mxMessage(_ message: String, _ file: StaticString, _ line: UInt) -> String {
    message.isEmpty ? "\(file):\(line)" : "\(file):\(line) \(message)"
}
'''
    # 只提供测试实际用到的断言；与 XCTest 语义保持：失败继续执行，空消息/非空消息均记录位置。
    for name, cond in [("True", "x"), ("False", "!x")]:
        shim += f'''func XCTAssert{name}(_ expression: @autoclosure () throws -> Bool,
        _ message: @autoclosure () -> String = "", file: StaticString = #file, line: UInt = #line) {{
    do {{ let x = try expression(); if !({cond}) {{ XCTFail(_mxMessage(message(), file, line), file: file, line: line) }} }}
    catch {{ XCTFail(_mxMessage(message(), file, line) + " threw: \\(error)", file: file, line: line) }}
}}
'''
    for name, cond in [("Nil", "x == nil"), ("NotNil", "x != nil")]:
        shim += f'''func XCTAssert{name}<T>(_ expression: @autoclosure () throws -> T?,
        _ message: @autoclosure () -> String = "", file: StaticString = #file, line: UInt = #line) {{
    do {{ let x = try expression(); if !({cond}) {{ XCTFail(_mxMessage(message(), file, line), file: file, line: line) }} }}
    catch {{ XCTFail(_mxMessage(message(), file, line) + " threw: \\(error)", file: file, line: line) }}
}}
'''
    for name, cond in [("Equal", "x == y"), ("NotEqual", "x != y"), ("GreaterThan", "x > y"),
                       ("GreaterThanOrEqual", "x >= y"), ("LessThan", "x < y"), ("LessThanOrEqual", "x <= y")]:
        constraint = "Comparable" if "Than" in name else "Equatable"
        shim += f'''func XCTAssert{name}<T: {constraint}>(_ expression: @autoclosure () throws -> T, _ other: @autoclosure () throws -> T,
        _ message: @autoclosure () -> String = "", file: StaticString = #file, line: UInt = #line) {{
    do {{ let x = try expression(); let y = try other(); if !({cond}) {{ XCTFail(_mxMessage(message(), file, line), file: file, line: line) }} }}
    catch {{ XCTFail(_mxMessage(message(), file, line) + " threw: \\(error)", file: file, line: line) }}
}}
'''
    shim += r'''func XCTAssertNoThrow<T>(_ expression: @autoclosure () throws -> T,
        _ message: @autoclosure () -> String = "", file: StaticString = #file, line: UInt = #line) {
    do { _ = try expression() } catch { XCTFail(_mxMessage(message(), file, line) + " unexpected error: \(error)", file: file, line: line) }
}
func XCTAssertThrowsError<T>(_ expression: @autoclosure () throws -> T,
        _ message: @autoclosure () -> String = "", file: StaticString = #file, line: UInt = #line,
        _ handler: (Error) -> Void = { _ in }) {
    do { _ = try expression(); XCTFail(_mxMessage(message(), file, line) + " did not throw", file: file, line: line) }
    catch { handler(error) }
}
func XCTUnwrap<T>(_ value: T?, _ message: String = "", file: StaticString = #file, line: UInt = #line) throws -> T {
    guard let value else { XCTFail(_mxMessage(message, file, line) + " unwrap nil", file: file, line: line); throw Missing() }
    return value
}
'''
    files = sorted((ROOT / "Tests/MacXtermTests").glob("*.swift"))
    work = Path(os.environ.get("MACXTERM_XCTEST_WORKDIR", "/tmp/macxterm-xctest"))
    work.mkdir(parents=True, exist_ok=True)
    calls: list[str] = []
    for index, src in enumerate(files):
        s = src.read_text(encoding="utf-8")
        target = work / src.name
        # 所有测试源在同一编译单元；兼容层只在 Runner.swift 顶部注入一次，测试源去掉 import XCTest。
        s = s.replace("import XCTest\n", "")
        target.write_text(s, encoding="utf-8")
        for part in re.split(r"(?=(?:final )?class \w+\s*:\s*XCTestCase)", s):
            m = re.match(r"(?:final )?class (\w+)\s*:\s*XCTestCase", part)
            if not m:
                continue
            cls = m.group(1)
            for name, is_async, throws in re.findall(r"func (test\w+)\(\)\s*(async\s*)?(throws\s*)?\{", part):
                inner = ("try " if throws else "") + ("await " if is_async else "") + f"obj.{name}()"
                call = (f"try await invokeAsync({cls}()) {{ obj in {inner} }}" if is_async
                        else f"try invoke({cls}()) {{ obj in {inner} }}")
                catch = (f"do {{ {call} }} "
                         f"catch let skip as XCTSkip {{ skips += 1; print(\"SKIP {name}: \\(skip.reason)\") }} "
                         f"catch {{ XCTFail(\"{name} threw: \\(error)\") }}")
                calls.append(f'print("{name}"); {catch}')

    (work / "Runner.swift").write_text(shim + r'''
func invoke<T: XCTestCase>(_ obj: T, _ body: (T) throws -> Void) throws {
    obj.setUp(); try obj.setUpWithError()
    defer { obj.mxRunTeardownBlocks(); try? obj.tearDownWithError(); obj.tearDown() }
    try body(obj)
}
func invokeAsync<T: XCTestCase>(_ obj: T, _ body: (T) async throws -> Void) async throws {
    obj.setUp(); try obj.setUpWithError()
    defer { obj.mxRunTeardownBlocks(); try? obj.tearDownWithError(); obj.tearDown() }
    try await body(obj)
}
import AppKit
@testable import MacXterm
@main struct Runner {
    @MainActor static func main() {
        if SystemSSHSupport.isAskpassInvocation { SystemSSHSupport.runAskpassFromEnvironmentAndExit() }
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in await runTests() }
        app.run()
        exit(3)
    }
    @MainActor static func runTests() async {
''' + "\n".join(calls) + f'''
        print("TOTAL", {len(calls)}, "SKIPPED", skips, "FAILURES", failures)
        exit(failures == 0 ? 0 : 1)
    }}
}}
''', encoding="utf-8")
    args = ["swiftc", "-parse-as-library", "-I", str(OBJECTS), "-I", str(PRODUCTS),
            "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "PackageFrameworks")]
    for inc in sorted((BUILD / "checkouts/swift-nio/Sources").glob("CNIO*/include/module.modulemap")):
        args += ["-Xcc", f"-fmodule-map-file={inc}", "-Xcc", f"-I{inc.parent}"]
    atomics = BUILD / "checkouts/swift-atomics/Sources/_AtomicsShims/include/module.modulemap"
    if atomics.exists():
        args += ["-Xcc", f"-fmodule-map-file={atomics}", "-Xcc", f"-I{atomics.parent}"]
    objs = [o for o in OBJECTS.glob("*.o") if o.name != "main.o"] + list(PRODUCTS.glob("*.o"))
    args += [str(work / "Runner.swift"), *[str(work / p.name) for p in files], *[str(o) for o in objs],
             "-framework", "Security", "-framework", "Network", "-framework", "CoreGraphics", "-framework", "AppKit",
             "-lc++", "-o", str(work / "driver")]
    result = subprocess.run(args, capture_output=True, text=True)
    for line in result.stderr.splitlines():
        if "error:" in line or "warning:" in line:
            print(line[:260], file=sys.stderr)
    if result.returncode:
        die(f"测试驱动编译失败（{result.returncode}）", result.returncode)
    env = dict(os.environ)
    # 让 Bundle.module 找到资源包（与 .app 打包复制到 Contents/Resources 的约定一致）。
    env.setdefault("PACKAGE_RESOURCE_BUNDLE_PATH", str(PRODUCTS))
    os.execve(str(work / "driver"), [str(work / "driver")], env)


if __name__ == "__main__":
    main()
