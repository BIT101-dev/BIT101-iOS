#!/usr/bin/env python3
"""Share compiler caches and reclaim native storage through its owning tools."""

from contextlib import nullcontext
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys

sys.dont_write_bytecode = True
_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _entry = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _entry not in sys.path:
        sys.path.insert(0, _entry)


def cache_layout_ready(shared: Path, derived_roots: list[Path], command: list[str]) -> bool:
    from validation_artifacts import cache_names

    for option in ("-derivedDataPath", "--scratch-path"):
        if option in command and not Path(command[command.index(option) + 1]).is_dir():
            return False
    if any(not (shared / name).is_dir() for name in cache_names):
        return False
    for derived in derived_roots:
        if not derived.is_dir():
            continue
        for name in cache_names:
            source = derived / name
            if not source.is_symlink() or source.resolve() != (shared / name).resolve():
                return False
        for framework in (derived / "Build/Products").glob("*/PackageFrameworks/*.framework"):
            if (framework.parent.parent / (framework.stem + ".swiftmodule")).is_dir():
                return False
    return True


def report_cache_space(root: Path, report: dict) -> None:
    names = {
        "projectBytes": "项目总计",
        "casBytes": "历史编译缓存",
        "sdkBytes": "SDK 缓存",
        "modulesBytes": "模块缓存",
        "indexBytes": "索引",
        "buildBytes": "增量构建与产物",
        "auditBytes": "静态审计",
        "diagnosticBytes": "诊断导出",
    }
    print(" · ".join(f"{title} {report[name] / 1024**3:.2f} GiB" for name, title in names.items()))


def clear_compilation_history(shared: Path) -> None:
    cache = shared / "CompilationCache.noindex"
    shutil.rmtree(cache)
    cache.mkdir()


def discard_corrupt_compilation_cache(shared: Path, log: Path) -> bool:
    if not log.is_file():
        return False
    with log.open(errors="replace") as report:
        corrupted = any(
            line.startswith("LLVM ERROR: OnDiskCAS: corrupt internal reference") for line in report
        )
    if not corrupted:
        return False
    clear_compilation_history(shared)
    print("已回收编译器报告损坏的历史缓存；增量产物、SDK 与模块缓存继续复用。")
    return True


def merge_cache_directory(source, destination):
    for directory, children, files in os.walk(source, topdown=False):
        directory = Path(directory)
        target = destination / directory.relative_to(source)
        target.mkdir(parents=True, exist_ok=True)
        for name in files:
            original, retained = directory / name, target / name
            if retained.exists() and retained.stat().st_mtime_ns >= original.stat().st_mtime_ns:
                original.unlink()
            else:
                original.replace(retained)
        for name in children:
            child = directory / name
            if child.is_symlink():
                raise SystemExit(f"缓存内部链接需要核对：{child}")
        directory.rmdir()


def _clean_stale_debug_dylibs(requested: Path) -> None:
    products = requested / "Build/Products"
    if not products.is_dir():
        return
    for dylib in products.rglob("*.debug.dylib"):
        dylib.unlink(missing_ok=True)


def prepare_build_command(root, arguments, derived_roots, owns_structure):
    from validation_artifacts import CAS_STORE_LIMIT

    command = arguments[2:]
    shared_modules = root / ".build/compiler-cache/ModuleCache.noindex"
    os.environ["CLANG_MODULE_CACHE_PATH"] = str(shared_modules)
    if command[0] == "xcodebuild" and any(
        action in command for action in ("build", "build-for-testing", "test", "archive")
    ):
        caching = "YES" if shutil.disk_usage(root).free >= 2 * CAS_STORE_LIMIT else "NO"
        is_release = "-configuration" in command and (
            command[command.index("-configuration") + 1] == "Release"
        )
        defaults = [
            "SWIFT_TREAT_WARNINGS_AS_ERRORS=YES",
            "GCC_TREAT_WARNINGS_AS_ERRORS=YES",
            f"COMPILATION_CACHE_ENABLE_CACHING={caching}",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
        ]
        if not is_release and "archive" not in command:
            defaults.append("ENABLE_PREVIEWS=NO")
        for setting in defaults:
            if not any(value.startswith(setting.split("=", 1)[0] + "=") for value in command):
                arguments.append(setting)
    if command[:2] == ["xcrun", "swift"] and command[2:3] in (["build"], ["test"]):
        for option, value in (
            ("-Xswiftc", "-warnings-as-errors"),
            ("-Xcc", "-Werror"),
            ("-Xswiftc", "-module-cache-path"),
            ("-Xswiftc", str(shared_modules)),
        ):
            if value not in command:
                arguments.extend((option, value))
    for option in ("-derivedDataPath", "--scratch-path"):
        if option not in command:
            continue
        requested = Path(command[command.index(option) + 1])
        if requested not in derived_roots:
            raise SystemExit(f"构建缓存入口需要登记：{requested}")
        requested.mkdir(parents=True, exist_ok=True)
        if command[0] == "xcodebuild":
            _clean_stale_debug_dylibs(requested)
        if not (command[0] == "xcodebuild" and owns_structure):
            continue
        for framework in (requested / "Build/Products").glob("*/PackageFrameworks/*.framework"):
            flat_module = framework.parent.parent / f"{framework.stem}.swiftmodule"
            if flat_module.is_dir():
                shutil.rmtree(flat_module)
                flat_module.with_suffix(".o").unlink(missing_ok=True)


def prune_product_symbols(parent):
    from validation_artifacts import prune_stale_xctestrun

    prune_stale_xctestrun(parent)
    for symbols in parent.rglob("*.dSYM"):
        bundled = any(
            path.suffix in (".app", ".appex", ".framework", ".xctest")
            for path in symbols.relative_to(parent).parents
        )
        product_name = symbols.name.removesuffix(".dSYM")
        has_product = (symbols.parent / product_name).exists() or any(
            (app / nested / product_name).exists()
            for app in symbols.parent.glob("*.app")
            for nested in ("PlugIns", "Frameworks")
        )
        if symbols.is_dir() and not bundled and not has_product:
            shutil.rmtree(symbols)


def prune_derived_products(derived):
    for build in (derived / "Build", derived):
        for parent in (build / "Products", build / "Intermediates.noindex"):
            if parent.is_dir() and parent.name == "Products":
                prune_product_symbols(parent)

    for diagnostic in (derived / "Logs/Test").glob("*"):
        if diagnostic.name == "test-results.xcresult":
            continue
        if diagnostic.is_dir():
            shutil.rmtree(diagnostic)
        else:
            diagnostic.unlink()


def module_references(dependency_map, shared):
    referenced = set()
    pending = [dependency_map]
    while pending:
        value = pending.pop()
        if isinstance(value, dict):
            pending.extend(value.values())
        elif isinstance(value, list):
            pending.extend(value)
        elif isinstance(value, str) and value.endswith(".pcm"):
            path = Path(value).resolve()
            if path.is_relative_to(shared):
                referenced.add(path)
    return referenced


def prune_unreferenced_modules(derived_roots, shared):
    referenced = set()
    maps_complete = True
    for derived in derived_roots:
        for source in derived.rglob("*dependencies*.json"):
            try:
                dependency_map = json.loads(source.read_text())
            except (ValueError, UnicodeError):
                maps_complete = False
                continue
            referenced.update(module_references(dependency_map, shared))
    if maps_complete and referenced:
        cache = shared / "SDKExplicitPrecompiledModules"
        if any(path.is_relative_to(cache) for path in referenced):
            for module in cache.rglob("*.pcm"):
                if module not in referenced:
                    module.unlink()


def reclaim_after_build(root, shared, derived_roots, arguments, returncode, space_constrained):
    from validation_artifacts import (
        cache_maintenance_needed,
        compact_build_databases,
        prune_compilation_cache,
        record_cache_space,
    )

    discarded = returncode != 0 and discard_corrupt_compilation_cache(shared, Path(arguments[0]))
    if space_constrained or discarded or cache_maintenance_needed(root):
        before_cas, after_cas = prune_compilation_cache(shared)
        compact_build_databases(derived_roots)
        report = record_cache_space(root)
        if before_cas - after_cas >= 64 * 1024**2:
            freed_gib = (before_cas - after_cas) / 1024**3
            proj_gib = report["projectBytes"] / 1024**3
            print(f"自动缓存回收：释放 {freed_gib:.2f} GiB；项目 {proj_gib:.2f} GiB")


def _share_cache(source: Path, destination: Path) -> None:
    if source.is_symlink():
        if source.resolve() != destination.resolve():
            raise SystemExit(f"缓存链接目标需要核对：{source}")
        return
    if source.exists():
        if not source.is_dir():
            raise SystemExit(f"编译缓存应为目录：{source}")
        if source.name == "CompilationCache.noindex":

            def occupied_blocks(path):
                return sum(item.stat().st_blocks for item in path.rglob("*") if item.is_file())

            if occupied_blocks(source) > occupied_blocks(destination):
                shutil.rmtree(destination)
                source.replace(destination)
            else:
                shutil.rmtree(source)
            source.symlink_to(destination, target_is_directory=True)
            return
        merge_cache_directory(source, destination)
    source.symlink_to(destination, target_is_directory=True)


def _run_maintenance(root: Path, shared: Path, derived_roots: list[Path], before: int) -> None:
    from validation_artifacts import (
        clear_diagnostic_exports,
        compact_build_databases,
        prune_native_storage,
        record_cache_space,
    )

    shutil.rmtree(root / ".build/static-audit/package-build", ignore_errors=True)
    shutil.rmtree(root / ".build/ui-authorization.logarchive", ignore_errors=True)
    shutil.rmtree(root / ".build/release-network-drill/Build", ignore_errors=True)
    shutil.rmtree(root / ".build/release-network-drill/Logs", ignore_errors=True)
    clear_diagnostic_exports(root / ".build/extended-automation/diagnostics")
    (shared / "compression-stage").unlink(missing_ok=True)
    for derived in derived_roots:
        prune_derived_products(derived)
    prune_unreferenced_modules(derived_roots, shared)
    prune_native_storage(shared)
    compact_build_databases(derived_roots)
    paths = [str(root / name) for name in (".build", "build") if (root / name).exists()]
    after = sum(
        int(line.split()[0])
        for line in subprocess.check_output(["du", "-sk", *paths], text=True).splitlines()
    )
    print(
        f"缓存整理：{before / 1048576:.2f} → {after / 1048576:.2f} GiB；"
        f"释放 {(before - after) / 1048576:.2f} GiB"
    )
    report_cache_space(root, record_cache_space(root))


def _prepare_shared_dirs(
    root: Path, shared: Path, derived_roots: list[Path], names: tuple[str, ...]
) -> None:
    for name in names:
        (shared / name).mkdir(exist_ok=True)
    for derived in derived_roots:
        if derived.is_dir():
            for name in names:
                _share_cache(derived / name, shared / name)
    for name in ("testPhoneUpload.log", "testPhoneVerifyAndCleanup.log"):
        (root / ".build/icloud-cross-device-drill" / name).unlink(missing_ok=True)


def run_cache(arguments: list[str]) -> None:
    import command_output
    from validation_artifacts import CAS_STORE_LIMIT, DERIVED_ROOT_NAMES, cache_space_report

    signal.signal(signal.SIGINT, lambda *_: sys.exit(130))
    root = Path(arguments[0])
    arguments = arguments[1:]
    maintenance = arguments == ["--maintenance"]
    shared = root / ".build/compiler-cache"
    shared.mkdir(parents=True, exist_ok=True)
    if arguments == ["--info"]:
        report_cache_space(root, cache_space_report(root))
        return
    names = (
        "SDKExplicitPrecompiledModules",
        "ModuleCache.noindex",
        "SDKStatCaches.noindex",
        "CompilationCache.noindex",
        "Index.noindex",
    )
    derived_roots = [root / name for name in DERIVED_ROOT_NAMES]

    def occupied_kib():
        paths = [str(root / name) for name in (".build", "build") if (root / name).exists()]
        return sum(
            int(line.split()[0])
            for line in subprocess.check_output(["du", "-sk", *paths], text=True).splitlines()
        )

    need_ext_lock = maintenance and os.environ.get("BIT101_EXTENDED_TESTS_LOCK_HELD") != "1"
    with (
        (
            (root / ".build/extended-automation.lock").open("a") if need_ext_lock else nullcontext()
        ) as results_lock,
        (shared / "cache.lock").open("a") as lock,
    ):
        if results_lock is not None:
            fcntl.flock(results_lock, fcntl.LOCK_EX)
        fcntl.flock(lock, fcntl.LOCK_EX if maintenance else fcntl.LOCK_SH)
        owns_structure = maintenance
        if not maintenance and not cache_layout_ready(shared, derived_roots, arguments[2:]):
            fcntl.flock(lock, fcntl.LOCK_EX)
            owns_structure = True
        space_constrained = not maintenance and shutil.disk_usage(root).free < CAS_STORE_LIMIT
        if space_constrained:
            fcntl.flock(lock, fcntl.LOCK_EX)
            owns_structure = True
        before = occupied_kib() if maintenance else 0
        if not maintenance:
            prepare_build_command(root, arguments, derived_roots, owns_structure)
        if owns_structure:
            _prepare_shared_dirs(root, shared, derived_roots, names)
        if space_constrained:
            clear_compilation_history(shared)
            print("磁盘余量低于编译缓存容量目标，已回收历史缓存；增量产物与模块缓存继续复用。")
        if maintenance:
            _run_maintenance(root, shared, derived_roots, before)
            return
        fcntl.flock(lock, fcntl.LOCK_SH)
        os.environ.setdefault(
            "BIT101_COMMAND_DIAGNOSTICS", str(root / ".build/extended-automation/diagnostics")
        )
        returncode = command_output.run_command(arguments)
        fcntl.flock(lock, fcntl.LOCK_UN)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            pass
        else:
            try:
                reclaim_after_build(
                    root, shared, derived_roots, arguments, returncode, space_constrained
                )
            except (
                OSError,
                ValueError,
                RuntimeError,
                AttributeError,
                subprocess.SubprocessError,
            ) as error:
                print(f"缓存回收待重试：{error}", file=sys.stderr)
        raise SystemExit(returncode if returncode >= 0 else 128 - returncode)


if __name__ == "__main__":
    run_cache(sys.argv[1:])
