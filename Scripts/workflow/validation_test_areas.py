"""Declare App test inventories and verify drill capability coverage."""

from functools import cache, lru_cache
from pathlib import Path
import re

from network_capability_rules import reachable_drill_calls as reachable_drill_calls
from swift_scope_facts import forward_reachable
from swift_source_index import swift_syntax_index_sources, swift_test_index_sources
from swift_type_index import receiver_resolver
from validation_compilation import active_swift_source
from validation_media import preset_resource_findings as preset_resource_findings
from validation_guide import (
    SERVICE_CAPABILITY_RULES,
    manual_capabilities as manual_capabilities,
    resolve_capability_target,
)
from validation_provenance import normalized_test_id

ROOT = Path(__file__).resolve().parents[2]

TEST_AREA_SUITES = {
    "schedule": {
        "AppScheduleCacheEffectsTests",
        "ClassroomAvailabilityCalculatorTests",
        "CloudPromptTests",
        "CloudSyncPresentationTests",
        "CourseLookupMatcherTests",
        "CourseScheduleRowParserTests",
        "ErrorReportAndScheduleGuideTests",
        "ExtendedScheduleGuideTests",
        "ReminderContextTests",
        "ReminderPlannerTests",
        "ScheduleCacheMigrationTests",
        "ScheduleCalendarLayerOrderingTests",
        "ScheduleCalendarTransactionTests",
        "ScheduleClassroomCoordinatorTests",
        "ScheduleCourseEditorTests",
        "ScheduleCourseSyncCoordinatorTests",
        "ScheduleDDLEditorTests",
        "ScheduleICSParserTests",
        "ScheduleModuleBorderTests",
        "ScheduleNotificationTimeZoneTests",
        "ScheduleShareCodeCodecTests",
        "ScheduleSystemCalendarEventBuilderTests",
        "ScheduleTimelineViewportTests",
        "ScheduleCardTextLayoutTests",
        "SmallTermWeekNormalizerTests",
    },
    "infrastructure": {
        "AccountSettingsTests",
        "AccountProfileMutationTests",
        "AdaptivePageLifetimeTests",
        "AppDeepLinkRouteTests",
        "AppLocalDataOwnershipTests",
        "AppLocalDataResourceTests",
        "AppPageInteractionTests",
        "AppSettingsPersistenceBorderTests",
        "AppUpdateCheckerTests",
        "CampusMapLocationTests",
        "ComposerDraftStorageTests",
        "ErrorReportAndScheduleGuideTests",
        "ErrorReportURLRedactionTests",
        "ExperimentalPreferenceCloudSyncTests",
        "NetworkDiagnosticSupportTests",
        "ExternalScheduleInfrastructureTests",
        "CommunityRecoveryCompositionTests",
        "FeatureCompositionTests",
        "GalleryRecommendationPrefetchTests",
        "ICloudDrillEvidenceTests",
        "ImageCacheDiskQuotaTests",
        "InfrastructureTests",
        "KeyboardAccessoryOwnershipTests",
        "MediaAvailabilityTests",
        "MediaDependencyTests",
        "MediaPresentationTests",
        "NetworkClientTests",
        "NetworkDrillSMSPromptTests",
        "PaperCommentPagingTests",
        "PaperContentRecoveryTests",
        "NetworkEvidenceProjectionTests",
        "NetworkDrillCoverageTests",
        "NetworkDrillExternalContentTests",
        "NetworkDrillDriftSpecTests",
        "NetworkBusinessDiagnosticsTests",
        "TrustedTranscriptRecoveryTests",
        "MaintenancePerformanceTests",
        "PersistentBackupPreparationTests",
        "PreferenceCloudPayloadTests",
        "PreferenceMergeTests",
        "ReleaseNetworkDrillLifecycleTests",
        "ReleaseRuntimeSpecTests",
        "SchoolCookieIsolationTests",
        "ScoreCacheDiskRepositoryTests",
        "ScorePresentationTests",
        "SettingsDependencyOwnershipTests",
        "SuggestionDependencyTests",
        "UIInventoryIdentityTests",
    },
    "login": {
        "CommunitySessionRecoveryTests",
        "ExtendedLoginTests",
        "LoginBootstrapTests",
        "LoginLogicTests",
        "LoginStorageTests",
        "NativeLoginTests",
        "SchoolCookieIsolationTests",
    },
    "extensions": {
        "AppExternalDisplayTests",
        "ExternalScheduleInfrastructureTests",
        "ExternalScheduleWatchStatusTests",
    },
}

DRILL_ONLY_SUITES = (
    "ReleaseNetworkDrillTests",
    "NetworkDrillDriftTests",
    "ICloudCrossDeviceDrillTests",
)


def inventory_findings(suites: set[str]) -> list[str]:
    registered = set().union(*TEST_AREA_SUITES.values())
    return [f"行为测试 suite 需要领域归属：{suite}" for suite in sorted(suites - registered)] + [
        f"行为测试领域归属需要清理：{suite}" for suite in sorted(registered - suites)
    ]


def _is_owner_path(path: str, owner: str) -> bool:
    parts = Path(path).parts
    if "Modules" in parts:
        return parts[parts.index("Modules") + 1] == owner.split(".", 1)[0].split("@", 1)[0]
    return owner.startswith("BIT101-iOS.")


def _build_enum_syntax_index(index: dict, effective: str) -> dict:
    from validation_inputs import includes_input, repository_input_names

    names = {
        argument.removesuffix(".allCases").rsplit(".", 1)[-1]
        for source in index.values()
        for entry in source["tests"]
        for argument in entry.get("arguments", [])
        if re.fullmatch(r"[\w.]+\.allCases", argument)
    }
    referenced_enum = re.compile(r"\b(?:" + "|".join(map(re.escape, sorted(names))) + r")\b")
    enum_sources = {}
    for name in repository_input_names(ROOT):
        if not (name.endswith(".swift") and includes_input(name, effective)):
            continue
        path = ROOT / name
        try:
            source = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            continue
        if referenced_enum.search(source) and re.search(r"\benum\s+|\ballCases\b", source):
            enum_sources[str(path)] = active_swift_source(source, effective, path=name)
    return swift_syntax_index_sources(enum_sources)


def _resolve_case_iterable_count(test: dict, scope: list[str], enum_index: dict) -> int:
    candidates = []
    for enum_facts in enum_index.values():
        for node in enum_facts["declarations"]:
            if (
                node["kind"] == "enum"
                and (node["scope"] + [node["name"]])[-len(scope) :] == scope
                and any(
                    base.rsplit(".", 1)[-1] == "CaseIterable" for base in node["inheritedTypes"]
                )
            ):
                count = sum(
                    case["scope"] == node["scope"] + [node["name"]]
                    for case in enum_facts["enumCases"]
                )
                candidates.append((node, count))
    if len(candidates) != 1:
        raise ValueError(f"参数库存需要唯一枚举定义：{test['value']}")
    node, count = candidates[0]
    enum_scope = ".".join(node["scope"] + [node["name"]])
    has_custom_all_cases = any(
        binding.get("bindingName") == "allCases"
        and binding.get("isStaticBinding") is True
        and ".".join(binding["scope"]) == enum_scope
        for enum_facts in enum_index.values()
        for binding in enum_facts["bindings"]
    )
    if has_custom_all_cases:
        raise ValueError(f"参数库存支持自动合成 allCases 和字面量数组：{test['value']}")
    return count


def _collect_reachable_capabilities(
    index: dict, actual: dict, reachable: dict, types, receiver_owner
) -> tuple[dict, dict]:
    from network_capability_rules import (
        api_invocations,
        matching_api_calls,
        method_signature,
    )

    reachable_capabilities: dict[str, set] = {"network": set(), "community-writes": set()}
    all_functions = {}
    for owner in actual:
        scope = owner.split(".")[1:]
        all_functions[owner] = [
            (path, fn)
            for path, facts in index.items()
            for fn in facts.get("functionRanges", [])
            + facts.get("accessorRanges", [])
            + facts.get("initializers", [])
            if fn["scope"] == scope and _is_owner_path(path, owner)
        ]
    for route, calls in reachable.items():
        for call in calls:
            owner = receiver_owner(call)
            matches = matching_api_calls(index, all_functions.get(owner, []), call, types=types)
            if (
                not matches
                and not call.get("isMemberRead")
                and types.resolve(call["path"], call["calledExpression"], call["scope"])
            ):
                ctor = dict(call, calledExpression=call["calledExpression"] + ".init")
                ctor_owner = receiver_owner(ctor)
                matches = matching_api_calls(
                    index, all_functions.get(ctor_owner, []), ctor, types=types
                )
                if matches:
                    owner = ctor_owner
            for _, matched_fn in matches:
                reachable_capabilities[route].add((owner, method_signature(matched_fn)))
    edges = {}
    for owner, functions in all_functions.items():
        for path, fn in functions:
            key = (owner, method_signature(fn))
            edges[key] = set()
            for call in api_invocations(index[path]):
                if not (fn["start"] <= call["start"] < fn["end"]):
                    continue
                expression = (call.get("calledExpression") or "").removeprefix("self.")
                if "." in expression:
                    continue
                matches = matching_api_calls(index, functions, dict(call, path=path), types=types)
                for _, matched_fn in matches:
                    edges[key].add((owner, method_signature(matched_fn)))
    for route, calls in reachable_capabilities.items():
        reachable_capabilities[route] = forward_reachable(calls, edges)
    return reachable_capabilities, all_functions


def network_capability_findings(
    index: dict,
    *,
    precomputed: tuple[dict, dict] | None = None,
    types=None,
) -> list[str]:
    from network_capability_rules import business_methods, method_signature
    from swift_type_index import SwiftTypeIndex
    from validation_manual import MANUAL_DEVICE_CHECKS, MANUAL_SCENARIOS

    types = types or SwiftTypeIndex(index)
    actual, reachable = precomputed or (
        business_methods(index, types=types),
        reachable_drill_calls(index, types=types),
    )
    receiver_owner = receiver_resolver(index, types=types, follow_parameters=True)
    reachable_capabilities, _ = _collect_reachable_capabilities(
        index, actual, reachable, types, receiver_owner
    )
    errors = [
        f"新增生产服务需要网络能力验收归属：{owner}"
        for owner in sorted(actual.keys() - SERVICE_CAPABILITY_RULES.keys())
    ]
    errors.extend(
        f"网络能力登记需要清理已不存在的服务：{owner}"
        for owner in sorted(SERVICE_CAPABILITY_RULES.keys() - actual.keys())
    )
    for name, (_, overrides) in SERVICE_CAPABILITY_RULES.items():
        functions = actual.get(name, [])
        actual_names = {function["name"] for _, function in functions}
        stale_overrides = sorted(set(overrides) - actual_names)
        if stale_overrides:
            errors.append(f"网络能力需要清理无效方法标注：{name} 清理 {stale_overrides}")
        for _, function in functions:
            signature = method_signature(function)
            method_name = function["name"]
            route, scenario = resolve_capability_target(name, method_name)
            if route not in reachable_capabilities.keys() | MANUAL_DEVICE_CHECKS:
                errors.append(f"网络能力需要有效验收入口：{name}.{signature} → {route}")
            elif (
                route in reachable_capabilities
                and (name, signature) not in reachable_capabilities[route]
            ):
                errors.append(
                    f"网络能力需要对应入口中的静态可达服务调用：{name}.{signature} → {route}"
                )
            elif route in MANUAL_DEVICE_CHECKS:
                valid_scenarios = MANUAL_SCENARIOS.get(
                    route, {"delivery"} if route == "feedback-delivery" else set()
                )
                if (
                    scenario not in valid_scenarios
                    or f"{name}.{method_name}" not in manual_capabilities(route, scenario)
                ):
                    errors.append(f"人工网络能力需要有效验收场景：{name}.{signature} → {route}")
    feed_cases = {
        case["name"]
        for facts in index.values()
        for case in facts.get("enumCases", [])
        if case["scope"] == ["GalleryFeedKind"]
    }
    modes = set()
    for call in reachable["network"]:
        if receiver_owner(call) != "GalleryFeature.GalleryService":
            continue
        method = call["calledExpression"].rsplit(".", 1)[-1]
        if method in {"fetchRecommendPage", "fetchBotFeed"}:
            modes.add("recommend" if method == "fetchRecommendPage" else "bot")
        if method == "fetchFeed" and "kind" in call.get("argumentLabels", []):
            value = call["arguments"][call["argumentLabels"].index("kind")]
            if value.startswith("."):
                modes.add(value[1:])
    for mode in sorted(feed_cases - modes):
        errors.append(f"话廊分栏需要静态网络采样入口：{mode}")
    return errors


@lru_cache
def indexed_test_sources(sources: tuple[tuple[str, str], ...], group: str = "all") -> dict:
    return swift_test_index_sources(dict(sources), cache_context="tests:" + group)


def raw_test_selectors(group: str) -> dict[str, str]:
    if group in TEST_AREA_SUITES:
        return {
            test: selector
            for test, selector in test_selectors("all").items()
            if test.split("/", 1)[0] in TEST_AREA_SUITES[group]
        }
    directory = ROOT / (
        "ModuleTests"
        if group == "modules"
        else "BIT101-iOSUITests"
        if group == "ui"
        else "BIT101-iOSTests"
    )
    sources = {}
    for path in sorted(directory.rglob("*.swift")):
        sources[str(path)] = active_swift_source(path.read_text(), group, path=str(path))
    selectors = {}
    origins = {}
    for path, facts in indexed_test_sources(tuple(sorted(sources.items())), group).items():
        functions = {function["start"]: function for function in facts["functionRanges"]}
        for test in facts["tests"]:
            selector = test["value"]
            if test.get("isTestingTest"):
                parameters = functions[test["start"]]["parameters"]
                selector += (
                    "("
                    + "".join((parameter["label"] or "_") + ":" for parameter in parameters)
                    + ")"
                )
            identity = normalized_test_id(test["value"])
            if identity in origins:
                raise ValueError(
                    f"测试库存需要唯一 Suite/method：{identity}（{origins[identity]} 与 {path}: {selector}）。"
                )
            origins[identity] = f"{path}: {selector}"
            selectors[test["value"]] = selector
    return selectors


@cache
def test_selectors(group: str) -> dict[str, str]:
    selectors = raw_test_selectors(group)
    if group in {"all", "catalyst"}:
        return {
            test: selector
            for test, selector in selectors.items()
            if test.split("/", 1)[0] not in DRILL_ONLY_SUITES
        }
    if group == "network-drill":
        return {
            test: selector
            for test, selector in selectors.items()
            if test.split("/", 1)[0] in {"ReleaseNetworkDrillTests", "NetworkDrillDriftTests"}
        }
    if group in {"icloud", "icloud-drill"}:
        return {
            test: selector
            for test, selector in selectors.items()
            if test.split("/", 1)[0] == "ICloudCrossDeviceDrillTests"
        }
    return selectors


@cache
def test_inventory(group: str) -> set[str]:
    return set(test_selectors(group))


@cache
def test_case_inventory(group: str) -> dict[str, int]:
    effective = "all" if group in TEST_AREA_SUITES else group
    directory = ROOT / ("BIT101-iOSUITests" if effective == "ui" else "BIT101-iOSTests")
    sources = {
        str(path): active_swift_source(path.read_text(), effective, path=str(path))
        for path in directory.rglob("*.swift")
    }
    index = indexed_test_sources(tuple(sorted(sources.items())), effective)
    expected, enum_index = {}, None
    for _, facts in index.items():
        for test in facts["tests"]:
            count = test.get("testCaseCount")
            if count is None:
                arguments = test.get("arguments", [])
                match = (
                    re.fullmatch(r"([\w.]+)\.allCases", arguments[0])
                    if len(arguments) == 1
                    else None
                )
                if not match:
                    raise ValueError(f"参数库存需要字面量数组或 CaseIterable 枚举：{test['value']}")
                if enum_index is None:
                    enum_index = _build_enum_syntax_index(index, effective)
                scope = match[1].split(".")
                count = _resolve_case_iterable_count(test, scope, enum_index)
            if type(count) is not int or count <= 0:
                raise ValueError(f"参数库存需要有效测试实例：{test['value']}")
            expected[normalized_test_id(test["value"])] = count
    return {name: count for name, count in expected.items() if name in test_inventory(group)}
