"In-memory unit tests for SwiftUI consistency helpers, interaction inventory, and request rules."

from __future__ import annotations

from pathlib import Path

from network_request_specs import complete as request_complete
from swift_scope_facts import forward_reachable, is_design_system_token_scope, reverse_reachable
from swift_source_index import swift_syntax_index_sources
from ui_consistency import check_spacing_literals
from ui_helpers import static_symbol_values
from ui_interaction_rules import journeys_for_source
from ui_source_facts import ast_has_marker, list_has_grouped_style, selection_control_has_feedback


def _test_symbol_resolution_and_markers() -> None:
    source = (
        "struct IconDemo {\n"
        '    let primary = "star.fill"\n'
        "    func iconName(flag: Bool) -> String {\n"
        '        return flag ? primary : "star"\n'
        "    }\n"
        "}\n"
    )
    facts = swift_syntax_index_sources({"IconDemo.swift": source}, resolve_tests=False)[
        "IconDemo.swift"
    ]
    resolved = static_symbol_values("iconName(flag: true)", facts, ["IconDemo"])
    assert set(resolved) == {"star.fill", "star"}
    assert ast_has_marker(facts, "struct IconDemo")
    assert ast_has_marker(facts, "primary", scope=["IconDemo"])

    spacing_src = (
        "import SwiftUI\n"
        "struct SpacingDemo: View {\n"
        "    var body: some View {\n"
        "        VStack(spacing: 12) {\n"
        '            Text("A").padding(0).padding(8)\n'
        "        }\n"
        "    }\n"
        "}\n"
    )
    sp_facts = swift_syntax_index_sources({"SpacingDemo.swift": spacing_src}, resolve_tests=False)[
        "SpacingDemo.swift"
    ]
    errors: list[str] = []
    check_spacing_literals(sp_facts, spacing_src, Path("SpacingDemo.swift"), errors, set())
    assert len(errors) == 2

    list_src = (
        "import SwiftUI\n"
        "struct ListDemo: View {\n"
        "    var body: some View {\n"
        '        List { Text("Row") }.appGroupedListStyle()\n'
        "    }\n"
        "}\n"
    )
    l_facts = swift_syntax_index_sources({"ListDemo.swift": list_src}, resolve_tests=False)[
        "ListDemo.swift"
    ]
    assert l_facts["listControls"]
    assert list_has_grouped_style(l_facts["listControls"][0], l_facts["listStyleModifiers"])

    picker_control = {
        "name": "Picker",
        "scope": ["Demo"],
        "invocation": "Picker(title, selection: $selection.appSelectionAction())",
    }
    assert selection_control_has_feedback(picker_control, [])


def _test_request_specs() -> None:
    assert not request_complete("community.papers", [], None)
    assert is_design_system_token_scope(["AppDesignSystem", "Map"])
    assert not is_design_system_token_scope(["CampusMapScreen"])
    graph = {"a": {"b"}, "b": {"c"}, "d": {"e"}}
    assert forward_reachable({"a"}, graph) == {"a", "b", "c"}
    assert reverse_reachable({"c"}, graph) == {"a", "b", "c"}
    documented = {"Modules/Demo/Sources/DemoView.swift": ["DemoUITests/testTap"]}
    assert journeys_for_source(documented, "Modules/Demo/Sources/DemoView.swift:SubView") == {
        "DemoUITests/testTap"
    }


def run_tests() -> None:
    _test_symbol_resolution_and_markers()
    _test_request_specs()
