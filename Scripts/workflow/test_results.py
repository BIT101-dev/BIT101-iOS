#!/usr/bin/env python3
"""Read test results, export failure summaries, and check module coverage floors."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

sys.dont_write_bytecode = True
_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _entry = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _entry not in sys.path:
        sys.path.insert(0, _entry)

from command_output import show_report_lines, ui_authorization_failure
from validation_coverage import drifts, guide_floors


def workflow_start(_arguments: list[str]) -> None:
    print(time.monotonic())


def workflow_elapsed(_arguments: list[str]) -> None:
    started = float(os.environ.get("BIT101_WORKFLOW_STARTED_AT", str(time.monotonic())))
    print(max(0, round(time.monotonic() - started)))


def simulator_plan(products: Path, scheme: str) -> Path:
    plans = [
        path for path in products.glob(f"{scheme}_*iphonesimulator*.xctestrun") if path.is_file()
    ]
    if not plans:
        raise ValueError("模拟器编译需要生成对应的运行配置。")
    return max(plans, key=lambda path: path.stat().st_mtime_ns)


def ui_test_plan(arguments: list[str]) -> None:
    products = Path(arguments[0])
    plans = list(products.glob("BIT101-iOS_*iphoneos*.xctestrun"))
    if not plans:
        raise SystemExit("UI 宿主编译产物需要包含 .xctestrun 运行配置。")
    print(max(plans, key=lambda path: path.stat().st_mtime))


def module_filter(arguments: list[str]) -> None:
    print("|".join(r"(?:^|\.)" + re.escape(value) + r"(?:/|\(|$)" for value in arguments))


def _collect_segment_lines(segments: list) -> tuple[set[int], set[int]]:
    exec_lines: set[int] = set()
    cov_lines: set[int] = set()
    for idx, seg in enumerate(segments[:-1]):
        line_start, _, count, has_count, *_ = (seg + [0, 0])[:5]
        if not has_count:
            continue
        for line_no in range(line_start, max(line_start + 1, segments[idx + 1][0])):
            exec_lines.add(line_no)
            if count > 0:
                cov_lines.add(line_no)
    return cov_lines, exec_lines


def _module_coverage(codecov_path: Path, root: Path) -> dict[str, dict[str, int]]:
    payload = json.loads(codecov_path.read_text(encoding="utf-8"))
    by_module: dict[str, list[set[int]]] = {}
    for entry in payload.get("data", []):
        for file_row in entry.get("files", []):
            filename = Path(file_row.get("filename", ""))
            if not filename.is_relative_to(root / "Modules"):
                continue
            rel = filename.relative_to(root).parts
            if len(rel) < 3 or rel[2] != "Sources":
                continue
            cov_lines, exec_lines = _collect_segment_lines(file_row.get("segments", []))
            pair = by_module.setdefault(rel[1], [set(), set()])
            pair[0].update(cov_lines)
            pair[1].update(exec_lines)
    return {
        mod: {"coveredLines": len(cov), "executableLines": len(exe)}
        for mod, (cov, exe) in sorted(by_module.items())
    }


def export_module_metrics(arguments: list[str]) -> None:
    codecov_str, metrics_str, root_str = arguments[:3]
    exit_code = int(arguments[3]) if len(arguments) > 3 else 0
    metrics_path = Path(metrics_str)
    root = Path(root_str)
    events_path = metrics_path.parent / "module-events.jsonl"
    passed = failed = 0
    if events_path.is_file():
        for raw in events_path.read_text(encoding="utf-8", errors="replace").splitlines():
            try:
                event = json.loads(raw)
            except json.JSONDecodeError:
                continue
            record = event.get("record", event)
            payload = record.get("payload", {})
            if record.get("kind") == "event" and payload.get("kind") == "testEnded":
                result_kind = payload.get("result")
                if result_kind == "passed":
                    passed += 1
                elif result_kind in {"failed", "cancelled"}:
                    failed += 1
    lines = [
        "# SwiftPM 模块测试汇总",
        f"通过：{passed}；失败：{failed}；退出码：{exit_code}",
    ]
    failures: list[str] = []
    if codecov_str and Path(codecov_str).is_file():
        coverage = _module_coverage(Path(codecov_str), root)
        lines.append("")
        lines.append("## 模块行覆盖率")
        for mod, counts in coverage.items():
            exe = counts["executableLines"]
            cov = counts["coveredLines"]
            pct = cov * 100 / exe if exe else 100.0
            lines.append(f"- {mod}: {pct:.1f}% ({cov}/{exe} lines)")
        failures = drifts(coverage, guide_floors("modules"))
    metrics_path.parent.mkdir(parents=True, exist_ok=True)
    metrics_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    if failures:
        raise SystemExit("模块覆盖率低于配置下限：" + "；".join(failures))


def _failure_text(failure: dict) -> str:
    return str(failure.get("failureText") or failure.get("message") or "未知测试失败")


def report_test_failures(arguments: list[str]) -> None:
    bundle = arguments[0]
    result = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        return
    summary = json.loads(result.stdout)
    failures = summary.get("testFailures", [])
    if not failures:
        return
    grouped: dict[str, list[str]] = {}
    for failure in failures:
        grouped.setdefault(_failure_text(failure), []).append(
            failure.get("testIdentifierString", "?")
        )

    def lines():
        for message, tests in grouped.items():
            if explanation := ui_authorization_failure(message):
                yield explanation
                continue
            yield f"{message.splitlines()[0][:240]} · {len(tests)} 个用例\n"
            for test in tests:
                yield f"  {test}\n"

    show_report_lines(lines(), Path(bundle), "测试失败摘要")


def _append_xccov_targets(raw_json: str, lines: list[str]) -> None:
    try:
        cov_data = json.loads(raw_json)
    except json.JSONDecodeError:
        return
    lines.append("")
    lines.append("## 逐目标行覆盖率")
    for target in cov_data.get("targets", []):
        frac = target.get("lineCoverage")
        exe = target.get("executableLines", 0)
        covered = target.get("coveredLines", 0)
        if isinstance(frac, (int, float)) and exe:
            pct = frac * 100 if frac <= 1 else frac
            lines.append(f"- {target.get('name', '?')}: {pct:.2f}% ({covered}/{exe} lines)")


def record_native_metrics(arguments: list[str]) -> None:
    result_bundle, report_path, mode, elapsed_seconds = arguments[:4]
    res = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", result_bundle],
        capture_output=True,
        text=True,
    )
    summary = json.loads(res.stdout) if res.returncode == 0 else {}
    headline = (
        f"结果：{summary.get('result', '?')}；总计 {summary.get('totalTestCount', '?')}；"
        f"通过 {summary.get('passedTests', 0)}；失败 {summary.get('failedTests', 0)}；"
        f"跳过 {summary.get('skippedTests', 0)}"
    )
    lines = [
        "# XCTest 测试汇总",
        f"测试分组：{mode}",
        headline,
        f"构建与运行耗时：{elapsed_seconds} 秒",
    ]
    cov = subprocess.run(
        ["xcrun", "xccov", "view", "--report", "--json", result_bundle],
        capture_output=True,
        text=True,
    )
    if cov.returncode == 0:
        _append_xccov_targets(cov.stdout, lines)
    Path(report_path).write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(headline)


def report_test_results(arguments: list[str]) -> None:
    bundle = Path(arguments[0])
    target = arguments[1] if len(arguments) > 1 else ""
    action = arguments[2] if len(arguments) > 2 else "report"
    metrics_path = bundle.parent / "test-metrics.txt"
    if action == "report" and not target and metrics_path.is_file():
        print(metrics_path.read_text(encoding="utf-8"), end="")
        return
    if not bundle.is_dir():
        raise SystemExit(f"结果包不存在：{bundle}")
    sub = "activities" if action == "activities" else "summary"
    cmd = ["xcrun", "xcresulttool", "get", "test-results", sub, "--path", str(bundle)]
    if action == "activities" and target:
        cmd.extend(["--test-id", target])
    subprocess.run(cmd, check=True)


if __name__ == "__main__":
    commands = {
        "report": report_test_results,
        "elapsed": workflow_elapsed,
        "start": workflow_start,
        "ui-plan": ui_test_plan,
        "failures": report_test_failures,
        "native-metrics": record_native_metrics,
        "module-metrics": export_module_metrics,
        "module-filter": module_filter,
    }
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        raise SystemExit(
            (
                "用法：test_results.py report|ui-plan|failures|native-metrics|module-metric"
                "s|module-filter ..."
            )
        )
    commands[sys.argv[1]](sys.argv[2:])
