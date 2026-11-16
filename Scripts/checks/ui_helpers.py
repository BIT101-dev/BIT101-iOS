"""Shared symbol resolution, native UIKit control facts, and text candidate report helpers."""

from collections import Counter
from functools import cache
from pathlib import Path
import re

from swift_source_index import (
    FACTS_BY_SOURCE,
    canonical_type_scope,
    expected_argument_types,
    swift_code,
    swift_syntax_index,
)
from swift_type_index import SwiftBindingTypes, SwiftTypeIndex

ROOT = Path(__file__).resolve().parents[2]

NATIVE_INTERACTION_ACTIONS = {
    "UIAction": "tap",
    "UIButton": "tap",
    "UIBarButtonItem": "tap",
    "UITextField": "input",
    "UITextView": "input",
    "UISwitch": "tap",
    "UISlider": "drag",
    "UIStepper": "tap",
    "UISegmentedControl": "selection",
    "UIPageControl": "selection",
    "UIPickerView": "selection",
    "UIDatePicker": "selection",
    "UIScrollView": "scroll",
    "UITapGestureRecognizer": "tap",
    "UILongPressGestureRecognizer": "press",
    "UIPanGestureRecognizer": "pan",
    "UIPinchGestureRecognizer": "pinch",
    "UISwipeGestureRecognizer": "swipe",
    "UIRotationGestureRecognizer": "rotate",
}
NATIVE_INTERACTION_KINDS = set(NATIVE_INTERACTION_ACTIONS)
LITERAL = r'"((?:[^"\\]|\\.)+)"'


@cache
def mask_comments(source: str) -> str:
    return swift_code(source, keep_literals=True)


def _string_literal_value(expression: str) -> str | None:
    expression = expression.strip()
    match = re.fullmatch(r'"([^"\\\n]*)"', expression)
    if match:
        return match.group(1)
    match = re.fullmatch(r'(?P<hashes>#+)"(?P<value>[^"\\\n]*)"(?P=hashes)', expression)
    return match.group("value") if match else None


def _skip_swift_string(source: str, start: int) -> int | None:
    quote_start = start
    while quote_start < len(source) and source[quote_start] == "#":
        quote_start += 1
    if quote_start >= len(source) or source[quote_start] != '"':
        return None
    hashes = source[start:quote_start]
    quote = '"""' if source.startswith('"""', quote_start) else '"'
    terminator = quote + hashes
    index = quote_start + len(quote)
    while index < len(source):
        if not hashes and source[index] == "\\":
            index += 2
            continue
        if source.startswith(terminator, index):
            return index + len(terminator)
        index += 1
    return None


def _top_level_ternary(expression: str) -> tuple[str, str] | None:
    depths = {"(": 0, "[": 0, "{": 0}
    closing = {")": "(", "]": "[", "}": "{"}
    question = None
    index = 0
    while index < len(expression):
        string_end = _skip_swift_string(expression, index)
        if string_end is not None:
            index = string_end
            continue
        character = expression[index]
        if character in depths:
            depths[character] += 1
        elif character in closing:
            depths[closing[character]] -= 1
        elif not any(depths.values()) and character == "?":
            if (
                expression.startswith(("?.", "??"), index)
                or index > 0
                and expression[index - 1] == "?"
            ):
                index += 1
                continue
            question = index
            break
        index += 1
    if question is None:
        return None

    nested_questions = 0
    depths = {"(": 0, "[": 0, "{": 0}
    index = question + 1
    while index < len(expression):
        string_end = _skip_swift_string(expression, index)
        if string_end is not None:
            index = string_end
            continue
        character = expression[index]
        if character in depths:
            depths[character] += 1
        elif character in closing:
            depths[closing[character]] -= 1
        elif not any(depths.values()):
            if character == "?" and not expression.startswith(("?.", "??"), index):
                nested_questions += 1
            elif character == ":":
                if nested_questions == 0:
                    return expression[question + 1 : index].strip(), expression[index + 1 :].strip()
                nested_questions -= 1
        index += 1
    return None


def _outer_parenthesized_expression(expression: str) -> str:
    expression = expression.strip()
    while expression.startswith("(") and expression.endswith(")"):
        depth = 0
        closes_at_end = False
        index = 0
        while index < len(expression):
            string_end = _skip_swift_string(expression, index)
            if string_end is not None:
                index = string_end
                continue
            if expression[index] == "(":
                depth += 1
            elif expression[index] == ")":
                depth -= 1
                if depth == 0:
                    closes_at_end = index == len(expression) - 1
                    break
            index += 1
        if not closes_at_end:
            break
        expression = expression[1:-1].strip()
    return expression


def static_symbol_values(
    expression: str,
    facts: dict,
    scope: list[str],
    resolving: frozenset[str] = frozenset(),
) -> list[str]:
    expression = _outer_parenthesized_expression(mask_comments(expression))
    if re.search(r"\\#*\(", expression):
        return []
    literal = _string_literal_value(expression)
    if literal is not None:
        return [literal]

    conditional = _top_level_ternary(expression)
    if conditional:
        then_values = static_symbol_values(conditional[0], facts, scope, resolving)
        else_values = static_symbol_values(conditional[1], facts, scope, resolving)
        return then_values + else_values if then_values and else_values else []

    variable = re.fullmatch(r"(?:self\.)?([A-Za-z_][A-Za-z0-9_]*)", expression)
    if variable:
        name = variable.group(1)
        if name in resolving:
            return []
        bindings = []
        for binding in facts.get("bindings", []):
            if binding["scope"] != scope:
                continue
            match = re.match(
                rf"(?:let\s+|var\s+)?{re.escape(name)}\s*=\s*(.+)$", binding["value"], re.S
            )
            if match:
                bindings.append(match.group(1).strip())
        if len(bindings) == 1:
            return static_symbol_values(bindings[0], facts, scope, resolving | {name})
        return []

    called_function = re.match(r"([A-Za-z_][A-Za-z0-9_]*)\s*\(", expression)
    if called_function and expression.endswith(")"):
        function_name = called_function.group(1)
        if function_name in resolving:
            return []
        functions = [
            function
            for function in facts.get("functions", [])
            if function["scope"] == scope
            and re.search(rf"\bfunc\s+{re.escape(function_name)}\s*\(", function["value"])
        ]
        if len(functions) != 1:
            return []
        return_expressions = [
            item["value"]
            for item in facts.get("functionReturns", [])
            if item["name"] == function_name and item["scope"] == scope
        ]
        if not return_expressions:
            return []
        values = []
        for returned in return_expressions:
            branch_values = static_symbol_values(
                returned, facts, scope, resolving | {function_name}
            )
            if not branch_values:
                return []
            values.extend(branch_values)
        return values
    return []


def extract_candidate_expressions(call: dict, facts: dict, name: str, label: str) -> list[str]:
    arguments = call.get("arguments", [])
    labels = call.get("argumentLabels", [])
    if name in {"AppEmptyState", "AppFailureState"}:
        return [arguments[i] for i, item in enumerate(labels) if item == "message"]

    all_labels = labels + call.get("trailingClosureLabels", [])
    ranges = [call["argumentRanges"][i] for i, item in enumerate(labels) if item == label]
    ranges.extend(
        [start, end] for i, start, end in call.get("closureArguments", []) if all_labels[i] == label
    )
    return [
        text["arguments"][0]
        for text in facts["invocations"]
        if text["calledExpression"] in {"Text", "SwiftUI.Text"}
        and text.get("arguments")
        and any(start <= text["start"] < end for start, end in ranges)
    ]


def write_report(root: Path, shared_syntax: dict[str, dict] | None = None) -> None:
    production_roots = tuple(
        root / name
        for name in (
            "Modules",
            "BIT101-iOS",
            "BIT101ScheduleWidgets",
            "BIT101Watch",
            "BIT101WatchWidgets",
        )
    )
    report = root / ".build/explanatory-text-report.txt"
    approved_texts = {
        "换个关键词试试。",
        "请稍候",
        "先选定校区和教学楼，再刷新一次。",
        "先获取乐学日程，或手动添加一条。",
        "点击右上角的加号可以先新增一个。",
        "请调整学期或种类筛选条件。",
    }

    footer_items: list[tuple[str, int, list[str]]] = []
    description_items: list[tuple[str, int, list[str]]] = []
    paths = sorted(
        path for source_root in production_roots for path in source_root.rglob("*.swift")
    )
    if shared_syntax is not None and all(str(path) in shared_syntax for path in paths):
        index = shared_syntax
    else:
        sources = {str(path): path.read_text(encoding="utf-8") for path in paths}
        index = (
            {name: FACTS_BY_SOURCE[source] for name, source in sources.items()}
            if all(source in FACTS_BY_SOURCE for source in sources.values())
            else swift_syntax_index(paths)
        )
    for path in paths:
        facts = index[str(path)]
        source = facts["source"].encode("utf-8")
        relative_path = path.relative_to(root).as_posix()

        def approved(expression: str) -> bool:
            return (
                expression == "nil"
                or expression.startswith('"')
                and expression[1:-1] in approved_texts
            )

        for call in facts["invocations"]:
            name = call["calledExpression"].removeprefix("SwiftUI.")
            if name not in {
                "Section",
                "ContentUnavailableView",
                "AppEmptyState",
                "AppFailureState",
            }:
                continue
            label = "footer" if name == "Section" else "description"
            if label == "footer" and path.name == "ErrorReportSupport.swift":
                continue
            expressions = extract_candidate_expressions(call, facts, name, label)
            expressions = [expression for expression in expressions if not approved(expression)]
            if expressions:
                items = footer_items if label == "footer" else description_items
                items.append(
                    (relative_path, source.count(b"\n", 0, call["start"]) + 1, expressions)
                )

    lines = [
        "# List/Form 与 ContentUnavailableView 解释文案审查候选",
        "# 扫描 Section footer 和 ContentUnavailableView description。",
        "",
        "## Section footer",
    ]
    for path, line, expressions in footer_items:
        lines.append(f"- {path}:{line}")
        lines.extend(f"  - Text({expression})" for expression in expressions)

    lines.append("")
    lines.append("## ContentUnavailableView description")
    for path, line, expressions in description_items:
        lines.append(f"- {path}:{line}")
        lines.extend(f"  - Text({expression})" for expression in expressions)

    report.parent.mkdir(parents=True, exist_ok=True)
    report.write_text("\n".join(lines) + "\n", encoding="utf-8")


def _binding_candidate_type(binding: dict, call_start: int) -> str | None:
    start = binding["start"]
    if start <= call_start < start + len(binding["value"].encode()):
        typed = re.match(r"\w+\s*:\s*([^=]+)=", binding["value"])
        if typed:
            return typed[1].strip()
    return None


def _init_candidates(facts: dict, call: dict, bindings: object, path: str) -> list[str]:
    candidates = expected_argument_types(facts, call, context=bindings, path=path)
    returns = [
        value for value in facts.get("functionReturns", []) if value["start"] == call["start"]
    ]
    matching_names = {(v["name"], tuple(v["scope"])) for v in returns}
    candidates += [
        fn.get("returnType", "")
        for fn in facts.get("functionRanges", [])
        if fn["start"] <= call["start"] < fn["end"]
        and (fn["name"], tuple(fn["scope"])) in matching_names
    ]
    for binding in facts.get("bindings", []):
        cand = _binding_candidate_type(binding, call["start"])
        if cand:
            candidates.append(cand)
    return candidates


def _resolve_candidate_kind(
    types, path: str, call: dict, candidate: str, constructor_names: set[str]
) -> tuple[str | None, tuple | None]:
    parts = canonical_type_scope([candidate])
    if not parts or parts[-1] not in constructor_names:
        return None, None
    scope = call["scope"] + call.get("lexicalScope", [])
    owner = types.resolve(path, candidate, scope)
    terminal = types.terminal_name(path, candidate, scope)
    parts = canonical_type_scope([terminal])
    if parts and parts[-1] in NATIVE_INTERACTION_KINDS:
        return parts[-1], owner
    bases = types.bases(owner) if owner else set()
    for base in sorted(bases):
        unprefixed = base.removeprefix("UIKit.")
        if unprefixed in NATIVE_INTERACTION_KINDS:
            return unprefixed, owner
    return None, None


def _is_space_or_custom_bar_item(call_value: str) -> bool:
    space_pattern = (
        r"\b(?:systemItem|barButtonSystemItem):\s*"
        r"(?:UIBarButtonItem\.SystemItem)?\.(?:flexibleSpace|fixedSpace)\b"
    )
    return bool(re.search(space_pattern, call_value) or re.search(r"\bcustomView:", call_value))


def _is_non_editable_binding(binding: dict, call: dict, expressions: list[dict]) -> bool:
    start = binding["start"]
    if not (start <= call["start"] < start + len(binding["value"].encode())):
        return False
    name = re.escape(binding.get("bindingName", ""))
    pattern = name + r"\.isEditable\s*=\s*false"
    scope = call["scope"]
    lexical = binding.get("lexicalScope", [])
    return any(
        val["scope"] == scope
        and val.get("lexicalScope", []) == lexical
        and re.fullmatch(pattern, val["value"])
        for val in expressions
    )


def _is_read_only_text_view(facts: dict, call: dict) -> bool:
    expressions = facts.get("expressions", [])
    return any(_is_non_editable_binding(b, call, expressions) for b in facts.get("bindings", []))


def native_controls(syntax: dict, types: SwiftTypeIndex | None = None, bindings: object = None):
    types = types or getattr(syntax, "types", None) or SwiftTypeIndex(syntax)
    bindings = bindings or getattr(syntax, "bindings", None) or SwiftBindingTypes(syntax, types)
    constructor_names = NATIVE_INTERACTION_KINDS | {
        owner[-1]
        for namespace, owner in types.records
        if (namespace, owner) in types.aliases
        or any(
            base.removeprefix("UIKit.") in NATIVE_INTERACTION_KINDS
            for base in types.bases((namespace, owner))
        )
    }
    for path, facts in syntax.items():
        if any(
            Path(path).is_relative_to(ROOT / root)
            for root in ("ModuleTests", "BIT101-iOSTests", "BIT101-iOSUITests")
        ):
            continue
        for call in facts.get("invocations", []):
            called = call["value"].split("(", 1)[0].strip()
            if called == ".init":
                candidates = _init_candidates(facts, call, bindings, path)
            else:
                candidates = [called.removesuffix(".init")]
            for candidate in candidates:
                kind, owner = _resolve_candidate_kind(
                    types, path, call, candidate, constructor_names
                )
                if not kind:
                    continue
                if kind == "UIBarButtonItem" and _is_space_or_custom_bar_item(call["value"]):
                    continue
                action = NATIVE_INTERACTION_ACTIONS[kind]
                if kind == "UITextView" and _is_read_only_text_view(facts, call):
                    action = "tap"
                yield path, facts, dict(call, name=kind, owner=owner, nativeAction=action)
                break


def native_interaction_inventory(syntax: dict, types: SwiftTypeIndex | None = None) -> dict:
    inventory = {}
    for path, _, call in native_controls(syntax, types=types):
        source = (
            Path(path).relative_to(ROOT).as_posix() + ":" + (".".join(call["scope"]) or "global")
        )
        inventory.setdefault(source, Counter())[call["name"]] += 1
    return inventory


def native_selector(syntax, types, path, facts, call):
    action = call["nativeAction"]
    end = call["start"] + len(call["value"].encode())
    bindings = [
        binding
        for binding in facts.get("bindings", [])
        if binding["start"] <= call["start"] < binding["start"] + len(binding["value"].encode())
    ]
    binding = min(bindings, key=lambda value: len(value["value"])) if bindings else None
    setup = [
        value["value"]
        for value in facts.get("invocations", [])
        if binding
        and value["scope"] == call["scope"]
        and value.get("calledExpression", "").removeprefix("self.")
        == binding.get("bindingName", "") + ".addTarget"
    ]
    targets = re.findall(
        r"#selector\(\s*(?:[\w.]+\.)?(\w+)\s*(?:\(|\))", " ".join([call["value"], *setup])
    )
    ranges = [(call["start"], end)] + [
        (function["start"], function["end"])
        for function in facts.get("functionRanges", [])
        if function["scope"] == call["scope"] and function["name"] in targets
    ]
    for invocation in facts.get("invocations", []):
        if not any(start <= invocation["start"] < finish for start, finish in ranges):
            continue
        marker = re.fullmatch(
            r"(?:self\??\.)?interactionEvidence\??\(\s*"
            + LITERAL
            + r"\s*,\s*"
            + LITERAL
            + r"\s*\)",
            invocation["value"],
        )
        if marker and marker[2] == action:
            return ("identifier", (marker[1],)), "callback:" + marker[1]
    if call["name"] == "UIAction":
        identifier = re.search(
            r"\bidentifier:\s*(?:UIAction\.)?Identifier\(\s*" + LITERAL + r"\s*\)", call["value"]
        )
        title = re.search(r"\btitle:\s*" + LITERAL, call["value"])
        selector = identifier or title
        return (
            (("identifier" if identifier else "label", (selector[1],)), call["value"])
            if selector
            else (None, call["value"])
        )
    if binding:
        name = binding.get("bindingName", "")
        expressions = [
            value
            for value in facts.get("expressions", [])
            if value["scope"] == call["scope"]
            and value.get("lexicalScope", []) == binding.get("lexicalScope", [])
        ]
        for value in expressions:
            identifier = re.fullmatch(
                re.escape(name) + r"\.accessibilityIdentifier\s*=\s*" + LITERAL, value["value"]
            )
            if identifier:
                return ("identifier", (identifier[1],)), "binding:" + path + ":" + str(
                    binding["start"]
                )
    owner = call.get("owner")
    if call["name"].endswith("GestureRecognizer"):
        owner = types.resolve(path, ".".join(call["scope"]), aliases=False)
    if owner:
        declaration_facts = syntax[types.paths[owner]]
        for value in declaration_facts.get("expressions", []):
            if canonical_type_scope(value["scope"]) != owner[1]:
                continue
            identifier = re.fullmatch(
                r"(?:self\.)?accessibilityIdentifier\s*=\s*" + LITERAL, value["value"]
            )
            if identifier:
                return ("identifier", (identifier[1],)), "UIKit:" + repr(owner)
    return None, call["value"]


def native_runtime_controls(syntax: dict, types: SwiftTypeIndex | None = None) -> dict:
    types = types or getattr(syntax, "types", None) or SwiftTypeIndex(syntax)
    result = {}
    for path, facts, call in native_controls(syntax, types=types):
        selector, carrier = native_selector(syntax, types, path, facts, call)
        result.setdefault(path, []).append(
            dict(call, invocation=call["value"], expression=carrier, nativeSelector=selector)
        )
    return result
