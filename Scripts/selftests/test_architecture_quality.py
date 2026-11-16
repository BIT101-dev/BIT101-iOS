"""In-memory unit tests for module architecture, code quality, and project configuration rules."""

from __future__ import annotations

from ci_workflow_rules import project_build_setting_findings
from code_quality import (
    ast_has_view_request,
    check_duplicate_swift_imports,
    extension_dependency_findings,
    scheme_inventory_findings,
)
from module_import_rules import graph_errors
from swift_source_index import ROOT, swift_syntax_index_sources
from swift_type_index import SwiftTypeIndex


def _test_module_layer_graph() -> None:
    valid_graph = {
        "StorageCore": set(),
        "AuthDomain": set(),
        "AuthFeature": {"AuthDomain", "DesignSystemKit"},
        "DesignSystemKit": set(),
    }
    assert graph_errors(valid_graph) == []

    cyclic_graph = {
        "StorageCore": {"AuthDomain"},
        "AuthDomain": {"StorageCore"},
    }
    assert any("cycle" in err.lower() for err in graph_errors(cyclic_graph))

    upward_import = {
        "StorageCore": {"LoginFeature"},
        "LoginFeature": set(),
    }
    assert graph_errors(upward_import)


def _test_view_request_and_imports() -> None:
    bad_view = (
        "import SwiftUI\n"
        "import Foundation\n"
        "struct DemoView: View {\n"
        "    var body: some View {\n"
        '        let _ = URLRequest(url: URL(string: "https://example.com")!)\n'
        '        Text("Hi")\n'
        "    }\n"
        "}\n"
    )
    good_service = (
        "import Foundation\n"
        "struct DemoService {\n"
        "    func makeRequest(url: URL) -> URLRequest {\n"
        "        URLRequest(url: url)\n"
        "    }\n"
        "}\n"
    )
    view_path = str(ROOT / "Modules/Demo/Sources/DemoView.swift")
    svc_path = str(ROOT / "Modules/Demo/Sources/DemoService.swift")
    indexed = swift_syntax_index_sources(
        {view_path: bad_view, svc_path: good_service}, resolve_tests=False
    )
    types = SwiftTypeIndex(indexed)
    assert ast_has_view_request(
        indexed[view_path], types.conformances(view_path), indexed, resolver=types
    )
    assert not ast_has_view_request(
        indexed[svc_path], types.conformances(svc_path), indexed, resolver=types
    )

    dup_errors: list[str] = []
    check_duplicate_swift_imports(
        ("Demo.swift"), ("import Foundation\nimport Foundation\n"), dup_errors
    )
    assert len(dup_errors) == 1


def _test_project_and_scheme_rules() -> None:
    valid_scheme = '<Scheme LastUpgradeVersion="1600"><BuildAction/></Scheme>'
    dup_scheme = '<Scheme LastUpgradeVersion="1610"><BuildAction/></Scheme>'
    assert scheme_inventory_findings({"A.xcscheme": valid_scheme}) == []
    assert scheme_inventory_findings({"A.xcscheme": valid_scheme, "B.xcscheme": dup_scheme})

    project = {
        "rootObject": "root",
        "objects": {
            "root": {"buildConfigurationList": "cfgList"},
            "cfgList": {"buildConfigurations": ["dbg", "rel"]},
            "dbg": {
                "isa": "XCBuildConfiguration",
                "name": "Debug",
                "buildSettings": {
                    "SWIFT_COMPILATION_MODE": "singlefile",
                    "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG $(inherited)",
                    "STRING_CATALOG_GENERATE_SYMBOLS": "NO",
                    "SWIFT_EMIT_LOC_STRINGS": "NO",
                },
            },
            "rel": {
                "isa": "XCBuildConfiguration",
                "name": "Release",
                "buildSettings": {
                    "SWIFT_COMPILATION_MODE": "wholemodule",
                    "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited)",
                    "STRING_CATALOG_GENERATE_SYMBOLS": "NO",
                    "SWIFT_EMIT_LOC_STRINGS": "NO",
                },
            },
        },
    }
    assert project_build_setting_findings(ROOT, project) == []
    project["objects"]["dbg"]["buildSettings"]["SWIFT_EMIT_LOC_STRINGS"] = "YES"
    assert project_build_setting_findings(ROOT, project)

    assert extension_dependency_findings({"objects": {}})


def run_tests() -> None:
    _test_module_layer_graph()
    _test_view_request_and_imports()
    _test_project_and_scheme_rules()
