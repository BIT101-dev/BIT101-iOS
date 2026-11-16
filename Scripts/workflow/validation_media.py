"""Verify media attachment bounds and inspect test resource naming."""

from pathlib import Path

from validation_guide import MAXIMUM_ATTACHMENT_BYTES

ROOT = Path(__file__).resolve().parents[2]


def media_complete(data: bytes) -> bool:
    if not data or len(data) > MAXIMUM_ATTACHMENT_BYTES:
        return False
    return (
        data.startswith(b"\x89PNG\r\n\x1a\n")
        or (data.startswith(b"\xff\xd8\xff") and data.endswith(b"\xff\xd9"))
        or (data.startswith(b"%PDF-") and data.rstrip().endswith(b"%%EOF"))
        or (len(data) >= 16 and data[4:8] == b"ftyp" and b"moov" in data)
    )


def _collect_random_calls(path: Path, facts: dict, types) -> set[int]:
    def system_name(name, reference):
        return (
            types.terminal_name(str(path), name, reference["scope"])
            .removeprefix("Foundation.")
            .removeprefix("Swift.")
        )

    numeric_types = {
        "Int",
        "Int8",
        "Int16",
        "Int32",
        "Int64",
        "UInt",
        "UInt8",
        "UInt16",
        "UInt32",
        "UInt64",
        "Float",
        "Double",
        "Bool",
    }
    random_calls = set()
    for call in facts.get("invocations", []):
        expression = call["calledExpression"].removesuffix(".init")
        kind = system_name(expression, call)
        if kind in {"UUID", "Date"} and (kind == "UUID" or not call.get("arguments")):
            random_calls.add(call["start"])
        receiver, _, method = expression.rpartition(".")
        if method == "random" and system_name(receiver, call) in numeric_types:
            random_calls.add(call["start"])
        if expression in {
            "Darwin.arc4random",
            "Darwin.arc4random_uniform",
            "CoreFoundation.CFAbsoluteTimeGetCurrent",
        }:
            random_calls.add(call["start"])
    for member in facts.get("members", []):
        receiver, _, name = member["value"].rpartition(".")
        is_now = name == "now" and system_name(receiver, member) == "Date"
        is_proc = (
            name in {"globallyUniqueString", "systemUptime"}
            and receiver.endswith(".processInfo")
            and system_name(receiver.removesuffix(".processInfo"), member) == "ProcessInfo"
        )
        if is_now or is_proc:
            random_calls.add(member["start"])
    return random_calls


def preset_resource_findings(path: Path, facts: dict) -> list[str]:
    if not any(
        path.is_relative_to(ROOT / root)
        for root in ("ModuleTests", "BIT101-iOSTests", "BIT101-iOSUITests")
    ):
        return []
    from network_capability_rules import matching_api_calls
    from swift_source_index import matching_functions
    from swift_type_index import SwiftTypeIndex, receiver_resolver

    index = {str(path): facts}
    types = SwiftTypeIndex(index)
    random_calls = _collect_random_calls(path, facts, types)
    if not random_calls:
        return []
    resolve = receiver_resolver(index, types=types)
    bindings = facts.get("bindings", [])

    def random_value(bounds, seen=frozenset()):
        if any(bounds[0] <= position < bounds[1] for position in random_calls):
            return True
        for identifier in facts.get("scopedIdentifiers", []):
            if (
                not identifier.get("isExpressionReference")
                or not bounds[0] <= identifier["start"] < bounds[1]
            ):
                continue
            candidates = [
                b
                for b in bindings
                if b.get("bindingName") == identifier["value"]
                and b["start"] < identifier["start"]
                and b["start"] not in seen
                and identifier["scope"][: len(b["scope"])] == b["scope"]
                and identifier["lexicalScope"][: len(b.get("lexicalScope", []))]
                == b.get("lexicalScope", [])
            ]
            if candidates:
                chosen = max(
                    candidates,
                    key=lambda item: (
                        len(item["scope"]),
                        len(item.get("lexicalScope", [])),
                        item["start"],
                    ),
                )
                span = (chosen["start"], chosen["start"] + len(chosen["value"].encode()))
                if random_value(span, seen | {chosen["start"]}):
                    return True
        return _call_returns_random(bounds, seen)

    def _call_returns_random(bounds, seen):
        for call in facts.get("invocations", []):
            if not bounds[0] <= call["start"] < bounds[1]:
                continue
            receiver, _, name = call["calledExpression"].rpartition(".")
            candidates = (
                matching_functions(facts, name, call)
                if not receiver
                else [
                    fn
                    for fn in facts.get("functionRanges", [])
                    if ".".join(types.function_scope(str(path), fn["scope"]))
                    == resolve(dict(call, path=str(path)))
                ]
            )
            matched = matching_api_calls(
                index,
                [(str(path), fn) for fn in candidates],
                dict(call, path=str(path)),
                types=types,
                conservative=True,
            )
            for _, fn in matched:
                if fn["start"] not in seen and _function_body_random(fn, seen | {fn["start"]}):
                    return True
        return False

    def _function_body_random(fn, next_seen):
        for returned in facts.get("functionReturns", []):
            if fn["bodyStart"] <= returned["start"] < fn["end"] and returned["name"] == fn["name"]:
                span = (returned["start"], returned["start"] + len(returned["value"].encode()))
                if random_value(span, next_seen):
                    return True
        return False

    errors = []
    label_map = {
        "createDirectory": {"at", "atPath"},
        "writeData": {"to"},
        "ScoreCacheDiskRepository": {"storageRoot"},
        "UserDefaults": {"suiteName"},
        "URL": {"fileURLWithPath"},
    }
    for call in facts.get("invocations", []):
        method = call["calledExpression"].removesuffix(".init").split(".")[-1]
        labels = label_map.get(method, set())
        if any(
            label in labels and random_value(bounds)
            for label, bounds in zip(call.get("argumentLabels", []), call.get("argumentRanges", []))
        ):
            line = facts["source"].encode()[: call["start"]].count(b"\n") + 1
            errors.append(f"{path.relative_to(ROOT)}:{line}: 磁盘测试资源与偏好域使用固定用途名称")
    return errors
