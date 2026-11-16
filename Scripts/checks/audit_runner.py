#!/usr/bin/env python3
"""Unified in-memory static audit coordinator for pre-commit and full repository checks."""

from __future__ import annotations

import argparse
from concurrent.futures import ProcessPoolExecutor
import contextlib
import io
import multiprocessing
import os
from pathlib import Path
import sys
import time

sys.dont_write_bytecode = True

_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _dir = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _dir not in sys.path:
        sys.path.insert(0, _dir)

from code_quality import (
    REPORT_PATH as QUALITY_REPORT_PATH,
    ROOT,
    audit_wiring_findings,
    automatic_school_fetch_findings,
    explanatory_text_report,
    relative,
    repository_script_paths,
    script_findings,
    source_findings,
    swift_files,
)
from code_style import length_findings, staged_style_findings, style_findings, working_contents
from command_output import show_report_lines
from docs_versions import check_versions, doc_findings
import module_architecture
from script_syntax import python_syntax_findings, shell_syntax_findings
from swift_source_index import swift_syntax_index
from swift_type_index import SwiftTypeIndex
import ui_consistency
from validation_artifacts import static_audit_lock
from validation_test_areas import inventory_findings, test_inventory

_SHARED_STATE: dict = {}


def run_staged() -> int:
    errors: list[str] = []
    errors.extend(shell_syntax_findings(ROOT, staged=True))
    errors.extend(python_syntax_findings(ROOT, staged=True, changed_only=True))
    errors.extend(staged_style_findings(ROOT))
    errors.extend(doc_findings(staged=True, changed_only=True, root=ROOT))
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    return 0


def run_code_quality(shared_syntax: dict[str, dict], shared_types: SwiftTypeIndex) -> int:
    errors: list[str] = []
    source_errors, review = source_findings(shared_syntax, shared_types=shared_types)
    large_scripts = [
        relative(path)
        for path in repository_script_paths(ROOT, {".sh", ".py", ".swift"})
        if len(path.read_text(encoding="utf-8").splitlines()) > 800
    ]
    if large_scripts:
        review.append("大型脚本候选：" + ", ".join(large_scripts))
    errors.extend(source_errors)
    errors.extend(script_findings())
    errors.extend(inventory_findings({test.split("/", 1)[0] for test in test_inventory("all")}))
    if shared_syntax:
        errors.extend(automatic_school_fetch_findings(shared_syntax, shared_types=shared_types))
    errors.extend(audit_wiring_findings())
    explanatory_text_report(shared_syntax=shared_syntax)

    report_lines = [
        "# 逐份源码质量审查",
        "",
        f"扫描 Swift 文件：{len(swift_files())} 个",
        "",
        "## 需要修复",
        *(errors or ["无"]),
        "",
        "## 人工审查候选",
        *(review or ["无"]),
        "",
    ]
    QUALITY_REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    QUALITY_REPORT_PATH.write_text("\n".join(report_lines), encoding="utf-8")
    show_report_lines((line + "\n" for line in errors), QUALITY_REPORT_PATH, "代码质量检查")
    return 1 if errors else 0


def _fork_worker(kind: str) -> tuple[int, float, str, str]:
    t0 = time.monotonic()
    out, err = io.StringIO(), io.StringIO()
    rc = 0
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        if kind == "style":
            contents = working_contents(ROOT)
            errs = length_findings(contents) + style_findings(
                contents, shared_syntax=_SHARED_STATE["syntax"]
            )
            if errs:
                print("\n".join(errs), file=sys.stderr)
                rc = 1
        elif kind == "quality":
            rc = run_code_quality(_SHARED_STATE["syntax"], _SHARED_STATE["types"])
        elif kind == "ui":
            rc = ui_consistency.main(
                shared_syntax=_SHARED_STATE["syntax"], shared_types=_SHARED_STATE["types"]
            )
        elif kind == "selftests":
            from selftests.run_selftests import run_all_selftests

            errs = run_all_selftests()
            if errs:
                print("\n".join(errs), file=sys.stderr)
                rc = 1
    return rc, time.monotonic() - t0, out.getvalue(), err.getvalue()


def _flush_captured(out: str, err: str) -> None:
    if out:
        sys.stdout.write(out)
    if err:
        sys.stderr.write(err)


def _emit_step(label: str, started: float, errors: list[str], failed: list[str]) -> None:
    elapsed = time.monotonic() - started
    if errors:
        for item in errors:
            print(item, file=sys.stderr)
        print(f"[失败] {label} ({elapsed:.1f}s)", file=sys.stderr, flush=True)
        failed.append(label)
    else:
        print(f"[通过] {label} ({elapsed:.1f}s)", flush=True)


def run_groups(
    groups: list[str],
    *,
    self_test: bool = False,
    compare_git_ref: str = "",
    release_tag: str = "",
    check_app_store: bool = False,
) -> int:
    expanded = (
        ["shell-parse", "python-parse", "docs", "versions", "module-boundary", "checkers"]
        if groups == ["all-python"] or not groups
        else groups
    )
    failed: list[str] = []

    if "shell-parse" in expanded:
        t0 = time.monotonic()
        _emit_step("shell-parse", t0, shell_syntax_findings(ROOT), failed)

    if "python-parse" in expanded:
        t0 = time.monotonic()
        _emit_step("python-parse", t0, python_syntax_findings(ROOT), failed)

    if "docs" in expanded:
        t0 = time.monotonic()
        _emit_step("docs", t0, doc_findings(root=ROOT), failed)

    if "versions" in expanded:
        t0 = time.monotonic()
        _emit_step(
            "versions",
            t0,
            check_versions(
                compare_git_ref=compare_git_ref,
                release_tag=release_tag,
                check_app_store=check_app_store,
                quiet=True,
            ),
            failed,
        )

    needs_swift = bool({"module-boundary", "style", "checkers"} & set(expanded))
    if not needs_swift:
        if self_test and not failed:
            from selftests.run_selftests import run_all_selftests

            t0 = time.monotonic()
            _emit_step("selftests", t0, run_all_selftests(), failed)
        return 1 if failed else 0

    idx_start = time.monotonic()
    shared_syntax = swift_syntax_index(swift_files())
    shared_types = SwiftTypeIndex(shared_syntax)
    idx_elapsed = time.monotonic() - idx_start

    _SHARED_STATE["syntax"] = shared_syntax
    _SHARED_STATE["types"] = shared_types
    worker_count = 2 if os.getenv("BIT101_AUDIT_BACKGROUND") == "1" else 4
    run_checkers = "checkers" in expanded
    run_style = "style" in expanded or run_checkers
    try:
        with ProcessPoolExecutor(
            max_workers=worker_count, mp_context=multiprocessing.get_context("fork")
        ) as pool:
            style_fut = pool.submit(_fork_worker, "style") if run_style else None
            q_fut = pool.submit(_fork_worker, "quality") if run_checkers else None
            u_fut = pool.submit(_fork_worker, "ui") if run_checkers else None
            st_fut = pool.submit(_fork_worker, "selftests") if self_test else None

            if "module-boundary" in expanded:
                t0 = time.monotonic()
                mb_rc = module_architecture.main(shared_syntax=shared_syntax)
                mb_elapsed = time.monotonic() - t0
                if mb_rc != 0:
                    print(
                        f"[失败] module-boundary ({mb_elapsed:.1f}s)", file=sys.stderr, flush=True
                    )
                    failed.append("module-boundary")
                else:
                    print(f"[通过] module-boundary ({mb_elapsed:.1f}s)", flush=True)

            s_rc, s_elapsed, s_out, s_err = style_fut.result() if style_fut else (0, 0.0, "", "")
            q_rc, q_elapsed, q_out, q_err = q_fut.result() if q_fut else (0, 0.0, "", "")
            u_rc, u_elapsed, u_out, u_err = u_fut.result() if u_fut else (0, 0.0, "", "")
            st_rc, st_elapsed, st_out, st_err = st_fut.result() if st_fut else (0, 0.0, "", "")
    finally:
        _SHARED_STATE.clear()

    _flush_captured(s_out, s_err)
    if s_rc:
        failed.append("style")
    elif "style" in expanded and not run_checkers:
        print(f"[通过] style ({s_elapsed:.1f}s)", flush=True)

    if run_checkers:
        _flush_captured(q_out, q_err)
        _flush_captured(u_out, u_err)
        if self_test:
            _flush_captured(st_out, st_err)
        if q_rc or u_rc or st_rc or s_rc:
            print("[失败] checkers", file=sys.stderr, flush=True)
            failed.append("checkers")
        else:
            summary = (
                f"[通过] 索引 {idx_elapsed:.1f}s · 风格 {s_elapsed:.1f}s"
                f" · 代码 {q_elapsed:.1f}s · UI {u_elapsed:.1f}s"
            )
            if self_test:
                summary += f" · 自测 {st_elapsed:.1f}s"
            print(summary, flush=True)
    elif self_test:
        _flush_captured(st_out, st_err)
        if st_rc:
            failed.append("selftests")
        else:
            print(f"[通过] selftests ({st_elapsed:.1f}s)", flush=True)

    return 1 if failed else 0


def main(argv: list[str] | None = None) -> int:
    if not __debug__:
        raise RuntimeError("验证需要 Python 默认优化级别；请使用 python3 -E 执行入口。")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--staged", action="store_true", help="run fast pre-commit checks on index")
    parser.add_argument("--self-test", action="store_true", help="run checker unit tests")
    parser.add_argument("--compare-git-ref", default="", help="compare version against git ref")
    parser.add_argument("--release-tag", default="", help="verify release tag matches version")
    parser.add_argument("--check-app-store", action="store_true", help="check App Store version")
    parser.add_argument("groups", nargs="*", help="audit groups to run")
    args = parser.parse_args(argv)

    if args.staged:
        return run_staged()

    with static_audit_lock(ROOT):
        return run_groups(
            args.groups,
            self_test=args.self_test,
            compare_git_ref=args.compare_git_ref,
            release_tag=args.release_tag,
            check_app_store=args.check_app_store,
        )


if __name__ == "__main__":
    raise SystemExit(main())
