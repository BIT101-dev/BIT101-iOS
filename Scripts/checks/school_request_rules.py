"""Verify that school and cloud sync requests from view lifecycles are explicitly declared."""

from __future__ import annotations

from pathlib import Path

from swift_scope_facts import enclosing_functions, inherited_type_closure, is_test_source_path
from swift_type_index import SwiftBindingTypes, SwiftTypeIndex, receiver_resolver

ROOT = Path(__file__).resolve().parents[2]

SCHOOL_SERVICE_PROTOCOLS = frozenset(
    {
        "ScheduleCourseServicing",
        "ScheduleDDLServicing",
        "ScheduleClassroomServicing",
        "ScoreListServicing",
        "TrustedTranscriptServicing",
    }
)

CLOUD_PREFERENCE_SYNC_OWNERS = frozenset(
    {
        "BIT101-iOS.ExperimentalPreferenceCloudSync",
        "ScheduleSync.ScheduleCloudSyncManager",
    }
)

LIFECYCLE_FETCH_ALLOWLIST = {
    ("AppShellView", "syncInitialAcademicDataIfNeeded"): {
        "syncCourses",
        "fetchTermCourses",
        "syncDDLEvents",
        "fetchEclassDDLEvents",
        "fetchCurrentTermOnly",
        "prepareTeachingAccess",
        "fetchCampuses",
        "fetchBuildings",
        "fetchClassrooms",
        "prefetchClassrooms",
        "startScoreChallenge",
        "fetchScores",
        "fetchLabScores",
    },
    ("ScheduleTermPickerPage", "loadAvailableTerms"): {
        "loadAvailableTerms",
        "fetchAvailableTerms",
    },
    ("ScheduleRootView", "startClassroomPageRefresh"): {
        "fetchCurrentTermOnly",
        "prepareTeachingAccess",
        "fetchCampuses",
        "fetchBuildings",
        "fetchClassrooms",
        "prefetchClassrooms",
    },
    ("ScheduleRootView", "syncInitialCoursesIfNeeded"): {"syncCourses", "fetchTermCourses"},
    ("ScheduleRootView", "syncInitialDDLIfNeeded"): {"syncDDLEvents", "fetchEclassDDLEvents"},
    ("ScoreListPage", "syncInitialScoresIfNeeded"): {
        "startScoreChallenge",
        "fetchScores",
        "fetchLabScores",
    },
    ("TrustedTranscriptPage", "applyIfNeeded"): {"fetchTrustedPages"},
}

NATIVE_LIFECYCLE_CALLBACKS = {
    "UIApplicationDelegate": {
        "application",
        "applicationDidBecomeActive",
        "applicationWillResignActive",
        "applicationDidEnterBackground",
        "applicationWillEnterForeground",
        "applicationWillTerminate",
    },
    "UISceneDelegate": {
        "scene",
        "sceneDidBecomeActive",
        "sceneWillResignActive",
        "sceneDidEnterBackground",
        "sceneWillEnterForeground",
        "sceneDidDisconnect",
    },
    "UIViewController": {
        "viewDidLoad",
        "viewWillAppear",
        "viewIsAppearing",
        "viewDidAppear",
    },
    "UIView": {"didMoveToWindow", "didMoveToSuperview"},
    "UIViewControllerRepresentable": {"makeUIViewController", "updateUIViewController"},
    "UIViewRepresentable": {"makeUIView", "updateUIView"},
}


def _is_native_lifecycle_function(function: dict, path: str, types: SwiftTypeIndex) -> bool:
    if not function.get("scope"):
        return False
    target = types.resolve(path, ".".join(function["scope"]), aliases=False)
    if not target:
        return False
    bases = {base.rsplit(".", 1)[-1] for base in types.bases(target)}
    return any(
        role in bases and function["name"] in methods
        for role, methods in NATIVE_LIFECYCLE_CALLBACKS.items()
    )


def _violated_routes(targets: list, reasons: dict, allowed: set[str]) -> list[list[str]]:
    result: list[list[str]] = []
    for target_key in targets:
        for op, route in reasons.get(target_key, {}).items():
            if op not in allowed:
                result.append(route)
    return result


def automatic_school_fetch_findings(
    syntax_index: dict[str, dict], *, shared_types: SwiftTypeIndex | None = None
) -> list[str]:
    from swift_source_index import active_swift_source

    prod_index = {
        path: facts for path, facts in syntax_index.items() if not is_test_source_path(path, ROOT)
    }
    if not prod_index:
        return []
    active_bytes = {
        path: active_swift_source(facts["source"], "restore", path=path).encode()
        for path, facts in prod_index.items()
        if "#" in facts.get("source", "")
    }
    types = shared_types or SwiftTypeIndex(prod_index)
    bindings = SwiftBindingTypes(prod_index, types)
    resolve_recv = receiver_resolver(prod_index, types=types, binding_types=bindings)

    protocols = {
        types.resolve(path, ".".join(decl["scope"] + [decl["name"]]), aliases=False)
        for path, facts in prod_index.items()
        for decl in facts.get("declarations", [])
        if decl["kind"] == "protocol"
    }
    resolve_parents = lambda owner: (
        types.resolve(types.paths[owner], base, owner[1][:-1])
        for base in types.records.get(owner, ())
    )
    seed_owners = {
        owner for owner in protocols if owner and owner[1][-1] in SCHOOL_SERVICE_PROTOCOLS
    }
    school_owners = inherited_type_closure(seed_owners, protocols, resolve_parents)
    school_scopes = {(namespace,) + scope for namespace, scope in school_owners}
    school_operations = {
        fn["name"]
        for path, facts in prod_index.items()
        for fn in facts.get("functionRanges", [])
        if types.function_scope(path, fn["scope"]) in school_scopes
    }
    school_receivers = {
        f"{ns}.{'.'.join(sc)}"
        for ns, sc in inherited_type_closure(school_owners, types.records.keys(), resolve_parents)
    }

    functions: dict[tuple[str, int], dict] = {}
    by_owner_name: dict[tuple[str, str], list[tuple[str, int]]] = {}
    for path, facts in prod_index.items():
        for fn in facts.get("functionRanges", []):
            key = (path, fn["start"])
            functions[key] = fn
            owner = ".".join(types.function_scope(path, fn["scope"]))
            by_owner_name.setdefault((owner, fn["name"]), []).append(key)

    def is_restricted_call(path: str, call: dict) -> str | None:
        expr = call.get("calledExpression", "")
        method = expr.rsplit(".", 1)[-1].strip()
        call_with_path = dict(call, path=path)
        if method in school_operations:
            recv = resolve_recv(call_with_path)
            comp_types = bindings.receiver_components(call, path)
            if recv in school_receivers or (comp_types & school_receivers):
                return method
            caller_owner = ".".join(types.function_scope(path, call["scope"]))
            if "." not in expr.removeprefix("self.") and caller_owner in school_receivers:
                return method
            return None
        if method == "refreshFromCloudIfNeeded":
            recv = resolve_recv(call_with_path) or ""
            if recv in CLOUD_PREFERENCE_SYNC_OWNERS or (
                "ExperimentalPreferenceCloudSync"
            ) in call.get("scope", []):
                return None
            return method
        return None

    reasons: dict[tuple[str, int], dict[str, list[str]]] = {}
    predecessors: dict[tuple[str, int], set[tuple[str, int]]] = {}
    for path, facts in prod_index.items():
        fn_list = facts.get("functionRanges", [])
        for call in facts.get("invocations", []):
            enclosing = enclosing_functions(fn_list, call["start"])
            if not enclosing:
                continue
            caller_fn = max(enclosing, key=lambda fn: fn["start"])
            caller_key = (path, caller_fn["start"])
            restricted_op = is_restricted_call(path, call)
            if restricted_op:
                reasons.setdefault(caller_key, {})[restricted_op] = [call["calledExpression"]]
            expr = call.get("calledExpression", "")
            method = expr.rsplit(".", 1)[-1]
            recv = resolve_recv(dict(call, path=path))
            targets = list(by_owner_name.get((recv, method), ())) if recv else []
            if "." not in expr.removeprefix("self."):
                caller_owner = ".".join(types.function_scope(path, call["scope"]))
                targets.extend(by_owner_name.get((caller_owner, method), ()))
            for target_key in targets:
                predecessors.setdefault(target_key, set()).add(caller_key)

    pending = [(key, op) for key, ops in reasons.items() for op in ops]
    while pending:
        target_key, op = pending.pop()
        target_fn = functions[target_key]
        for caller_key in predecessors.get(target_key, ()):
            if op in reasons.setdefault(caller_key, {}):
                continue
            reasons[caller_key][op] = [target_fn["name"]] + reasons[target_key][op]
            pending.append((caller_key, op))

    errors: list[str] = []
    for path, facts in prod_index.items():
        root_spans = [(row["start"], row["end"]) for row in facts.get("lifecycleRanges", [])]
        for fn in facts.get("functionRanges", []):
            if _is_native_lifecycle_function(fn, path, types):
                root_spans.append((fn.get("bodyStart", fn["start"]), fn["end"]))
        if not root_spans:
            continue
        deferred = [
            (row["start"], row["end"])
            for row in facts.get("callableRanges", [])
            if not any(rs == row["start"] and re_end == row["end"] for rs, re_end in root_spans)
        ]
        active = active_bytes.get(path)
        for call in facts.get("invocations", []):
            start = call["start"]
            if active is not None and active[start : start + 1] in {b" ", b"\n", b"\r"}:
                continue
            if not any(rs <= start < re_end for rs, re_end in root_spans):
                continue
            if any(ds <= start < de for ds, de in deferred):
                continue
            expr = call.get("calledExpression", "")
            name = expr.rsplit(".", 1)[-1].strip()
            allowed = set().union(
                *(
                    ops
                    for (owner, entry), ops in LIFECYCLE_FETCH_ALLOWLIST.items()
                    if owner in call["scope"] and entry == name
                )
            )
            direct_op = is_restricted_call(path, call)
            recv = resolve_recv(dict(call, path=path))
            targets = list(by_owner_name.get((recv, name), ())) if recv else []
            if "." not in expr.removeprefix("self."):
                caller_owner = ".".join(types.function_scope(path, call["scope"]))
                targets.extend(by_owner_name.get((caller_owner, name), ()))
            violated_routes = _violated_routes(targets, reasons, allowed)
            if (direct_op and direct_op not in allowed) or violated_routes:
                line = facts.get("source", "").encode().count(b"\n", 0, start) + 1
                suffix = " → " + " → ".join(violated_routes[0]) if violated_routes else ""
                errors.append(
                    f"{path}:{line}: {'/'.join(call['scope'])}: "
                    f"生命周期业务拉取需要明确用户操作：{expr}{suffix}"
                )
    return list(dict.fromkeys(errors))
