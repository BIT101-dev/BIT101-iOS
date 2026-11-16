"""In-memory unit tests for conditional compilation masking, coverage, and capability routing."""

from __future__ import annotations

from swift_scope_facts import normalized_test_id
from swift_source_index import active_swift_source
from validation_coverage import drifts, percentages
from validation_guide import (
    manual_capabilities,
    owner_capability_routes,
    resolve_capability_target,
)
from validation_inputs import manifest_targets


def _test_manifest_and_test_ids() -> None:
    package = {
        "targets": [
            {
                "name": "DemoDomain",
                "path": "Modules/DemoDomain/Sources",
                "type": "regular",
                "dependencies": [{"byName": ["StorageCore", None]}],
            }
        ]
    }
    parsed = manifest_targets(package)
    assert parsed["DemoDomain"]["dependencies"] == {"StorageCore"}
    assert normalized_test_id("BIT101-iOSTests/LoginTests/testSignIn()") == "LoginTests/testSignIn"


def _test_conditional_compilation() -> None:
    plain = "let value = 42\n"
    assert active_swift_source(plain, "modules") == plain
    flagged = "#if DEBUG\nlet active = 1\n#else\nlet inactive = 2\n#endif\n"
    debug_eval = active_swift_source(flagged, "modules")
    assert "let active = 1" in debug_eval
    assert "let inactive = 2" not in debug_eval
    release_eval = active_swift_source(flagged, "restore")
    assert "let active = 1" not in release_eval
    assert "let inactive = 2" in release_eval


def _test_coverage_and_capabilities() -> None:
    cov = {
        "AuthDomain": {"coveredLines": 90, "executableLines": 100},
        "MapFeature": {"coveredLines": 70, "executableLines": 100},
    }
    assert percentages(cov) == {"AuthDomain": 90, "MapFeature": 70}
    assert drifts(cov, {"AuthDomain": 85, "MapFeature": 80}) == ["MapFeature: 70% < 80%"]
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
    _test_manifest_and_test_ids()
    _test_conditional_compilation()
    _test_coverage_and_capabilities()
