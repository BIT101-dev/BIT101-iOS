"""Resolve compilation units, source fact queries and visible Swift variables."""

from functools import cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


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
    return next((part for part in reversed(parts) if part in roots), "fixture")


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
