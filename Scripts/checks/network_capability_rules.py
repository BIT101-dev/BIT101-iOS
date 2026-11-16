"Resolve business network service methods and drill reachability directly from SwiftSyntax facts."

from __future__ import annotations

from pathlib import Path
import re

from swift_scope_facts import forward_reachable, is_test_source_path
from swift_source_index import argument_parameter_bindings
from swift_type_index import SwiftBindingTypes, SwiftTypeIndex, compilation_unit, receiver_resolver

NETWORK_TRANSPORT_TYPES = {
    "HTTPClient",
    "HTTPTransport",
    "URLSession",
    "CommunityAPIClient",
    "CommunitySession",
    "URLSessionTask",
    "URLSessionDataTask",
    "URLSessionUploadTask",
    "URLSessionDownloadTask",
    "URLSessionStreamTask",
    "URLSessionWebSocketTask",
    "URLSessionDataTaskPublisher",
    "NSURLConnection",
    "NWConnection",
    "NWConnectionGroup",
    "NWListener",
    "NWBrowser",
    "NetService",
    "NetServiceBrowser",
    "NSNetService",
    "NSNetServiceBrowser",
    "WKWebView",
}

NETWORK_PLATFORM_CONNECTION_TYPES = {
    name for name in NETWORK_TRANSPORT_TYPES if name.startswith("NW")
}

NETWORK_PLATFORM_TRANSPORT_TYPES = (
    NETWORK_TRANSPORT_TYPES
    - NETWORK_PLATFORM_CONNECTION_TYPES
    - {"HTTPClient", "HTTPTransport", "CommunityAPIClient", "CommunitySession"}
)

FOUNDATION_COLLECTION_TYPES = {
    "NSDictionary",
    "NSMutableDictionary",
    "NSArray",
    "NSMutableArray",
}

NETWORK_TRANSPORT_METHODS = {
    "send",
    "receive",
    "sendPing",
    "resume",
    "start",
    "data",
    "bytes",
    "upload",
    "download",
    "receiveMessage",
    "readData",
    "write",
    "request",
    "requestData",
    "requestVoid",
    "sink",
    "subscribe",
    "sendSynchronousRequest",
    "sendAsynchronousRequest",
    "publish",
    "resolve",
    "startMonitoring",
    "stopMonitoring",
    "stop",
    "setTXTRecord",
    "searchForServices",
    "searchForBrowsableDomains",
    "searchForRegistrationDomains",
    "load",
    "loadHTMLString",
    "loadFileURL",
    "reload",
    "reloadFromOrigin",
    "goBack",
    "goForward",
}

INFRASTRUCTURE_TRANSPORT_MODULES = {
    "TransportCore",
    "CommunityTransport",
    "CommunityPersistence",
    "ScheduleSharedStore",
    "StorageCore",
}

INFRASTRUCTURE_TRANSPORT_OWNERS = {
    "ScoreDomain.TrustedTranscriptReport",
    "ScheduleInfrastructure.SchedulePersistenceStore",
    "BIT101-iOS.AppScheduleSchoolSessionRestorer",
    "MediaKit.RemoteImageCache",
    "MediaKit.RemoteStillImageLoader",
    "MediaKit.RemoteAnimatedImage.Coordinator",
    "MediaKit.ImageQuickLookPresenter",
    "MediaKit.ImageQuickLookPresenter.Coordinator",
}

LOCAL_HELPER_METHODS = {
    "MediaKit.MediaEnvironment": {
        "loadBoundedImageData",
        "remotePreviewFile",
        "cachedRemotePreviewFile",
        "usedBytes",
        "enforceCurrentLimit",
        "clearCaches",
    },
    "BIT101-iOS.BIT101APIClient": {
        "sendRequest",
        "submitSchoolServiceLogin",
        "submitSchoolLoginForm",
    },
    "BIT101-iOS.FeedbackSubmissionClient": {"submitNetworkDrill"},
    "PaperFeature.PaperService": {"cachedPaper"},
}


def transport_method(expression: str) -> str:
    return expression.rsplit(".", 1)[-1].partition("(")[0]


def method_signature(function: dict) -> str:
    signature = (
        ("static " if function.get("isStatic") else "")
        + function["name"]
        + "("
        + ",".join(
            parameter["label"] + ":" + re.sub(r"\s+", "", parameter["type"])
            for parameter in function.get("parameters", [])
        )
        + ")"
    )
    return signature + (
        "->" + re.sub(r"\s+", "", function.get("returnType") or "Void")
        if function.get("returnOverload")
        else ""
    )


def api_argument_bindings(function: dict, call: dict) -> list[list[dict]]:
    labels = list(call.get("argumentLabels", []))
    trailing = [item for item in call.get("closureArguments", []) if item[0] >= len(labels)]
    if trailing:
        parameters = function.get("parameters", [])
        if len(parameters) < len(trailing):
            return []
        declared = call.get("trailingClosureLabels", [""] * len(trailing))
        result = []
        for first in {parameter["label"] for parameter in parameters}:
            for binding in argument_parameter_bindings(parameters, labels + [first, *declared[1:]]):
                if binding not in result:
                    result.append(binding)
        return result
    return argument_parameter_bindings(function.get("parameters", []), labels)


def api_invocations(facts: dict) -> list[dict]:
    return facts.get("invocations", []) + [
        dict(
            member,
            calledExpression=member["value"],
            argumentLabels=[],
            arguments=[],
            isMemberRead=True,
        )
        for member in facts.get("members", [])
        if not member.get("isAssignmentTarget")
    ]


def matching_api_calls(
    index: dict,
    candidates: list[tuple[str, dict]],
    call: dict,
    *,
    types=None,
    conservative: bool = False,
) -> list[tuple[str, dict]]:
    del index, types, conservative
    if not candidates:
        return []
    expr = call.get("calledExpression", "")
    name = "init" if expr.endswith(".init") else expr.rsplit(".", 1)[-1]
    is_member_read = bool(call.get("isMemberRead"))
    matched = []
    for path, function in candidates:
        fn_name = function.get("name", "")
        if fn_name != name and not (fn_name == "init" and name[:1].isupper()):
            continue
        if is_member_read:
            if not function.get("parameters"):
                matched.append((path, function))
            continue
        if "parameters" not in function or api_argument_bindings(function, call):
            matched.append((path, function))
    return matched


def _is_drill_harness_file(path: str) -> bool:
    name = Path(path).name
    return name.startswith(("ReleaseNetworkDrill", "NetworkDrill", "CommunityWrite"))


def _function_calls_transport(facts: dict, function: dict) -> bool:
    start = function.get("bodyStart", function["start"])
    end = function["end"]
    for call in facts.get("invocations", []):
        if not start <= call["start"] < end:
            continue
        expr = call.get("calledExpression", "")
        method = transport_method(expr)
        if method in {"send", "request", "requestData", "requestVoid", "upload", "download"}:
            if "." in expr:
                return True
    return False


def business_methods(
    index: dict, *, types: SwiftTypeIndex | None = None
) -> dict[str, list[tuple[str, dict]]]:
    from swift_source_index import active_swift_source
    from validation_guide import EXPLICIT_CAPABILITY_METHODS, SERVICE_CAPABILITY_RULES
    from validation_inputs import NATIVE_PRODUCT_ROOTS

    types = types or SwiftTypeIndex(index)
    protocols = {
        types.resolve(path, ".".join(node["scope"] + [node["name"]]), aliases=False)
        for path, facts in index.items()
        for node in facts.get("declarations", [])
        if node["kind"] == "protocol"
    }
    regular_sources = {
        path: active_swift_source(facts["source"], "restore", path=path).encode()
        for path, facts in index.items()
        if "source" in facts and not is_test_source_path(path)
    }
    result: dict[str, list[tuple[str, dict]]] = {}
    for path, facts in index.items():
        if is_test_source_path(path) or _is_drill_harness_file(path):
            continue
        unit = compilation_unit(path)
        if unit in INFRASTRUCTURE_TRANSPORT_MODULES:
            continue
        regular = regular_sources.get(path)
        for function in facts.get("functionRanges", []):
            if function.get("lexicalScope") or function.get("isPrivate"):
                continue
            if regular is not None and regular[function["start"] : function["start"] + 1] in {
                b" ",
                b"\n",
                b"\r",
            }:
                continue
            scope = function["scope"]
            target = types.resolve(path, ".".join(scope), aliases=False)
            if target in protocols or types.returns_view(path, function):
                continue
            if target and any(
                base.rsplit(".", 1)[-1] in {"View", "ViewModifier", "App", "Scene", "HTTPTransport"}
                for base in types.bases(target)
            ):
                continue
            identity = ".".join(types.function_scope(path, scope))
            if identity in INFRASTRUCTURE_TRANSPORT_OWNERS:
                continue
            name = function["name"]
            if name in LOCAL_HELPER_METHODS.get(identity, set()):
                continue
            explicit = (
                name in EXPLICIT_CAPABILITY_METHODS.get(identity, frozenset())
                or name in SERVICE_CAPABILITY_RULES.get(identity, ("", {}))[1]
            )
            if identity in SERVICE_CAPABILITY_RULES:
                in_app = unit in NATIVE_PRODUCT_ROOTS
                exposed = function.get("isExported") or in_app or explicit
                is_capability = explicit or (
                    bool(function.get("isAsync"))
                    and (
                        identity != "BIT101-iOS.AppNativeSchoolAuthentication"
                        or name == "verifyIdentity"
                    )
                )
                if exposed and is_capability:
                    result.setdefault(identity, []).append((path, function))
            elif (function.get("isExported") or unit in NATIVE_PRODUCT_ROOTS) and (
                bool(function.get("isAsync")) and _function_calls_transport(facts, function)
            ):
                result.setdefault(identity, []).append((path, function))
    return result


def reachable_drill_calls(
    index: dict, *, types: SwiftTypeIndex | None = None
) -> dict[str, list[dict]]:
    types = types or SwiftTypeIndex(index)
    bindings = SwiftBindingTypes(index, types)
    resolve_recv = receiver_resolver(
        index, types=types, binding_types=bindings, follow_parameters=True
    )
    nodes: dict[tuple[str, int, int], dict] = {}
    by_owner_name: dict[tuple[str, str], list[tuple[str, dict]]] = {}
    by_unit_name: dict[tuple[str, str], list[tuple[str, dict]]] = {}
    top_level_by_unit_name: dict[tuple[str, str], list[tuple[str, dict]]] = {}
    seeds: dict[str, set[tuple[str, int, int]]] = {"network": set(), "community-writes": set()}

    for path, facts in index.items():
        if is_test_source_path(path):
            continue
        unit = compilation_unit(path)
        fname = Path(path).name
        for fn in (
            facts.get("functionRanges", [])
            + facts.get("accessorRanges", [])
            + facts.get("callableRanges", [])
            + [row for row in facts.get("initializers", []) if row.get("isExplicitInitializer")]
        ):
            key = (path, fn["start"], fn["end"])
            nodes[key] = fn
            owner = ".".join(types.function_scope(path, fn["scope"]))
            by_owner_name.setdefault((owner, fn["name"]), []).append((path, fn))
            by_unit_name.setdefault((unit, fn["name"]), []).append((path, fn))
            if not fn["scope"]:
                top_level_by_unit_name.setdefault((unit, fn["name"]), []).append((path, fn))
            if fname.startswith(("ReleaseNetworkDrill", "NetworkDrill")):
                seeds["network"].add(key)
            elif fname.startswith("CommunityWrite"):
                seeds["community-writes"].add(key)

    calls_in_node: dict[tuple[str, int, int], list[dict]] = {key: [] for key in nodes}
    edges: dict[tuple[str, int, int], set[tuple[str, int, int]]] = {key: set() for key in nodes}

    for path, facts in index.items():
        if is_test_source_path(path):
            continue
        unit = compilation_unit(path)
        file_nodes = [key for key in nodes if key[0] == path]
        for call in api_invocations(facts):
            enclosing = [key for key in file_nodes if key[1] <= call["start"] < key[2]]
            if not enclosing:
                continue
            caller = min(enclosing, key=lambda key: key[2] - key[1])
            call_with_path = dict(call, path=path)
            calls_in_node[caller].append(call_with_path)
            expr = call.get("calledExpression", "")
            method = expr.rsplit(".", 1)[-1]
            owner = resolve_recv(call_with_path)
            candidates = list(by_owner_name.get((owner, method), ())) if owner else []
            if "." not in expr.removeprefix("self."):
                caller_owner = ".".join(types.function_scope(path, call["scope"]))
                candidates.extend(by_owner_name.get((caller_owner, method), ()))
                candidates.extend(top_level_by_unit_name.get((unit, method), ()))
            for target_path, target_fn in matching_api_calls(index, candidates, call_with_path):
                target_key = (target_path, target_fn["start"], target_fn["end"])
                if target_key in nodes:
                    edges[caller].add(target_key)

    output: dict[str, list[dict]] = {"network": [], "community-writes": []}
    for route in ("network", "community-writes"):
        reached = forward_reachable(seeds[route], edges)
        seen: set[tuple] = set()
        route_calls = [call for node_key in reached for call in calls_in_node.get(node_key, ())]
        for call in route_calls:
            sig = (call["path"], call.get("start"), call.get("calledExpression"))
            if sig not in seen:
                seen.add(sig)
                output[route].append(call)
    return output
