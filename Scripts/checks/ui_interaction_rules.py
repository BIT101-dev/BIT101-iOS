"""Check shared UI source rules."""

from __future__ import annotations
from pathlib import Path
from collections import Counter
import json
import re
from swift_scope_facts import is_test_source_path
from ui_source_facts import (
    ROOT,
    call_name,
    image_only_label_facts,
    view_scopes,
)
from ui_design_contracts import (
    SWIFTUI_INTERACTION_KINDS as INTERACTION_KINDS,
    SWIFTUI_CONTROL_ACTIONS,
    SWIFTUI_MODIFIER_ACTIONS,
    SWIFTUI_GESTURE_MODIFIERS,
)
from ui_helpers import (
    native_interaction_inventory,
    native_runtime_controls,
)

IDENTITY_SCOPE = "testCaseNavigationPresentationAndOccurrence"


def has_action_evidence(inventory: dict) -> bool:
    """Mounted instances bind real actions; source contracts define interaction coverage."""
    if (
        not isinstance(inventory, dict)
        or inventory.get("scope") != "mounted-controls"
        or inventory.get("identityScope") != IDENTITY_SCOPE
    ):
        return False
    observed, visited = inventory.get("observed"), inventory.get("visited")
    controls, pending = inventory.get("visitedControls"), inventory.get("pending")
    if (
        type(observed) is not int
        or type(visited) is not int
        or not 0 < visited <= observed
        or not isinstance(controls, list)
        or len(controls) != visited
        or not isinstance(pending, list)
        or any(not isinstance(key, str) or not key for key in pending)
        or len(pending) != len(set(pending))
        or len(pending) != observed - visited
    ):
        return False
    identities = set()
    for control in controls:
        if (
            not isinstance(control, dict)
            or not isinstance(control.get("instance"), str)
            or not control["instance"]
            or not isinstance(control.get("scope"), str)
            or not control["scope"]
            or not isinstance(control.get("actions"), list)
            or not control["actions"]
            or any(
                not isinstance(action, str) or not action.strip() for action in control["actions"]
            )
        ):
            return False
        identities.add(control["instance"])
    return len(identities) == visited and identities.isdisjoint(pending)


def merge_ui_inventory(snapshots: list[dict], processes: set[str]) -> dict:
    observed, disabled, checked, unidentified = set(), set(), set(), set()
    visited = {}
    captured = set()
    for snapshot in snapshots:
        process = snapshot.get("processIdentifier")
        if (
            type(process) is not int
            or process <= 0
            or snapshot.get("scope") != "mounted-controls"
            or snapshot.get("identityScope") != IDENTITY_SCOPE
        ):
            raise ValueError("UI 库存需要所属 App 进程及完整身份范围。")
        captured.add(str(process))
        prefix = f"{process}:"
        for key, destination in (
            ("observedControls", observed),
            ("disabledControls", disabled),
            ("checkedDisabledControls", checked),
            ("unidentifiedInstances", unidentified),
        ):
            values = snapshot.get(key)
            if not isinstance(values, list) or any(
                not isinstance(value, str) or not value for value in values
            ):
                raise ValueError(f"UI 库存需要完整的 {key} 标识集合。")
            destination.update(prefix + value for value in values)
        controls = snapshot.get("visitedControls")
        if not isinstance(controls, list):
            raise ValueError("UI 库存需要访问记录。")
        for control in controls:
            if (
                not isinstance(control, dict)
                or not isinstance(control.get("instance"), str)
                or not control["instance"]
                or not isinstance(control.get("actions"), list)
                or not control["actions"]
                or any(
                    not isinstance(action, str) or not action.strip()
                    for action in control["actions"]
                )
            ):
                raise ValueError("UI 访问记录需要独立身份与动作。")
            instance = prefix + control["instance"]
            actions = set(visited.get(instance, {}).get("actions", [])) | set(control["actions"])
            visited[instance] = dict(control, instance=instance, actions=sorted(actions))
    if not captured or captured != processes:
        raise ValueError("UI 库存需要覆盖本批全部交互场景 App 进程。")
    if visited.keys() - observed:
        raise ValueError("UI 访问记录需要对应先前捕获的控件观察。")
    return {
        "scope": "mounted-controls",
        "identityScope": IDENTITY_SCOPE,
        "processIdentifiers": sorted(captured),
        "observed": len(observed),
        "visited": len(visited),
        "pending": sorted(observed - visited.keys()),
        "visitedControls": [visited[key] for key in sorted(visited)],
        "disabledObserved": len(disabled),
        "pendingDisabled": sorted(disabled - checked),
        "unidentifiedControls": len(unidentified),
    }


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


def manual_source_matches(source: str, journey: str) -> bool:
    return (
        journey == "manual:watch"
        and source.startswith("BIT101Watch/")
        or journey == "manual:widget"
        and source.startswith(("BIT101ScheduleWidgets/", "BIT101WatchWidgets/"))
    )


def configured_interactions() -> dict[str, set[str]]:
    records = json.loads((ROOT / "Scripts/ui-interactions.json").read_text(encoding="utf-8"))
    return {source: _extract_journeys(record) for source, record in records.items()}


def interaction_selector(control: dict, syntax: dict) -> tuple[str, tuple[str, ...]] | None:
    if "nativeSelector" in control:
        return control["nativeSelector"]
    literal = r'"((?:[^"\\]|\\.)+)"'
    if control["name"] in {"refreshable", "onSubmit", "onDelete", "onMove"}:
        marker = re.search(
            r"interactionEvidence\??\(\s*" + literal, control.get("callback", control["invocation"])
        )
        return ("identifier", (marker[1],)) if marker else None
    modifiers = control.get("modifiers", control["expression"])
    identifiers = re.findall(r"\.accessibilityIdentifier\(\s*" + literal + r"\s*\)", modifiers)
    if identifiers:
        return "identifier", (identifiers[-1],)
    forwarded = re.search(
        r"\.accessibilityIdentifier\(\s*(\w+)\s*\?\?\s*" + literal + r"\s*\)", modifiers
    )
    if forwarded:
        names = {forwarded[2]}
        for facts in syntax.values():
            for call in facts.get("invocations", []):
                if control["scope"] and call_name(call["value"]) == control["scope"][-1]:
                    names.update(
                        re.findall(
                            r"\b" + re.escape(forwarded[1]) + r":\s*" + literal, call["value"]
                        )
                    )
        return "identifier", tuple(sorted(names))
    label = re.search(r"\.accessibilityLabel\(\s*" + literal + r"\s*\)", modifiers)
    if ".accessibilityLabel(" in modifiers and not label:
        return None
    title = (
        re.match(r"\w+\(\s*" + literal, control.get("carrierInvocation", control["invocation"]))
        if control.get("hasTextTitle")
        else None
    )
    label_content = re.search(r"\b(?:Text|Label|LabeledContent)\(\s*" + literal, control["label"])
    prompt = re.search(r"AppInputPrompt\.text\(\s*" + literal + r"\s*\)", control["invocation"])
    selector = label or title or label_content or prompt
    return ("label", (selector[1],)) if selector else None


def gesture_actions(control: dict, facts: dict, types, path: str) -> set[str]:
    kinds = {
        "MagnificationGesture": "pinch",
        "MagnifyGesture": "pinch",
        "RotationGesture": "rotate",
        "LongPressGesture": "press",
        "TapGesture": "tap",
        "DragGesture": "pan",
    }
    invocation = next(
        (
            node
            for node in facts.get("invocations", [])
            if node["start"] == control["start"] and node.get("value") == control["invocation"]
        ),
        None,
    )
    if not invocation or not invocation.get("argumentRanges"):
        return {"pan"}
    start, end = invocation["argumentRanges"][0]
    closures = facts.get("callableRanges", []) + facts.get("inlineClosureRanges", [])
    return {
        kinds[name]
        for node in facts.get("invocations", [])
        if start <= node["start"] < end
        and not any(
            start <= closure["start"] <= node["start"] < closure["end"] for closure in closures
        )
        if (
            name := types.terminal_name(
                path, node.get("calledExpression", ""), node["scope"]
            ).removeprefix("SwiftUI.")
        )
        in kinds
    } or {"pan"}


def resolve_control_action(
    control: dict, gestures: set[str], actions: dict[str, str], native_actions: dict[str, str]
) -> str:
    native = control.get("nativeAction")
    if native:
        return native
    name = control["name"]
    if name == "onTapGesture":
        return "tap"
    if name == "onLongPressGesture":
        return "press"
    if name in gestures:
        return "gesture"
    return actions.get(name, native_actions.get(name, ""))


def source_runtime_interaction_findings(
    syntax: dict[str, dict], documented: dict[str, tuple[dict, set]], evidence: list[dict]
) -> list[str]:
    from validation_compilation import active_swift_source
    from swift_type_index import SwiftTypeIndex

    types = getattr(syntax, "types", None) or SwiftTypeIndex(syntax)
    actions, native_actions, gestures = (
        SWIFTUI_MODIFIER_ACTIONS,
        SWIFTUI_CONTROL_ACTIONS,
        SWIFTUI_GESTURE_MODIFIERS,
    )
    errors = []
    selectors = Counter()
    contracts = {}
    expressions = {}
    carriers = {}
    native = native_runtime_controls(syntax, types=types)
    for path, facts in syntax.items():
        if is_test_source_path(path, ROOT):
            continue
        if Path(path).is_file():
            raw = facts.get("source") or Path(path).read_text()
            active = active_swift_source(raw, "ui", path=path).encode()
        else:
            active = None
        for control in (
            facts.get("accessibilityControls", [])
            + facts.get("accessibilityControlCandidates", [])
            + native.get(path, [])
        ):
            if "nativeAction" not in control:
                control = dict(
                    control,
                    name=resolved_interaction_name(
                        types, path, dict(control, value=control["name"])
                    ),
                )
                if control["name"] not in native_actions.keys() | gestures | actions.keys():
                    continue
            if active is not None and active[control["start"] : control["start"] + 1] == b" ":
                continue
            source = (
                Path(path).relative_to(ROOT).as_posix()
                + ":"
                + (".".join(control["scope"]) or "global")
            )
            journeys = journeys_for_source(documented, source)
            tests = {journey for journey in journeys if not journey.startswith("manual:")}
            if (
                not tests
                and journeys
                and all(manual_source_matches(source, journey) for journey in journeys)
            ):
                continue
            selector = interaction_selector(control, syntax)
            if selector is None:
                errors.append(
                    f"源码交互需要明确的标识或标签约定：{source} · {control['name']} · {control['start']}"
                )
                continue
            kind, names = selector
            action = resolve_control_action(control, gestures, actions, native_actions)
            required = (
                gesture_actions(control, facts, types, path) if action == "gesture" else {action}
            )
            if control["name"] == "accessibilityAction":
                named = re.search(
                    r'accessibilityAction\(\s*named:\s*"((?:[^"\\]|\\.)+)"', control["invocation"]
                )
                if named:
                    action += ":" + named[1]
                required = {action}
            for action in required:
                key = (source, kind, names, action)
                selectors[key] += 1
                contracts[key] = tests
                expressions.setdefault(key, set()).add(control["expression"])
                carriers.setdefault(key, set()).add((path, control["start"]))

    def shares_carrier(key, other):
        native_carrier = len(expressions[key]) == 1 and next(iter(expressions[key])).startswith(
            "UIKit:"
        )
        return (
            (key[0] == other[0] or native_carrier)
            and key[1:3] == other[1:3]
            and key[3] != other[3]
            and (
                len(carriers[key]) == 1
                and carriers[key] == carriers[other]
                or any(
                    action in {"scroll", "keyboard"} or action.startswith("accessibility")
                    for action in (key[3], other[3])
                )
            )
            and len(expressions[key]) == 1
            and expressions[key] == expressions[other]
        )

    demands = []
    for (source, kind, names, action), count in selectors.items():
        key = (source, kind, names, action)
        overlaps = any(
            other != key
            and other[1:3] == (kind, names)
            and not shares_carrier(key, other)
            and contracts[other] & contracts[(source, kind, names, action)]
            for other in selectors
        )
        if count > 1 or overlaps:
            errors.append(f"源码交互需要明确的标识区分分支：{source} · {' | '.join(names)}")
        patterns = [
            ".+".join(re.escape(part) for part in re.split(r"\\\((?:[^()]|\([^()]*\))*\)", name))
            for name in names
        ]

        def matches(row):
            scoped = any(
                all(
                    re.search(r"(?<!\w)" + re.escape(part) + r"(?!\w)", row.get("scope", ""))
                    for part in journey.split("/")
                )
                for journey in contracts[(source, kind, names, action)]
            )
            value = row.get(kind, "").strip()
            accepted_actions = (
                {"tap", "selection"}
                if action == "selection"
                else {"swipe", "drag"}
                if action == "pan"
                else {"scroll", "scroll-fit"}
                if action == "scroll"
                else {action}
            )
            return (
                scoped
                and bool(accepted_actions & set(row.get("actions", [])))
                and any(
                    re.fullmatch(pattern, value) is not None
                    or kind == "identifier"
                    and re.fullmatch(pattern + r"-(?:Increment|Decrement)", value) is not None
                    or kind == "label"
                    and re.match(pattern + r"(?:,\s|、)", value) is not None
                    for pattern in patterns
                )
            )

        shared = any(shares_carrier(key, other) for other in selectors)
        visited = {
            (row.get("instance") or json.dumps(row, sort_keys=True), action if shared else "")
            for row in evidence
            if matches(row)
        }
        demands.extend(((source, names), visited) for _ in range(count))
    owners = {}

    def assign(index, seen):
        for instance in sorted(demands[index][1] - seen):
            seen.add(instance)
            if instance not in owners or assign(owners[instance], seen):
                owners[instance] = index
                return True
        return False

    for index, ((source, names), _) in enumerate(demands):
        if not assign(index, set()):
            errors.append(f"源码交互需要独立访问证据：{source} · {' | '.join(names)}")
    return list(dict.fromkeys(errors))


def check_ui_test_inventory(errors: list[str], syntax: dict[str, dict]) -> None:
    """Keep the interaction map aligned with every executable UI journey."""
    from validation_test_areas import test_inventory
    from validation_provenance import normalized_test_id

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
    errors.extend(
        error
        for error in source_runtime_interaction_findings(syntax, sources, [])
        if "明确的标识" in error
    )


def check_accessibility_coverage(errors: list[str], syntax: dict[str, dict]) -> None:
    for path, facts in syntax.items():
        if not path.startswith(str(ROOT) + "/") or "/BIT101-iOSTests/" in path:
            continue
        for invocation in image_only_label_facts(facts):
            errors.append(
                (
                    f"{Path(path).relative_to(ROOT)}"
                    f": "
                    f"{'.'.join(invocation['scope'])}"
                    f" 图片型操作控件需提供 accessibilityLabel（"
                    f"{invocation['value'][:96].replace(chr(10), ' ')}"
                    f"）"
                )
            )
