"""Validate Swift Package targets, module layer dependencies, and resource capability ownership."""

from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys

sys.dont_write_bytecode = True

from module_import_rules import (
    graph_errors,
    imported_modules,
    imports_in_text,
    layer,
    platform_errors,
    raw_imports,
)
from network_capability_rules import (
    FOUNDATION_COLLECTION_TYPES,
    NETWORK_PLATFORM_CONNECTION_TYPES,
    NETWORK_PLATFORM_TRANSPORT_TYPES,
    business_methods,
    reachable_drill_calls,
)
from swift_source_index import (
    canonical_type_scope,
    swift_code,
    swift_syntax_index_sources,
)
from swift_type_index import SwiftTypeIndex, compilation_unit
from validation_guide import coverage_registry_findings
from validation_inputs import manifest_targets, read_manifest

ROOT = Path(__file__).resolve().parents[2]

GLOBAL_RESOURCE_PATTERN = (
    r"\b(?:UserDefaults\s*\.\s*standard|URLSession\s*\.\s*shared|URLCache\s*\.\s*shared|"
    r"HTTPCookieStorage\s*\.\s*shared|FileManager\s*\.\s*default|"
    r"UIApplication\s*\.\s*shared|UIScreen\s*\.\s*main)\b"
)

SERVICE_RESOURCE_OWNERS = {
    "web": {
        ("GalleryFeature", "GalleryWebView"),
        ("GalleryFeature", "GalleryWebCoordinator"),
        ("GalleryFeature", "GalleryDependencies"),
        ("GalleryFeature", "GalleryWebContainer"),
    },
    "transport": {
        ("TransportCore", owner)
        for owner in (
            "HTTPClient",
            "HTTPTransmissionMetrics",
            "HTTPBoundedTransfer",
            "HTTPTransport",
            "URLSession",
            "URLSessionTransport",
            "NoRedirectURLSessionDelegate",
            "HTTPSUpgradingRedirectDelegate",
            "UncachedHTTPTransport",
        )
    },
    "cache": {("TransportCore", "URLSessionTransport")},
    "requests": {
        ("TransportCore", owner)
        for owner in (
            "HTTPClient",
            "HTTPTransport",
            "URLSession",
            "URLSessionTransport",
            "UncachedHTTPTransport",
        )
    },
    "connections": {("TransportCore", "NetworkPathState"), ("BIT101-iOS", "UITestControlServer")},
    "errors": {("TransportCore", "ErrorChain")},
    "form": {("TransportCore", "HTTPFormEncoding")},
    "files": {("StorageCore", "LocalAppFileService")},
    "preferences": {("BIT101-iOS", "AppFileDirectories")},
}


def _resource_permitted_checker(path: str, facts: dict):
    unit = compilation_unit(path)
    spans = []
    for key in (
        "functionRanges",
        "invocations",
        "members",
        "scopedIdentifiers",
        "typeNames",
        "typedVariables",
    ):
        for node in facts.get(key, ()):
            if "start" not in node:
                continue
            scope = list(node.get("scope", ()))
            nominal = canonical_type_scope(scope)
            if not nominal:
                continue
            start = node["start"]
            end = node.get("end") or (start + len(node.get("value", node.get("name", "")).encode()))
            spans.append((start, end, len(nominal), (unit, ".".join(nominal))))

    def permitted(capability: str, offset: int) -> bool:
        allowed = SERVICE_RESOURCE_OWNERS[capability]
        enclosing = [span for span in spans if span[0] <= offset < span[1]]
        if not enclosing:
            return False
        best = min(enclosing, key=lambda span: (span[1] - span[0], -span[2]))
        return best[3] in allowed or (unit, best[3][1].split(".", 1)[0]) in allowed

    return permitted


def service_resource_patterns(path: str) -> list[tuple[str, str, str | None]]:
    patterns: list[tuple[str, str, str | None]] = [
        (r"\bAsyncImage\b", "load remote images through MediaKit", None),
        (r"\b(?:Process|NSTask)\b", "keep subprocess execution in host tooling", None),
        (
            r"\b(?:" + "|".join(sorted(NETWORK_PLATFORM_TRANSPORT_TYPES | {"URLCache"})) + r")\b",
            "use TransportCore transport and cache services",
            "transport",
        ),
        (
            r"\.\s*(?:data|download|upload|bytes)\s*\(\s*for\s*:",
            "send requests through HTTPClient",
            "requests",
        ),
        (
            r"\.\s*(?:dataTask|downloadTask|uploadTask|webSocketTask)\s*\(",
            "send requests through HTTPClient",
            "requests",
        ),
        (
            r"\b(?:"
            + "|".join(
                sorted(
                    NETWORK_PLATFORM_CONNECTION_TYPES
                    | {"NWPathMonitor", "NWTCPConnection", "NWUDPSession"}
                )
            )
            + r")\b",
            "use TransportCore network services",
            "connections",
        ),
        (
            r"\.\s*userInfo\s*\[\s*NSUnderlyingErrorKey\s*\]",
            "traverse underlying errors through ErrorChain",
            "errors",
        ),
        (
            r"\bCharacterSet\s*\.\s*urlQueryAllowed\b",
            "encode form fields through HTTPFormEncoding",
            "form",
        ),
        (
            r"\bFileManager\b(?!\s*\.\s*(?:SearchPathDirectory|SearchPathDomainMask|"
            r"DirectoryEnumerationOptions|VolumeEnumerationOptions|URLRelationship|"
            r"ItemReplacementOptions)\b)",
            "use AppFileService",
            "files",
        ),
        (
            r"\b(?:Data|NSData|NSMutableData|String|NSString|NSMutableString|XMLParser|"
            + "|".join(sorted(FOUNDATION_COLLECTION_TYPES))
            + r")\s*(?:\.\s*self\s*)?(?:\.\s*init\s*)?\(\s*"
            + r"(?:contentsOf|contentsOfFile|contentsOfURL|contentsOfMappedFile)\s*:",
            "read files through AppFileService",
            "files",
        ),
        (
            r"\b(?:FileHandle|NSFileHandle)\b(?!\s*\.\s*standard(?:Output|Error)\b)|"
            r"\b(?:NSFileCoordinator|CGImageSourceCreateWithURL|CGImageDestinationCreateWithURL)\b",
            "access files through AppFileService",
            "files",
        ),
        (
            r"\bUserDefaults\s*\.\s*standard\b|\bUserDefaults\s*=\s*\.\s*standard\b|"
            r"\bUserDefaults\s*(?:\(|\.\s*init\b)",
            "select preferences through the host storage entry",
            "preferences",
        ),
    ]
    if path.startswith("Modules/") and not path.startswith("Modules/TransportCore/"):
        patterns.append(
            (
                r"\bURLSessionTransport\s*\.\s*(?:make|clearSharedCache)\b",
                "inject host-selected transport resources",
                None,
            )
        )
    if path.startswith("Modules/") and not path.startswith("Modules/StorageCore/"):
        patterns.append(
            (
                r"\bLocalAppFileService\s*(?:\(|\.\s*init\b)",
                "inject host-selected file resources",
                None,
            )
        )
    if path.startswith("Modules/ScheduleFeature/"):
        patterns.append(
            (r"\bDateFormatter\s*\(", "format schedule dates through ScheduleDateCodec", None)
        )
    return patterns


def ownership_errors(scope: str, source: str, path: str, facts: dict) -> list[str]:
    if layer(scope) is None:
        return []
    code = swift_code(source)
    permitted = _resource_permitted_checker(path, facts)
    patterns = [GLOBAL_RESOURCE_PATTERN]
    if scope != "TransportCore":
        patterns.append(r"\bURLSessionTransport\s*\.\s*(?:make|clearSharedCache)\b")
    if scope != "StorageCore":
        patterns.append(
            (
                "\\bAppFileSystem\\s*\\.\\s*files\\b|\\b(?:LocalAppFileService|UserDefau"
                "lts)\\s*(?:\\(|\\.\\s*init\\b)"
            )
        )
    errors = []
    for pattern in patterns:
        for match in re.finditer(pattern, code):
            offset = len(source[: match.start()].encode())
            if (
                scope == "TransportCore"
                and re.fullmatch(r"URLCache\s*\.\s*shared", match[0])
                and permitted("cache", offset)
            ):
                continue
            errors.append(f"resource ownership: {scope} uses {match[0].strip()}")
    return errors


def service_border_errors(path: str, source: str, facts: dict) -> list[str]:
    code = swift_code(source)
    permitted = _resource_permitted_checker(path, facts)
    local_method_defs = {fn["name"] for fn in facts.get("functionRanges", ())}
    errors = []
    for pattern, rule, capability in service_resource_patterns(path):
        for match in re.finditer(pattern, code):
            token = match[0].strip()
            offset = len(source[: match.start()].encode())
            if token == "WKWebView" and permitted("web", offset):
                continue
            if capability and permitted(capability, offset):
                continue
            if token.startswith("."):
                method_name = re.sub(r"^\.\s*|\s*\(.*$", "", token)
                if method_name in local_method_defs:
                    continue
            line = source.encode()[:offset].count(b"\n") + 1
            errors.append(f"service border: {path}:{line}: {rule} ({token})")
    return errors


def native_target_errors(root: Path, package: dict, modules: set[str]) -> list[str]:
    from code_quality import native_project_targets
    from validation_inputs import (
        NATIVE_PRODUCT_ROOTS,
        NATIVE_TEST_ROOTS,
        SWIFT_ROOTS,
        native_project_paths,
        repository_input_names,
    )

    project = json.loads(
        subprocess.check_output(
            [
                "plutil",
                "-convert",
                "json",
                "-o",
                "-",
                str(root / "BIT101-iOS.xcodeproj/project.pbxproj"),
            ],
            text=True,
        )
    )
    errors: list[str] = []
    for identifier, path in native_project_paths(project, root).items():
        if project["objects"][identifier].get("isa") == "PBXFileReference" and not path.exists():
            rel = path.relative_to(root) if path.is_relative_to(root) else path
            errors.append(f"工程文件引用需要对应实际文件：{rel}")
    inventory = {
        root / name
        for name in repository_input_names(root)
        if Path(name).suffix == ".swift"
        and Path(name).parts[0] in SWIFT_ROOTS
        and (root / name).is_file()
    }
    compiled = set()
    for name, declared, sources in native_project_targets(project, root):
        compiled.update(sources)
        for source in sorted(sources - inventory):
            errors.append(
                f"native target {name} source requires validation inventory registration: "
                f"{source.relative_to(root)}"
            )
        actual = {
            module
            for source in sources
            for module in imports_in_text(source.read_text(encoding="utf-8"))
        }
        exported = {
            module
            for product in package["products"]
            if product["name"] in declared
            for module in product["targets"]
        }
        for module in actual & modules - exported:
            errors.append(f"native target {name} imports undeclared product for {module}")
    for source in sorted(inventory - compiled):
        if source.relative_to(root).parts[0] in NATIVE_PRODUCT_ROOTS + NATIVE_TEST_ROOTS:
            errors.append(f"native source requires target membership: {source.relative_to(root)}")
    return errors


def check_test_consumers(errors: list[str], modules: dict, root: Path, support: dict, tests: dict):
    for name, info in (support | tests).items():
        source_root = root / info["path"]
        if not source_root.is_dir() or not info["path"].startswith("ModuleTests/"):
            errors.append(f"test source root requires ModuleTests ownership: {name}")
        actual = imported_modules(source_root).keys() & (modules.keys() | support.keys())
        if actual != info["dependencies"]:
            errors.append(
                f"test consumer {name}: declared {sorted(info['dependencies'])}, "
                f"imports {sorted(actual)}"
            )
    if len(tests) < 2:
        errors.append("test consumers require independent source roots")


def main(
    shared_syntax: dict[str, dict] | None = None,
    shared_types: SwiftTypeIndex | None = None,
) -> int:
    root = ROOT
    try:
        package = read_manifest(root)
        targets = manifest_targets(package)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"module-border: {error}", file=sys.stderr)
        return 1

    from validation_inputs import NATIVE_PRODUCT_ROOTS
    from validation_test_areas import network_capability_findings

    modules = {name: info for name, info in targets.items() if info["path"].startswith("Modules/")}
    support = {
        name: info
        for name, info in targets.items()
        if info["type"] == "regular" and info["path"].startswith("ModuleTests/")
    }
    tests = {name: info for name, info in targets.items() if info["type"] == "test"}
    errors: list[str] = coverage_registry_findings(set(modules))
    unknown = targets.keys() - modules.keys() - support.keys() - tests.keys()
    if unknown:
        errors.append(f"unclassified source targets: {sorted(unknown)}")
    roots = {path.name for path in (root / "Modules").iterdir() if path.is_dir()}
    if modules.keys() != roots:
        errors.append(f"module source roots differ from manifest: {sorted(modules.keys() ^ roots)}")
    errors.extend(graph_errors({name: info["dependencies"] for name, info in modules.items()}))

    module_files = {
        module: [
            p.relative_to(root).as_posix() for p in sorted((root / info["path"]).rglob("*.swift"))
        ]
        for module, info in modules.items()
    }
    native_files = {
        name: [p.relative_to(root).as_posix() for p in sorted((root / name).rglob("*.swift"))]
        for name in NATIVE_PRODUCT_ROOTS
    }
    all_rels = [rel for group in (*module_files.values(), *native_files.values()) for rel in group]
    if shared_syntax is not None and all(str(root / rel) in shared_syntax for rel in all_rels):
        prod_index = {rel: shared_syntax[str(root / rel)] for rel in all_rels}
        raw_sources = {
            rel: prod_index[rel].get("source") or (root / rel).read_text(encoding="utf-8")
            for rel in all_rels
        }
    else:
        raw_sources = {rel: (root / rel).read_text(encoding="utf-8") for rel in all_rels}
        prod_index = swift_syntax_index_sources(raw_sources, resolve_tests=False)

    known_modules = set(modules)
    ui_modules: set[str] = set()
    for module, info in modules.items():
        source_root = root / info["path"]
        if info["type"] != "regular" or info["path"] != f"Modules/{module}/Sources":
            errors.append(f"{module} requires a regular target at Modules/{module}/Sources")
        if not source_root.is_dir():
            errors.append(f"{module} source root missing: {source_root}")
            continue
        for rel in module_files[module]:
            text = raw_sources[rel]
            facts = prod_index[rel]
            imports = raw_imports(text)
            if "SwiftUI" in imports:
                ui_modules.add(module)
            errors.extend(platform_errors(module, imports))
            errors.extend(ownership_errors(module, text, rel, facts))
            errors.extend(service_border_errors(rel, text, facts))
        actual = imported_modules(source_root)
        for dependency in info["dependencies"] - actual.keys():
            errors.append(f"{module} declares unused {dependency}")
        for imported, files in actual.items():
            if imported not in known_modules:
                errors.append(
                    f"{module} imports unknown module {imported}: {', '.join(sorted(files))}"
                )
            elif imported not in info["dependencies"]:
                errors.append(f"{module} imports undeclared {imported}: {', '.join(sorted(files))}")

    for name in NATIVE_PRODUCT_ROOTS:
        for rel in native_files[name]:
            errors.extend(service_border_errors(rel, raw_sources[rel], prod_index[rel]))

    errors.extend(coverage_registry_findings(known_modules, ui_modules))
    check_test_consumers(errors, modules, root, support, tests)
    errors.extend(native_target_errors(root, package, known_modules))

    prod_types = SwiftTypeIndex(prod_index) if shared_types is None else SwiftTypeIndex(prod_index)
    errors.extend(
        network_capability_findings(
            prod_index,
            precomputed=(
                business_methods(prod_index, types=prod_types),
                reachable_drill_calls(prod_index, types=prod_types),
            ),
            types=prod_types,
        )
    )
    if errors:
        for error in errors:
            print(f"module-border: {error}", file=sys.stderr)
        return 1

    print(f"module-border: {len(modules)} module source roots and direct dependencies pass")
    return 0
