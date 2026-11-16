#!/usr/bin/env python3
"""In-memory self-test runner for BIT101 static audit and workflow modules."""

from __future__ import annotations

from pathlib import Path
import sys
import traceback

sys.dont_write_bytecode = True

_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _dir = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _dir not in sys.path:
        sys.path.insert(0, _dir)

import test_architecture_quality
import test_syntax_style
import test_ui_network
import test_workflow_validation


def run_all_selftests() -> list[str]:
    suites = (
        ("syntax_style", test_syntax_style.run_tests),
        ("architecture_quality", test_architecture_quality.run_tests),
        ("ui_network", test_ui_network.run_tests),
        ("workflow_validation", test_workflow_validation.run_tests),
    )
    errors: list[str] = []
    for name, fn in suites:
        try:
            fn()
        except Exception as exc:
            frame = traceback.extract_tb(exc.__traceback__)[-1]
            errors.append(f"自测未通过 [{name}] {Path(frame.filename).name}:{frame.lineno}: {exc}")
    return errors


if __name__ == "__main__":
    findings = run_all_selftests()
    if findings:
        print("\n".join(findings), file=sys.stderr)
        raise SystemExit(1)
    print("[通过] 静态规则与工作流内存自测")
    raise SystemExit(0)
