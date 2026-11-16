"""In-memory unit tests for workflow dependency closure, conditional compilation, and coverage."""

from __future__ import annotations

from unittest.mock import patch

from validation_compilation import active_swift_source, declared_condition_findings, prepare_cache
from validation_coverage import percentages, regressions
from validation_environment import input_identity_complete, native_destinations_complete
from validation_inputs import (
    includes_input,
    python_execution_modules,
    script_dependency_closure,
)
from validation_policy import (
    manual_capabilities,
    owner_capability_routes,
    resolve_capability_target,
)


def _test_dependency_closure_and_inputs() -> None:
    mods = {
        "syntax.swift_source_index": "Scripts/syntax/swift_source_index.py",
        "checks.ui_rules": "Scripts/checks/ui_rules.py",
        "workflow.validation_inputs": "Scripts/workflow/validation_inputs.py",
    }
    resolved = python_execution_modules(mods, "checks")
    assert resolved["swift_source_index"] == "Scripts/syntax/swift_source_index.py"
    assert resolved["validation_inputs"] == "Scripts/workflow/validation_inputs.py"

    closure = script_dependency_closure(
        frozenset({"run-static-audit.sh"}),
        {
            "run-static-audit.sh": 'python3 "$ROOT_DIR/Scripts/checks/audit_runner.py"\n',
            "checks/audit_runner.py": "from swift_source_index import swift_syntax_index\n",
            "syntax/swift_source_index.py": "x = 1\n",
        },
    )
    assert "checks/audit_runner.py" in closure
    assert "syntax/swift_source_index.py" in closure
    assert includes_input("Scripts/checks/code_quality.py", "audit")
    assert includes_input("Modules/AuthDomain/Sources/AuthSession.swift", "modules")


def _test_conditional_compilation() -> None:
    assert declared_condition_findings({"targets": []}, {"objects": {}}) == []
    custom_pkg = {
        ("targets"): [
            {
                ("name"): ("Demo"),
                ("settings"): [{("tool"): ("swift"), ("kind"): {("define"): {("_0"): ("X")}}}],
            }
        ]
    }
    assert declared_condition_findings(custom_pkg, {"objects": {}})

    recorded = {
        "modules": {
            "environment": "env1",
            "results": {"k1": {"condition": "DEBUG", "value": True}},
        }
    }
    kept = prepare_cache(recorded, "modules", "env1", {"DEBUG"})
    assert "k1" in kept["modules"]["results"]
    reset = prepare_cache(recorded, "modules", "env2", {"DEBUG"})
    assert reset["modules"]["results"] == {}

    plain = "let value = 42\n"
    assert active_swift_source(plain, "modules") == plain
    flagged = "#if DEBUG\nlet active = 1\n#else\nlet inactive = 2\n#endif\n"
    with patch("validation_compilation.compilation_condition", return_value=True):
        evaluated = active_swift_source(flagged, "modules")
        assert "let active = 1" in evaluated
        assert "let inactive = 2" not in evaluated


def _test_coverage_and_identities() -> None:
    cov = {
        "AuthDomain": {"coveredLines": 90, "executableLines": 100},
        "MapFeature": {"coveredLines": 70, "executableLines": 100},
    }
    assert percentages(cov) == {"AuthDomain": 90, "MapFeature": 70}
    assert regressions(cov, {"AuthDomain": 85, "MapFeature": 80}) == ["MapFeature: 70% < 80%"]

    assert input_identity_complete("12345678-1234-5678-9abc-123456789abc")
    assert input_identity_complete("git." + "a" * 40 + ".clean")
    assert not input_identity_complete("invalid")
    assert native_destinations_complete(
        [{"platform": "iOS Simulator", "deviceIdentifier": "SIM-1"}],
        "all",
        simulator=True,
    )
    assert resolve_capability_target("CourseFeature.CourseService", "fetchCourses") == (
        "network",
        None,
    )
    assert resolve_capability_target("CourseFeature.CourseService", "like") == (
        "community-writes",
        None,
    )
    assert owner_capability_routes("CourseFeature.CourseService") == {
        "network",
        "community-writes",
    }
    assert "BIT101-iOS.FeedbackSubmissionClient.submit" in manual_capabilities(
        "feedback-delivery", "delivery"
    )


def run_tests() -> None:
    _test_dependency_closure_and_inputs()
    _test_conditional_compilation()
    _test_coverage_and_identities()
