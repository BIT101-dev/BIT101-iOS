"""Repository source, script, and SwiftPM/Xcode target discovery helpers."""

from contextlib import ExitStack
import ast
import fcntl
from functools import cache
import json
import os
from pathlib import Path, PurePosixPath
import subprocess

ROOT = Path(__file__).resolve().parents[2]
NATIVE_PRODUCT_ROOTS = ("BIT101-iOS", "BIT101ScheduleWidgets", "BIT101Watch", "BIT101WatchWidgets")
NATIVE_TEST_ROOTS = ("BIT101-iOSTests", "BIT101-iOSUITests")
SWIFT_ROOTS = ("Modules", "ModuleTests", *NATIVE_PRODUCT_ROOTS, *NATIVE_TEST_ROOTS)
INPUT_TRANSACTION_FILES = {
    "BIT101-iOSTests/Presets/campus-map-locations.lock",
    "BIT101-iOSTests/Presets/campus-map-locations.incoming",
}
WORKER_GENERATED_DIRECTORIES = frozenset({"node_modules", ".wrangler", ".git"})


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
