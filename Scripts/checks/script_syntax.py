"""Validate Python, shell, and embedded Python script syntax, imports, and banned digests."""

from __future__ import annotations

import ast
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys

from code_style import index_files
from python_shell import visit_python_shell
from validation_inputs import (
    is_worker_generated,
    python_execution_modules,
    python_import_dependencies,
    repository_script_paths,
)

ROOT = Path(__file__).resolve().parents[2]
BANNED_DIGEST_MODULES = frozenset({"hashlib", "hmac", "zlib"})
RUFF_ARGUMENTS = [
    "ruff",
    "check",
    "--isolated",
    "--no-cache",
    "--select",
    "F403,F405,F811,F821,F841",
    "--output-format",
    "concise",
]
SHELL_INTERPRETERS = {
    "#!/bin/sh": "/bin/sh",
    "#!/bin/zsh": "/bin/zsh",
    "#!/bin/bash": "/bin/bash",
}


def shell_interpreter(source: str) -> str:
    header = source.splitlines()[0]
    return SHELL_INTERPRETERS[header]


def _check_shell_item(item: tuple[str, str]) -> str | None:
    name, source = item
    try:
        executable = shell_interpreter(source)
    except (KeyError, IndexError):
        return f"{name}: shell 文件需要声明支持的解释器"
    result = subprocess.run([executable, "-n"], input=source, text=True, capture_output=True)
    if result.returncode:
        detail = result.stderr.strip() or "语法检查未通过"
        return f"{name}: {detail}"
    return None


def shell_syntax_findings(root: Path = ROOT, *, staged: bool = False) -> list[str]:
    if staged:
        changed = [
            name
            for name in subprocess.check_output(
                ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR"], cwd=root
            )
            .decode()
            .split("\0")
            if name
            and (
                name.endswith(".sh")
                or PurePosixPath(name).parts[0] == ".githooks"
                and not PurePosixPath(name).suffix
            )
            and not is_worker_generated(PurePosixPath(name))
        ]
        if not changed:
            return []
        changed_set = set(changed)
        raw = index_files(root, include=changed_set.__contains__)
        items = [(name, raw[name].decode("utf-8")) for name in changed if name in raw]
    else:
        paths = repository_script_paths(root, {".sh"})
        items = [
            (path.relative_to(root).as_posix(), path.read_text(encoding="utf-8")) for path in paths
        ]
    with ThreadPoolExecutor(max_workers=6) as pool:
        return [error for error in pool.map(_check_shell_item, items) if error]


def banned_digest_findings(source: str, label: str) -> list[str]:
    errors = []
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Import):
            names = [alias.name.split(".")[0] for alias in node.names]
        elif isinstance(node, ast.ImportFrom) and node.module:
            names = [node.module.split(".")[0]]
        else:
            continue
        for mod in names:
            if mod in BANNED_DIGEST_MODULES:
                errors.append(f"{label}:{node.lineno}: 一致性与代码检查禁止引入摘要校验模块 {mod}")
    return errors


def missing_imports(sources: dict[str, str], *, only: str | None = None) -> list[str]:
    req_file = ROOT / "Scripts/style-requirements.txt"
    declared = req_file.read_text().splitlines() if req_file.is_file() else []
    external = (
        sys.stdlib_module_names
        | {"openpyxl"}
        | {
            requirement.split("==", 1)[0].replace("-", "_")
            for requirement in declared
            if requirement.strip() and not requirement.startswith("#")
        }
    )
    errors = []
    for name, source in sources.items():
        if only is not None and name != only:
            continue
        directory = name.rpartition(".")[0]
        resolved = python_execution_modules(sources, directory)
        namespaces = {
            ".".join(module.split(".")[:length])
            for module in resolved
            for length in range(1, len(module.split(".")) + 1)
        }
        package = name if any(other.startswith(name + ".") for other in sources) else directory
        for node in ast.walk(ast.parse(source)):
            modules = []
            if isinstance(node, ast.Import):
                modules = [alias.name for alias in node.names]
            elif isinstance(node, ast.ImportFrom):
                base = (
                    ".".join(package.split(".")[: len(package.split(".")) - node.level + 1])
                    if node.level
                    else ""
                )
                module = ".".join(filter(None, (base, node.module)))
                if module:
                    modules = [module]
            for module in modules:
                if module.split(".")[0] not in external and module not in namespaces:
                    errors.append(
                        f"{name}:{node.lineno}: Python 模块需要存在于脚本库存或声明的依赖中：{module}"
                    )
    return errors


def import_cycles(sources: dict[str, str], directory: str = "") -> list[tuple[str, ...]]:
    resolved = python_execution_modules({name: name for name in sources}, directory)
    dependencies = python_import_dependencies(
        {name: sources[canonical] for name, canonical in resolved.items()}
    )
    graph = {name: set() for name in resolved.values()}
    for name, imports in dependencies.items():
        graph[resolved[name]].update(resolved[dependency] for dependency in imports)
    active, completed, cycles = [], set(), set()

    def visit(name: str) -> None:
        if name in active:
            cycle = active[active.index(name) :]
            rotations = [tuple(cycle[index:] + cycle[:index]) for index in range(len(cycle))]
            cycles.add(min(rotations))
        elif name not in completed:
            active.append(name)
            for dependency in sorted(graph[name]):
                visit(dependency)
            active.pop()
            completed.add(name)

    for name in sorted(graph):
        visit(name)
    return sorted(cycles)


def _included_script(name: str) -> bool:
    path = PurePosixPath(name)
    return (
        path.parts[0] in {"Scripts", "Cloudflare", ".githooks"}
        and not is_worker_generated(path)
        and (path.suffix in {".py", ".sh"} or path.parts[0] == ".githooks" and not path.suffix)
    )


def _collect_script_sources(
    root: Path, *, staged: bool, changed_only: bool
) -> tuple[dict[str, str], set[str] | None]:
    if not staged:
        sources = {
            path.relative_to(root).as_posix(): path.read_text(encoding="utf-8")
            for path in repository_script_paths(root, {".py", ".sh"})
        }
        return sources, None
    targets = None
    if changed_only:
        changed = set(
            filter(
                None,
                subprocess.check_output(
                    ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMRD"],
                    cwd=root,
                )
                .decode()
                .split("\0"),
            )
        )
        deleted = set(
            filter(
                None,
                subprocess.check_output(
                    ["git", "diff", "--cached", "--name-only", "-z", "--diff-filter=D"], cwd=root
                )
                .decode()
                .split("\0"),
            )
        )
        core_files = {
            "Scripts/checks/script_syntax.py",
            "Scripts/checks/code_style.py",
            "Scripts/workflow/validation_inputs.py",
            ".githooks/pre-commit",
        }
        if not any(name.endswith(".py") for name in deleted) and not (changed & core_files):
            targets = {name for name in changed if _included_script(name)}
            if not targets:
                return {}, set()
    needs_graph = targets is None or bool(targets)

    def wanted(name: str) -> bool:
        return _included_script(name) and (
            targets is None
            or name in targets
            or needs_graph
            and name.startswith("Scripts/")
            and name.endswith(".py")
        )

    raw = index_files(root, include=wanted)
    return {name: data.decode("utf-8") for name, data in raw.items() if wanted(name)}, targets


def _run_ruff_batch(ruff_targets: list[str], snippet_labels: dict[str, str]) -> list[str]:
    result = subprocess.run([*RUFF_ARGUMENTS, "--", *ruff_targets], capture_output=True, text=True)
    if not result.returncode:
        return []
    output = (result.stdout or result.stderr).strip()
    for temp_path, label in snippet_labels.items():
        output = output.replace(temp_path, label)
    return [line for line in output.splitlines() if line.strip()]


def python_syntax_findings(
    root: Path = ROOT, *, staged: bool = False, changed_only: bool = False
) -> list[str]:
    script_sources, targets = _collect_script_sources(
        root, staged=staged, changed_only=changed_only
    )
    if targets is not None and not targets and not script_sources:
        return []
    module_sources = {
        ".".join(
            rel.with_suffix("").parts[:-1] if rel.stem == "__init__" else rel.with_suffix("").parts
        ): source
        for name, source in script_sources.items()
        if name.startswith("Scripts/") and name.endswith(".py")
        for rel in [PurePosixPath(name).relative_to("Scripts")]
    }
    errors: list[str] = []
    snippet_dir = root / ".build/static-audit/ruff-batch"
    shutil.rmtree(snippet_dir, ignore_errors=True)
    snippet_dir.mkdir(parents=True, exist_ok=True)
    ruff_targets: list[str] = []
    snippet_labels: dict[str, str] = {}
    snippet_count = 0
    try:
        for name, source in sorted(script_sources.items()):
            if targets is not None and name not in targets:
                continue
            if name.endswith(".py"):
                try:
                    compile(source, name, "exec")
                except SyntaxError as error:
                    errors.append(f"{name}:{error.lineno or 1}: {error.msg}")
                    continue
                if name.startswith("Scripts/"):
                    errors.extend(banned_digest_findings(source, name))
                if staged:
                    snippet_count += 1
                    temp_file = snippet_dir / f"staged_{snippet_count}.py"
                    temp_file.write_text(source, encoding="utf-8")
                    ruff_targets.append(str(temp_file))
                    snippet_labels[str(temp_file)] = name
                else:
                    ruff_targets.append(str(root / name))
            else:

                def check_snippet(body: str, start: int, end: int, inline: bool) -> None:
                    nonlocal snippet_count
                    try:
                        compile(body, name, "exec")
                    except SyntaxError as error:
                        errors.append(f"{name}:{error.lineno or 1}: {error.msg}")
                        return
                    errors.extend(
                        missing_imports(
                            {**module_sources, ("__embedded__"): body}, only=("__embedded__")
                        )
                    )
                    if name.startswith("Scripts/"):
                        errors.extend(banned_digest_findings(body, name))
                    snippet_count += 1
                    temp_file = snippet_dir / f"embedded_{snippet_count}.py"
                    temp_file.write_text(body, encoding="utf-8")
                    ruff_targets.append(str(temp_file))
                    snippet_labels[str(temp_file)] = name

                try:
                    visit_python_shell(source, name, check_snippet)
                except SyntaxError as error:
                    errors.append(str(error))

        if ruff_targets and not errors:
            errors.extend(_run_ruff_batch(ruff_targets, snippet_labels))
    finally:
        shutil.rmtree(snippet_dir, ignore_errors=True)

    errors.extend(missing_imports(module_sources))
    cycles = sorted(
        {
            cycle
            for directory in {"", *(mod.rpartition(".")[0] for mod in module_sources)}
            for cycle in import_cycles(module_sources, directory)
        }
    )
    if cycles:
        errors.append(
            "维护脚本依赖需要单向组织："
            + "；".join(" → ".join((*cycle, cycle[0])) for cycle in cycles)
        )
    return errors
