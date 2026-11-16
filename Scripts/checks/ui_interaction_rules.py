"""Check UI interaction test mapping and image-only control accessibility labels."""

from __future__ import annotations

from collections import Counter
import json
from pathlib import Path
import re

from swift_scope_facts import is_test_source_path, normalized_test_id
from ui_design_specs import SWIFTUI_INTERACTION_KINDS as INTERACTION_KINDS
from ui_helpers import native_interaction_inventory
from ui_source_facts import ROOT, call_name, image_only_label_facts, view_scopes


def resolved_interaction_name(types, path, call):
    from swift_source_index import canonical_type_scope

    name = call["value"].removesuffix(".init")
    if call_name(name) in INTERACTION_KINDS:
        return call_name(name)
    resolved = types.terminal_name(path, name, call["scope"] + call.get("lexicalScope", []))
    parts = canonical_type_scope([resolved])
    return parts[-1] if parts else call_name(name)


def inventory_component_names(syntax: dict[str, dict], types: object) -> set[str]:
    target_modules = ("DesignSystemKit", "CommunityUI", "MediaKit")
    components = set()
    for path, facts in syntax.items():
        if not any(f"/{module}/" in path for module in target_modules):
            continue
        for scope in view_scopes(facts):
            matched = any(
                resolved_interaction_name(types, path, call) in INTERACTION_KINDS
                and call["scope"][: len(scope)] == scope
                for call in facts["calls"]
            )
            if matched:
                components.add(scope[0])
    return components


def interaction_source_inventory(syntax: dict[str, dict]) -> dict[str, dict[str, int]]:
    from swift_type_index import SwiftTypeIndex

    types = getattr(syntax, "types", None) or SwiftTypeIndex(syntax)
    components = inventory_component_names(syntax, types)
    inventory = {}
    for path, facts in syntax.items():
        if is_test_source_path(path, ROOT):
            continue
        for scope in {tuple(call["scope"]) for call in facts["calls"]}:
            controls = Counter(
                resolved_interaction_name(types, path, call)
                for call in facts["calls"]
                if tuple(call["scope"]) == scope
                and resolved_interaction_name(types, path, call) in INTERACTION_KINDS | components
                and call["value"] not in {"onSubmit", "onDelete", "onMove"}
            )
            if controls:
                inventory[
                    Path(path).relative_to(ROOT).as_posix() + ":" + (".".join(scope) or "global")
                ] = dict(sorted(controls.items()))
    for source, controls in native_interaction_inventory(syntax, types=types).items():
        inventory[source] = dict(sorted((Counter(inventory.get(source, {})) + controls).items()))
    return dict(sorted(inventory.items()))


def _extract_journeys(entry) -> set[str]:
    if entry is None:
        return set()
    if isinstance(entry, tuple):
        return set(entry[1])
    if isinstance(entry, dict):
        return set(entry.get("tests", ()))
    return set(entry)


def journeys_for_source(documented: dict, source: str) -> set[str]:
    if source in documented:
        return _extract_journeys(documented[source])
    return _extract_journeys(documented.get(source.split(":", 1)[0]))


def manual_source_matches(source: str, journey: str) -> bool:
    return (
        journey == "manual:watch"
        and source.startswith("BIT101Watch/")
        or journey == "manual:widget"
        and source.startswith(("BIT101ScheduleWidgets/", "BIT101WatchWidgets/"))
    )


def source_inventory_findings(
    syntax: dict[str, dict], documented: dict, tests: set[str]
) -> list[str]:
    actual_scopes = set(interaction_source_inventory(syntax))
    actual_files = {source.split(":", 1)[0] for source in actual_scopes}
    errors = []
    valid_targets = tests | {"manual:watch", "manual:widget", "manual:web-interactions"}
    for file_path in sorted(actual_files):
        matching_keys = [
            key for key in documented if key == file_path or key.startswith(file_path + ":")
        ]
        journeys = set().union(*(_extract_journeys(documented[key]) for key in matching_keys))
        if not journeys or any(journey not in valid_targets for journey in journeys):
            errors.append(f"UI 源码交互需要验收归属：{file_path}")
        for journey in sorted(journeys):
            if journey.startswith("manual:") and not manual_source_matches(file_path, journey):
                errors.append(f"UI 手工验收归属需要匹配平台：{file_path} · {journey}")
    for key in sorted(documented):
        active = key in actual_scopes if ":" in key else key in actual_files
        if not active:
            errors.append(f"UI 源码交互清单需要清理：{key}")
    return errors


def configured_interactions() -> dict[str, set[str]]:
    records = json.loads((ROOT / "Scripts/ui-interactions.json").read_text(encoding="utf-8"))
    return {source: _extract_journeys(record) for source, record in records.items()}


def check_ui_test_inventory(errors: list[str], syntax: dict[str, dict]) -> None:
    """Keep the interaction map aligned with every executable UI journey."""
    from validation_test_areas import test_inventory

    actual = {normalized_test_id(test) for test in test_inventory("ui")}
    document = (ROOT / "docs/UI_INTERACTION_COVERAGE.md").read_text()
    documented = set(re.findall(r"\b(\w+UITests/test\w+)\b", document))
    sources = configured_interactions()
    documented.update(
        test
        for entry in sources.values()
        for test in _extract_journeys(entry)
        if not test.startswith("manual:")
    )
    errors.extend(f"UI interaction map missing: {name}" for name in sorted(actual - documented))
    errors.extend(
        f"UI interaction map references an absent journey: {name}"
        for name in sorted(documented - actual)
    )
    errors.extend(source_inventory_findings(syntax, sources, actual))


def check_accessibility_coverage(errors: list[str], syntax: dict[str, dict]) -> None:
    for path, facts in syntax.items():
        if not path.startswith(str(ROOT) + "/") or "/BIT101-iOSTests/" in path:
            continue
        for invocation in image_only_label_facts(facts):
            errors.append(
                f"{Path(path).relative_to(ROOT)}: {'.'.join(invocation['scope'])} "
                f"图片型操作控件需提供 accessibilityLabel（"
                f"{invocation['value'][:96].replace(chr(10), ' ')}）"
            )
