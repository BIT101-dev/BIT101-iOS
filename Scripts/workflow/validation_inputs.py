"""Register validation groups and select their workflow inputs."""

from contextlib import ExitStack
import ast
import fcntl
from functools import cache
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess

from validation_policy import (
    APP_TEST_GROUPS,
    DEFAULT_VERIFY_GROUPS,
    NETWORK_GROUPS,
    SERVICE_CAPABILITY_RULES,
    SWIFT_SYNTAX_SOURCE_NAMES,
    VERIFY_GROUPS,
    owner_capability_routes,
)

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_ROOT = ROOT / "Scripts"
NATIVE_PRODUCT_ROOTS = ("BIT101-iOS", "BIT101ScheduleWidgets", "BIT101Watch", "BIT101WatchWidgets")
NATIVE_TEST_ROOTS = ("BIT101-iOSTests", "BIT101-iOSUITests")
PRODUCT_ROOTS = {"Modules", "BIT101-iOS.xcodeproj"} | set(NATIVE_PRODUCT_ROOTS)
PRODUCT_FILES = {"Package.swift", "AppInfo.plist"}
SHARED_TEST_FILES = {"ModuleTests/Support/FileServiceContract.swift"}
PERFORMANCE_TEST_FILES = {
    "BIT101-iOSTests/PerformanceWorkload.swift",
    "BIT101-iOSTests/PerformanceWorkloads.json",
}
SWIFT_ROOTS = ("Modules", "ModuleTests", *NATIVE_PRODUCT_ROOTS, *NATIVE_TEST_ROOTS)

AUDIT_IMPLEMENTATIONS = frozenset(
    {
        "checks/audit_runner.py",
        "checks/code_quality.py",
        "checks/ci_workflow_rules.py",
        "checks/module_architecture.py",
        "checks/module_import_rules.py",
        "checks/module_resource_facts.py",
        "checks/school_request_rules.py",
        "checks/ui_consistency.py",
        "checks/ui_rules.py",
        "checks/ui_source_facts.py",
        "checks/ui_list_rules.py",
        "checks/ui_interaction_rules.py",
        "checks/ui_design_contracts.py",
        "checks/ui_helpers.py",
        "syntax/swift_source_index.py",
        "syntax/swift_type_index.py",
        "syntax/swift_constant_values.py",
        "syntax/swift_scope_facts.py",
    }
) | frozenset(SWIFT_SYNTAX_SOURCE_NAMES)

VALIDATION_SCRIPTS = {
    "validation_evidence.py",
    "validate_distribution.py",
    "workflow/validation_inputs.py",
    "workflow/validation_policy.py",
    "workflow/validation_coverage.py",
    "workflow/validation_environment.py",
    "workflow/validation_provenance.py",
    "workflow/validation_test_areas.py",
    "workflow/validation_manual.py",
    "workflow/validation_restore.py",
    "workflow/validation_media.py",
    "workflow/validation_simulator.py",
    "workflow/validation_compilation.py",
    "workflow/validation_performance.py",
    "workflow/validation_result_readers.py",
    "workflow/validation_smoke_readers.py",
    "workflow/ManualEvidenceProbe.swift",
    "checks/docs_versions.py",
    "checks/network_capability_rules.py",
    "checks/network_request_contracts.py",
    *AUDIT_IMPLEMENTATIONS,
}

BUILD_SCRIPTS = {
    "script-support.sh",
    "build-install-device.sh",
    "ci_evidence.py",
    "workflow/validation_artifacts.py",
    "workflow/workflow_processes.py",
    "workflow/command_output.py",
    "workflow/compiler_cache.py",
}
TEST_SCRIPTS = (
    BUILD_SCRIPTS
    | VALIDATION_SCRIPTS
    | {
        "run-extended-tests.sh",
        "simulator-tests.sh",
        "workflow/test_results.py",
        "workflow/test_module_metrics.py",
    }
)
INPUT_TRANSACTION_FILES = {
    "BIT101-iOSTests/Fixtures/campus-map-locations.lock",
    "BIT101-iOSTests/Fixtures/campus-map-locations.incoming",
}
WORKER_GENERATED_DIRECTORIES = frozenset({"node_modules", ".wrangler", ".git"})
CI_RESULT_ARTIFACTS = {
    group: "verified-result-" + ("ios" if group == "app" else group)
    for group in ("modules", "release", "catalyst", "app")
}
CI_VALIDATION_GROUPS = {
    "modules": (("modules",), ("Static audit (Apple toolchain)",), ("validation-static-audit",)),
    "release": (
        ("build-archive",),
        ("Release app and extension builds",),
        ("validation-release-build",),
    ),
    "catalyst": (
        ("catalyst",),
        ("Mac Catalyst behavior tests",),
        ("validation-catalyst-tests",),
    ),
    "app": (
        ("all",),
        ("iOS Simulator app tests", "iOS Simulator behavior tests"),
        ("validation-ios-app-tests",),
    ),
}
CI_VALIDATION_GROUPS = {
    group: (scopes, jobs, (*artifacts, CI_RESULT_ARTIFACTS[group]))
    for group, (scopes, jobs, artifacts) in CI_VALIDATION_GROUPS.items()
}


def ci_validation_affected(names: list[str], group: str) -> bool:
    return any(
        name == ".github/workflows/ci.yml"
        or any(includes_input(name, scope) for scope in CI_VALIDATION_GROUPS[group][0])
        for name in names
    )


def is_worker_generated(path: PurePosixPath) -> bool:
    return path.parts[0] == "Cloudflare" and bool(
        WORKER_GENERATED_DIRECTORIES.intersection(path.parts[1:-1])
    )


def manifest_targets(package: dict) -> dict[str, dict]:
    """Consume SwiftPM's evaluated manifest, including computed and conditional declarations."""
    targets = {}
    for target in package["targets"]:
        name = target["name"]
        path = target.get("path")
        if not isinstance(path, str):
            raise ValueError(f"{name} requires an explicit source path")
        if target.get("exclude") or target.get("sources") is not None:
            raise ValueError(
                f"{name} requires SwiftPM's default source discovery within its registered path"
            )
        dependencies = set()
        for dependency in target["dependencies"]:
            value = dependency.get("byName") or dependency.get("target")
            if not value or not isinstance(value[0], str):
                raise ValueError(f"{name} requires local target dependencies: {dependency}")
            dependencies.add(value[0])
        if name in targets:
            raise ValueError(f"duplicate target: {name}")
        targets[name] = {"path": path, "type": target["type"], "dependencies": dependencies}
    return targets


@cache
def _cached_manifest_for_source(root_str: str, manifest_source: str) -> dict:
    root = Path(root_str)
    cache_dir = root / ".build/compiler-cache"
    cache_file = cache_dir / "package-manifest.json"
    if cache_file.is_file():
        try:
            saved = json.loads(cache_file.read_text(encoding="utf-8"))
            if saved.get("source") == manifest_source and isinstance(saved.get("package"), dict):
                return saved["package"]
        except (OSError, ValueError):
            pass
    environment = dict(os.environ)
    environment["CLANG_MODULE_CACHE_PATH"] = str(cache_dir / "ModuleCache.noindex")
    cache_dir.mkdir(parents=True, exist_ok=True)
    with ExitStack() as locks:
        lock_file = locks.enter_context((cache_dir / "cache.lock").open("a"))
        fcntl.flock(lock_file, fcntl.LOCK_SH)
        result = subprocess.run(
            ["xcrun", "swift", "package", "--package-path", str(root), "dump-package"],
            capture_output=True,
            text=True,
            env=environment,
        )
    if result.returncode:
        raise ValueError(result.stderr.strip() or "SwiftPM manifest evaluation failed")
    package = json.loads(result.stdout)
    try:
        incoming = cache_file.with_suffix(".incoming")
        incoming.write_text(
            json.dumps({"source": manifest_source, "package": package}, ensure_ascii=False),
            encoding="utf-8",
        )
        incoming.replace(cache_file)
    except OSError:
        pass
    return package


def read_manifest(root: Path) -> dict:
    manifest_path = root / "Package.swift"
    source = manifest_path.read_text(encoding="utf-8") if manifest_path.is_file() else ""
    return _cached_manifest_for_source(str(root.resolve()), source)


def module_coverage_executables(root: Path, products: Path) -> list[Path]:
    targets = sorted(row["name"] for row in read_manifest(root)["targets"] if row["type"] == "test")
    executables = [products / (name + ".xctest") / "Contents/MacOS" / name for name in targets]
    if not executables or any(not path.is_file() for path in executables):
        raise ValueError("模块覆盖率需要当前 manifest 全部测试消费者的可执行文件。")
    return executables


def repository_input_names(root: Path) -> list[str]:
    ignored = subprocess.run(
        [
            "git",
            "ls-files",
            "-z",
            "--others",
            "--ignored",
            "--exclude-standard",
            "--",
            *(
                ":(glob)" + name + "/**"
                for name in (*SWIFT_ROOTS, "Scripts", "Cloudflare", ".githooks")
            ),
        ],
        cwd=root,
        check=True,
        capture_output=True,
    ).stdout
    omitted = sorted(
        name
        for name in ignored.decode().split("\0")
        if name
        and PurePosixPath(name).name != ".DS_Store"
        and name not in INPUT_TRANSACTION_FILES
        and not is_worker_generated(PurePosixPath(name))
        and (
            PurePosixPath(name).parts[0] in SWIFT_ROOTS
            or PurePosixPath(name).parts[0] == ".githooks"
            or PurePosixPath(name).suffix in {".py", ".sh", ".swift", ".js", ".rb"}
        )
    )
    if omitted:
        raise ValueError("源码、资源与执行脚本需要纳入 Git 输入范围：" + "、".join(omitted))
    names = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root
    )
    return sorted(set(names.decode().split("\0")) - {""})


def filter_worker_directories(names: list[str]) -> list[str]:
    return [name for name in names if name not in WORKER_GENERATED_DIRECTORIES]


def repository_script_paths(root: Path, suffixes: set[str]) -> list[Path]:
    paths = set()
    for directory in ("Scripts", "Cloudflare", ".githooks"):
        for parent, children, files in os.walk(root / directory):
            if directory == "Cloudflare":
                children[:] = filter_worker_directories(children)
            elif "__pycache__" in children:
                children.remove("__pycache__")
            for name in files:
                path = Path(parent) / name
                is_hook = directory == ".githooks" and not path.suffix and ".sh" in suffixes
                if (path.suffix in suffixes or is_hook) and path.is_file():
                    paths.add(path)
    return sorted(paths)


def extract_ast_imports(source: str, package: str, name: str, add) -> None:
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.ImportFrom):
            base = (
                ".".join(package.split(".")[: len(package.split(".")) - node.level + 1])
                if node.level
                else ""
            )
            module = ".".join(filter(None, (base, node.module)))
            if module and not (node.level and module == name):
                add(module)
            for alias in node.names:
                if alias.name != "*":
                    add(".".join(filter(None, (module, alias.name))))
        elif isinstance(node, ast.Import):
            for alias in node.names:
                add(alias.name)


def python_import_dependencies(sources: dict[str, str]) -> dict[str, set[str]]:
    graph = {}
    for name, source in sources.items():
        imports = set()
        package = (
            name
            if any(other.startswith(name + ".") for other in sources)
            else name.rpartition(".")[0]
        )

        def add(module):
            parts = module.split(".")
            imports.update(
                dependency
                for length in range(1, len(parts) + 1)
                if (dependency := ".".join(parts[:length])) != name or module == name
            )

        extract_ast_imports(source, package, name, add)
        graph[name] = imports & sources.keys()
    return graph


def python_execution_modules(modules: dict, directory: str) -> dict:
    resolved = dict(modules)
    search_prefixes: list[str] = []
    if directory:
        search_prefixes.append(directory)
    for sub in ("syntax", "checks", "workflow", "selftests"):
        if sub not in search_prefixes:
            search_prefixes.append(sub)
        if directory and not directory.endswith(sub):
            nested = f"{directory}.{sub}"
            if nested not in search_prefixes:
                search_prefixes.append(nested)
    if directory and "." in directory:
        parent = directory.rsplit(".", 1)[0]
        if parent not in search_prefixes:
            search_prefixes.append(parent)
        for sub in ("syntax", "checks", "workflow", "selftests"):
            sibling = f"{parent}.{sub}"
            if sibling not in search_prefixes:
                search_prefixes.append(sibling)
    for prefix in search_prefixes:
        if not prefix:
            continue
        resolved.update(
            {
                module.removeprefix(prefix + "."): value
                for module, value in modules.items()
                if module.startswith(prefix + ".")
            }
        )
    return resolved


def script_dependency_closure(seeds: frozenset[str], sources: dict[str, str]) -> set[str]:
    paths = {
        ".".join(
            PurePosixPath(name).with_suffix("").parts[:-1]
            if name.endswith("/__init__.py")
            else PurePosixPath(name).with_suffix("").parts
        ): name
        for name in sources
        if name.endswith(".py") and not name.startswith("selftests/")
    }
    selected = set(seeds)
    pending_shell = list(seeds)
    pattern = (
        r"(?:\bScripts/|\$(?:SCRIPT_ROOT|BIT101_SCRIPTS_DIR|\{SCRIPT_ROOT\}|"
        r"\{BIT101_SCRIPTS_DIR\})/)([A-Za-z0-9_./-]+\.(?:sh|py))"
    )
    while pending_shell:
        name = pending_shell.pop()
        if not name.endswith(".sh"):
            continue
        source = "\n".join(
            line for line in sources.get(name, "").splitlines() if not line.lstrip().startswith("#")
        )
        for dependency in re.findall(pattern, source):
            dependency = PurePosixPath(dependency).as_posix()
            if dependency in sources and dependency not in selected:
                selected.add(dependency)
                pending_shell.append(dependency)
    py_seeds = [seed for seed in selected if seed in sources and seed.endswith(".py")]
    if py_seeds:
        resolved = python_execution_modules(paths, "")
        graph = python_import_dependencies({mod: sources[p] for mod, p in resolved.items()})
        pending = [mod for mod, p in resolved.items() if p in selected]
        visited = set()
        while pending:
            module = pending.pop()
            if module in visited:
                continue
            visited.add(module)
            selected.add(resolved[module])
            pending.extend(graph[module] - visited)
    return selected


@cache
def script_inputs(seeds: frozenset[str], excluded: frozenset[str] = frozenset()) -> set[str]:
    sources = {
        path.relative_to(SCRIPT_ROOT).as_posix(): path.read_text(encoding="utf-8")
        for suffix in ("*.py", "*.sh")
        for path in SCRIPT_ROOT.rglob(suffix)
        if "__pycache__" not in path.parts
    }
    return script_dependency_closure(
        seeds - excluded, {name: source for name, source in sources.items() if name not in excluded}
    )


def swift_module_imports(source: str) -> set[str]:
    return set(
        re.findall(
            r"\bimport\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias)\s+)?`?(\w+)",
            source,
        )
    )


@cache
def sampled_module_inputs(host: str) -> frozenset[str]:
    modules = {path.name: path for path in (ROOT / "Modules").iterdir() if path.is_dir()}
    graph = {
        name: set().union(
            *(
                swift_module_imports(path.read_bytes().decode("utf-8"))
                for path in (directory / "Sources").rglob("*.swift")
            )
        )
        & modules.keys()
        for name, directory in modules.items()
    }
    if host == "icloud":
        roots = (
            set().union(
                *(
                    swift_module_imports(path.read_bytes().decode("utf-8"))
                    for path in (ROOT / "BIT101-iOS").rglob("*.swift")
                    if "Cloud" in path.name
                )
            )
            & modules.keys()
        )
        roots |= (
            swift_module_imports(
                (ROOT / "BIT101-iOSTests/ManualICloudCrossDeviceSmokeTests.swift")
                .read_bytes()
                .decode("utf-8")
            )
            & modules.keys()
        )
        if not roots:
            raise ValueError("iCloud 采样需要明确的生产模块依赖。")
    else:
        route = "community-writes" if host == "community-writes" else "network"
        roots = {
            owner.split(".")[0]
            for owner in SERVICE_CAPABILITY_RULES
            if route in owner_capability_routes(owner)
        } & modules.keys()
    pending, included = list(roots), set()
    while pending:
        name = pending.pop()
        if name in included:
            continue
        included.add(name)
        pending.extend(graph[name] - included)
    return frozenset(included)


def _group_test_and_script_scope(
    group: str, host: str, build: bool, root: str, name: str, fixture: bool
):
    path = PurePosixPath(name)
    if host == "modules":
        return root == "ModuleTests" or fixture, TEST_SCRIPTS
    if host in APP_TEST_GROUPS:
        return root == "BIT101-iOSTests" or build and root == "BIT101-iOSUITests", TEST_SCRIPTS
    if host == "ui":
        ui_docs = {"docs/UI_INTERACTION_COVERAGE.md", "Scripts/ui-interactions.json"}
        return root == "BIT101-iOSUITests" or name in ui_docs, TEST_SCRIPTS
    if host in NETWORK_GROUPS:
        tests = (
            root == "Cloudflare"
            and path.suffix != ".md"
            or (build or group == "network-smoke")
            and root == "BIT101-iOSTests"
        )
        return tests, BUILD_SCRIPTS | VALIDATION_SCRIPTS | {
            "run-extended-tests.sh",
            "release-network-smoke.sh",
        }
    if host == "icloud":
        tests = (
            root == "BIT101-iOSTests"
            if build
            else name == "BIT101-iOSTests/ManualICloudCrossDeviceSmokeTests.swift"
        )
        return tests, BUILD_SCRIPTS | VALIDATION_SCRIPTS | {
            "run-extended-tests.sh",
            "run_icloud_cross_device_smoke.sh",
            "workflow/icloud-smoke-support.sh",
        }
    if host == "manual-device":
        return False, {"workflow/ManualEvidenceProbe.swift"}
    if host in {"restore", "archive"}:
        return False, BUILD_SCRIPTS | VALIDATION_SCRIPTS
    raise ValueError(f"需要登记验证组的输入范围：{group}")


def includes_input(name: str, group: str) -> bool:
    if not group or group == "audit":
        return True
    build = group.startswith("build-")
    host = group.removeprefix("build-")
    host = {
        "release": "all",
        "network-smoke": "network",
        "icloud-smoke": "icloud",
        "icloud-cleanup": "icloud",
    }.get(host, host)
    path = PurePosixPath(name)
    root = path.parts[0]
    product = name in PRODUCT_FILES or root in PRODUCT_ROOTS and path.suffix != ".md"
    if host == "modules":
        product = name == "Package.swift" or root == "Modules" and path.suffix != ".md"
    elif host == "manual-device":
        product = product or root == "Cloudflare" and path.suffix != ".md"
    elif root == "Modules" and not build and host in NETWORK_GROUPS | {"icloud"}:
        product = product and len(path.parts) > 1 and path.parts[1] in sampled_module_inputs(host)
    fixture = name.startswith("BIT101-iOSTests/Fixtures/")
    tests, scripts = _group_test_and_script_scope(group, host, build, root, name, fixture)
    excluded = (
        AUDIT_IMPLEMENTATIONS if not build and host in NETWORK_GROUPS | {"icloud"} else frozenset()
    )
    compiled_tests = (build or group == "network-smoke") and host in NETWORK_GROUPS | {"icloud"}
    return (
        product
        or tests
        or name in SHARED_TEST_FILES
        and (host in APP_TEST_GROUPS or compiled_tests)
        or name in PERFORMANCE_TEST_FILES
        and (host in APP_TEST_GROUPS | {"ui"} or compiled_tests)
        or root == "Scripts"
        and not name.startswith("Scripts/selftests/")
        and PurePosixPath(*path.parts[1:]).as_posix() in script_inputs(frozenset(scripts), excluded)
    )


def verification_dispatch(source: str) -> set[str]:
    branches = [
        body
        for body in re.findall(r'\bcase\s+"?\$group"?\s+in\b(.*?)\besac\b', source, re.DOTALL)
        if re.search(r"\bbit101_verify_step\b", body)
    ]
    if len(branches) != 1:
        raise ValueError("聚合验证需要唯一的逐组执行分派。")
    return {
        group
        for labels in re.findall(r"(?m)^\s*([a-zA-Z0-9_|-]+)\)", branches[0])
        for group in labels.split("|")
    }


def native_project_paths(project: dict, root: Path) -> dict[str, Path]:
    objects = project["objects"]
    paths: dict[str, Path] = {}

    def visit(identifier, parent):
        item = objects[identifier]
        tree = item.get("sourceTree", "<group>")
        if tree not in {"<group>", "SOURCE_ROOT", "<absolute>"}:
            return
        base = root if tree == "SOURCE_ROOT" else parent
        path = base / item.get("path", "")
        paths[identifier] = path
        for child in item.get("children", []):
            visit(child, path)

    visit(objects[project["rootObject"]]["mainGroup"], root)
    return paths


def synchronized_group_exceptions(group: dict, objects: dict, identifier: str) -> set[str]:
    return {
        name
        for exception in group.get("exceptions", [])
        if objects[exception].get("target") == identifier
        for name in objects[exception].get("membershipExceptions", [])
    }


def native_project_targets(project: dict, root: Path) -> list[tuple[str, set[str], set[Path]]]:
    objects = project["objects"]
    paths = native_project_paths(project, root)
    result = []
    for identifier, target in objects.items():
        if target.get("isa") != "PBXNativeTarget":
            continue
        declared = {
            objects[product]["productName"]
            for product in target.get("packageProductDependencies", [])
        }
        sources = set()
        for group_id in target.get("fileSystemSynchronizedGroups", []):
            group = objects[group_id]
            directory = paths.get(group_id, root / group["path"])
            excluded = synchronized_group_exceptions(group, objects, identifier)
            sources.update(
                path
                for path in directory.rglob("*.swift")
                if path.relative_to(directory).as_posix() not in excluded
            )
        for phase_id in target.get("buildPhases", []):
            phase = objects[phase_id]
            if phase.get("isa") != "PBXSourcesBuildPhase":
                continue
            for build_file in phase.get("files", []):
                reference = objects[build_file]["fileRef"]
                if reference not in paths:
                    raise ValueError(f"源文件需要工程路径归属：{reference}")
                if paths[reference].suffix == ".swift":
                    sources.add(paths[reference])
        result.append((target["name"], declared, sources))
    return result


PERFORMANCE_GROUPS = ("all", "catalyst", "ui")
PERFORMANCE_SUITES = frozenset({"MaintenancePerformanceTests", "MaintenancePerformanceUITests"})
CATALYST_PERFORMANCE_TESTS = frozenset(
    {
        "MaintenancePerformanceTests/testNativeCommunityFirstContentPerformance",
        "MaintenancePerformanceTests/testAppShellTabSwitchingPerformance",
    }
)


@cache
def performance_workloads() -> dict:
    return {
        name: (row["testIdentifier"], row["input"])
        for name, row in json.loads(
            (ROOT / "BIT101-iOSTests/PerformanceWorkloads.json").read_text(encoding="utf-8")
        ).items()
    }


def performance_group(test: str) -> str:
    if test.startswith("MaintenancePerformanceUITests/"):
        return "ui"
    if test in CATALYST_PERFORMANCE_TESTS:
        return "catalyst"
    return "all"
