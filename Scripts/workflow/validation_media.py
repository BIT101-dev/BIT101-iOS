"""Decode manual media evidence and inspect test resource naming."""

import fcntl
import json
import os
from pathlib import Path
import subprocess

from validation_environment import environment_context
from validation_policy import (
    MAXIMUM_ATTACHMENT_BYTES,
    MAXIMUM_DECODED_MEDIA_BYTES,
    MAXIMUM_PDF_PAGES,
    MAXIMUM_VIDEO_FRAMES,
    MAXIMUM_VIDEO_SECONDS,
    MEDIA_PROBE_TIMEOUT_SECONDS,
)

ROOT = Path(__file__).resolve().parents[2]
RESULTS: dict[bytes, bool] = {}


def run_probe(data: bytes, *, self_test: bool = False) -> bool:
    cache = ROOT / ".build/static-audit"
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "evidence-media-probe.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        source = ROOT / "Scripts/workflow/ManualEvidenceProbe.swift"
        context = environment_context("audit")
        compiler = Path(context["compiler"]["path"]).with_name("swiftc")
        module_cache = ROOT / ".build/compiler-cache/ModuleCache.noindex"
        module_cache.mkdir(parents=True, exist_ok=True)
        signature = json.dumps([source.read_text(), context], sort_keys=True)
        inputs = cache / "evidence-media-probe-inputs.json"
        executable = cache / "evidence-media-probe"
        if not executable.exists() or not inputs.exists() or inputs.read_text() != signature:
            with (module_cache.parent / "cache.lock").open("a") as compilation_lock:
                fcntl.flock(compilation_lock, fcntl.LOCK_EX)
                result = subprocess.run(
                    [
                        str(compiler),
                        "-O",
                        "-parse-as-library",
                        "-warnings-as-errors",
                        "-target",
                        f"{os.uname().machine}-apple-macosx14.0",
                        "-sdk",
                        context["sdks"]["MacOSX"]["path"],
                        "-module-cache-path",
                        str(module_cache),
                        str(source),
                        "-o",
                        str(executable),
                    ],
                    capture_output=True,
                    text=True,
                    env=dict(os.environ, CLANG_MODULE_CACHE_PATH=str(module_cache)),
                )
            if result.returncode:
                executable.unlink(missing_ok=True)
                raise RuntimeError(result.stderr.strip() or "人工附件解码工具编译失败")
            inputs.write_text(signature)
        arguments = [
            str(value)
            for value in (
                MAXIMUM_ATTACHMENT_BYTES,
                MAXIMUM_DECODED_MEDIA_BYTES,
                MAXIMUM_VIDEO_SECONDS,
                MAXIMUM_VIDEO_FRAMES,
                MAXIMUM_PDF_PAGES,
            )
        ]
        return decode_probe(executable, arguments, data, self_test=self_test)


def decode_probe(
    executable: Path, arguments: list[str], data: bytes, *, self_test: bool = False
) -> bool:
    try:
        result = subprocess.run(
            [str(executable), *arguments] + (["--self-test"] if self_test else []),
            input=data,
            capture_output=True,
            timeout=MEDIA_PROBE_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired:
        return False
    finally:
        executable.with_name("evidence-media.mp4").unlink(missing_ok=True)
    if result.returncode:
        raise RuntimeError(
            result.stderr.decode(errors="replace").strip() or "人工附件解码工具执行失败"
        )
    return json.loads(result.stdout) is True


def media_complete(data: bytes) -> bool:
    if not data or len(data) > MAXIMUM_ATTACHMENT_BYTES:
        return False
    if data not in RESULTS:
        RESULTS[data] = run_probe(data)
    return RESULTS[data]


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


def fixture_resource_findings(path: Path, facts: dict) -> list[str]:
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
