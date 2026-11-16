"""Declare App test inventories and verify smoke capability coverage."""

from functools import cache, lru_cache
from pathlib import Path
import re

from smoke_call_graph import (
    _build_enum_syntax_index,
    _is_owner_path,
    _resolve_case_iterable_count,
    platform_smoke_calls as platform_smoke_calls,
    reachable_smoke_calls as reachable_smoke_calls,
    smoke_receiver_resolver,
)
from swift_source_index import swift_test_index_sources
from validation_compilation import active_swift_source
from validation_media import fixture_resource_findings as fixture_resource_findings
from validation_policy import (
    MANUAL_CAPABILITY_SCENARIOS,
    NETWORK_CAPABILITIES,
    manual_capabilities as manual_capabilities,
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
        "ErrorReportAndSchedulePolicyTests",
        "ExtendedSchedulePolicyTests",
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
        "ScheduleModuleBoundaryTests",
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
        "AppSettingsPersistenceBoundaryTests",
        "AppUpdateCheckerTests",
        "CampusMapLocationTests",
        "ComposerDraftStorageTests",
        "ErrorReportAndSchedulePolicyTests",
        "ErrorReportURLRedactionTests",
        "ExperimentalPreferenceCloudSyncTests",
        "NetworkDiagnosticSupportTests",
        "ExternalScheduleInfrastructureTests",
        "CommunityRecoveryCompositionTests",
        "FeatureCompositionTests",
        "GalleryRecommendationPrefetchTests",
        "ICloudSmokeEvidenceTests",
        "ImageCacheDiskQuotaTests",
        "InfrastructureTests",
        "KeyboardAccessoryOwnershipTests",
        "MediaAvailabilityTests",
        "MediaDependencyTests",
        "MediaPresentationTests",
        "NetworkClientTests",
        "NetworkSmokeSMSPromptTests",
        "PaperCommentPagingTests",
        "PaperContentRecoveryTests",
        "NetworkEvidenceProjectionTests",
        "NetworkSmokeCoverageTests",
        "NetworkSmokeExternalContentTests",
        "NetworkSmokeRegressionContractTests",
        "NetworkBusinessDiagnosticsTests",
        "TrustedTranscriptRecoveryTests",
        "MaintenancePerformanceTests",
        "PersistentBackupPreparationTests",
        "PreferenceCloudPayloadTests",
        "PreferenceMergeTests",
        "ReleaseNetworkSmokeLifecycleTests",
        "ReleaseRuntimeContractTests",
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

SMOKE_ONLY_SUITES = (
    "ReleaseNetworkSmokeTests",
    "NetworkSmokeRegressionTests",
    "ICloudCrossDeviceSmokeTests",
)


def inventory_findings(suites: set[str]) -> list[str]:
    registered = set().union(*TEST_AREA_SUITES.values())
    return [f"行为测试 suite 需要领域归属：{suite}" for suite in sorted(suites - registered)] + [
        f"行为测试领域归属需要清理：{suite}" for suite in sorted(registered - suites)
    ]


def _collect_reachable_capabilities(
    index: dict, actual: dict, reachable: dict, types, receiver_owner
) -> tuple[dict, dict]:
    from network_capability_rules import (
        api_invocations,
        call_can_execute,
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
            if len(matches) == 1:
                reachable_capabilities[route].add((owner, method_signature(matches[0][1])))
    edges = {}
    for owner, functions in all_functions.items():
        for path, fn in functions:
            key = (owner, method_signature(fn))
            edges[key] = set()
            for call in api_invocations(index[path]):
                if not (fn["start"] <= call["start"] < fn["end"]) or not call_can_execute(
                    index[path], call
                ):
                    continue
                expression = (call.get("calledExpression") or "").removeprefix("self.")
                if "." in expression:
                    continue
                matches = matching_api_calls(index, functions, dict(call, path=path), types=types)
                if len(matches) == 1:
                    edges[key].add((owner, method_signature(matches[0][1])))
    for calls in reachable_capabilities.values():
        waiting = list(calls)
        while waiting:
            for target in edges.get(waiting.pop(), set()) - calls:
                calls.add(target)
                waiting.append(target)
    return reachable_capabilities, all_functions


def network_capability_findings(
    index: dict,
    *,
    precomputed: tuple[dict, dict] | None = None,
    exec_index: dict | None = None,
) -> list[str]:
    from network_capability_rules import business_methods, execution_index, method_signature
    from swift_type_index import SwiftTypeIndex
    from validation_manual import MANUAL_DEVICE_CHECKS, MANUAL_SCENARIOS

    index = exec_index if exec_index is not None else execution_index(index)
    actual, reachable = precomputed or (business_methods(index), reachable_smoke_calls(index))
    types = SwiftTypeIndex(index)
    receiver_owner = smoke_receiver_resolver(index)
    reachable_capabilities, _ = _collect_reachable_capabilities(
        index, actual, reachable, types, receiver_owner
    )
    errors = [
        f"新增生产服务需要网络能力验收归属：{owner}"
        for owner in actual.keys() - NETWORK_CAPABILITIES.keys()
    ]
    expected_manual = {
        (owner, method)
        for owner, methods in NETWORK_CAPABILITIES.items()
        for method, route in methods.items()
        if route in MANUAL_DEVICE_CHECKS
    }
    registered_manual = {
        (owner, method)
        for owner, methods in MANUAL_CAPABILITY_SCENARIOS.items()
        for method in methods
    }
    if expected_manual != registered_manual:
        errors.append(
            "人工网络能力需要逐方法登记验收场景："
            + str(sorted(expected_manual ^ registered_manual))
        )
    for name, routes in NETWORK_CAPABILITIES.items():
        signatures = {method_signature(function) for _, function in actual.get(name, [])}
        if signatures != set(routes):
            added = sorted(signatures - routes.keys())
            removed = sorted(routes.keys() - signatures)
            errors.append(f"网络能力需要验收归属：{name} 新增 {added}；清理 {removed}")
        for signature, route in routes.items():
            if route not in reachable_capabilities.keys() | MANUAL_DEVICE_CHECKS:
                errors.append(f"网络能力需要有效验收入口：{name}.{signature} → {route}")
            elif (
                route in reachable_capabilities
                and (name, signature) not in reachable_capabilities[route]
            ):
                errors.append(
                    f"网络能力需要对应入口中的静态可达服务调用：{name}.{signature} → {route}"
                )
            elif route in MANUAL_DEVICE_CHECKS and MANUAL_CAPABILITY_SCENARIOS.get(name, {}).get(
                signature
            ) not in MANUAL_SCENARIOS.get(
                route, {"delivery"} if route == "feedback-delivery" else set()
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
            if test.split("/", 1)[0] not in SMOKE_ONLY_SUITES
        }
    if group == "network-smoke":
        return {
            test: selector
            for test, selector in selectors.items()
            if test.split("/", 1)[0] in {"ReleaseNetworkSmokeTests", "NetworkSmokeRegressionTests"}
        }
    if group in {"icloud", "icloud-smoke"}:
        return {
            test: selector
            for test, selector in selectors.items()
            if test.split("/", 1)[0] == "ICloudCrossDeviceSmokeTests"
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
