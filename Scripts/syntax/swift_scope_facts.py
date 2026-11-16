"Resolve compilation units, source fact queries, visible variables, and shared call-graph closures."

from collections import deque
from contextlib import contextmanager
import fcntl
from functools import cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TEST_SOURCE_ROOTS = ("ModuleTests", "BIT101-iOSTests", "BIT101-iOSUITests")


def is_test_source_path(path: str | Path, root: Path = ROOT) -> bool:
    candidate = Path(path)
    if candidate.is_absolute():
        return any(candidate.is_relative_to(root / name) for name in TEST_SOURCE_ROOTS)
    return bool(candidate.parts) and candidate.parts[0] in TEST_SOURCE_ROOTS


def is_design_system_token_scope(scope: list[str] | tuple[str, ...]) -> bool:
    return bool(scope) and scope[0] == "AppDesignSystem"


def enclosing_functions(functions: list[dict], offset: int) -> list[dict]:
    result = []
    for function in functions:
        start_offset = function.get("bodyStart")
        if start_offset is None:
            start_offset = function["start"]
        if start_offset <= offset < function["end"]:
            result.append(function)
    return result


def forward_reachable(seeds, adjacency) -> set:
    visited = set(seeds)
    queue = deque(visited)
    lookup = adjacency if callable(adjacency) else lambda node: adjacency.get(node, ())
    while queue:
        current = queue.popleft()
        for target in lookup(current):
            if target not in visited:
                visited.add(target)
                queue.append(target)
    return visited


def reverse_reachable(seeds, forward_edges: dict) -> set:
    reverse_edges: dict = {}
    for caller, callees in forward_edges.items():
        for callee in callees:
            reverse_edges.setdefault(callee, []).append(caller)
    return forward_reachable(seeds, reverse_edges)


def inherited_type_closure(seeds: set, candidates, resolve_parents) -> set:
    closed = set(seeds)
    while True:
        added = {
            owner
            for owner in set(candidates) - closed
            if owner and any(parent in closed for parent in resolve_parents(owner))
        }
        if not added:
            return closed
        closed.update(added)


def ast_has_identifier(facts: dict, name: str) -> bool:
    return name in facts["identifiers"]


def relative(path: Path) -> str:
    return path.relative_to(ROOT).as_posix()


def owner_scopes(syntax_index: dict[str, dict], owner: str) -> list[tuple[dict, list[str]]]:
    return [
        (facts, declaration["scope"] + [declaration["name"]])
        for facts in syntax_index.values()
        for declaration in facts["declarations"]
        if declaration["name"] == owner
        and declaration["kind"] in {"struct", "class", "actor", "extension"}
    ]


def owner_has_call(syntax_index: dict[str, dict], owner: str, call_name: str) -> bool:
    return any(
        any(
            (call["value"] == call_name or call["value"].endswith("." + call_name))
            and call["scope"] == scope
            for call in facts["calls"]
        )
        for facts, scope in owner_scopes(syntax_index, owner)
    )


@cache
def package_target_paths() -> dict:
    from validation_inputs import manifest_targets, read_manifest

    return manifest_targets(read_manifest(ROOT))


def compilation_unit(path: str) -> str:
    parts = Path(path).parts
    for directory in ("Modules", "ModuleTests"):
        if directory not in parts:
            continue
        offset = parts.index(directory)
        if directory == "Modules":
            return parts[offset + 1]
        relative_path = Path(*parts[offset:])
        for name, target in package_target_paths().items():
            if relative_path.is_relative_to(target["path"]):
                return name
        raise ValueError(f"包级测试源码需要归属已声明的 SwiftPM target：{path}")
    from validation_inputs import NATIVE_PRODUCT_ROOTS, NATIVE_TEST_ROOTS

    roots = set(NATIVE_PRODUCT_ROOTS + NATIVE_TEST_ROOTS)
    return next((part for part in reversed(parts) if part in roots), "preset")


def canonical_type_scope(names: list[str]) -> tuple[str, ...]:
    return _canonical_type_scope(tuple(names))


@cache
def _canonical_type_scope(names: tuple[str, ...]) -> tuple[str, ...]:
    parts = []
    for name in names:
        nominal, depth = [], 0
        for index, character in enumerate(name):
            if character == "<":
                depth += 1
            elif character == ">" and (index == 0 or name[index - 1] != "-"):
                depth -= 1
            elif depth == 0 and not character.isspace():
                nominal.append(character)
        parts.extend("".join(nominal).split("."))
    return tuple(parts)


def visible_variables(
    facts: dict, reference: dict, name: str, explicit_self: bool = False
) -> list[dict]:
    lexical = reference.get("lexicalScope", [])
    candidates = [
        variable
        for variable in facts["typedVariables"]
        if variable["name"] == name
        and canonical_type_scope(reference["scope"])[: len(canonical_type_scope(variable["scope"]))]
        == canonical_type_scope(variable["scope"])
        and lexical[: len(variable.get("lexicalScope", []))] == variable.get("lexicalScope", [])
        and (
            not variable.get("visibilityRange")
            or variable["visibilityRange"][0] <= reference["start"] < variable["visibilityRange"][1]
        )
        and (not variable.get("lexicalScope") or variable.get("start", 0) <= reference["start"])
        and not (
            explicit_self
            and any(
                function["scope"] == variable["scope"]
                and function["start"] <= variable.get("start", 0) < function["end"]
                for function in facts["functionRanges"]
            )
        )
    ]
    return sorted(
        candidates,
        key=lambda variable: (
            len(variable["scope"]),
            len(variable.get("lexicalScope", [])),
            variable.get("start", 0),
        ),
    )


def normalized_test_id(identifier: str) -> str:
    base = identifier.strip().split("(", 1)[0]
    parts = [part for part in base.split("/") if part]
    return "/".join(parts[-2:]) if len(parts) >= 2 else base


@contextmanager
def file_lock(*, path: Path):
    lock_path = path.with_suffix(".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        yield
