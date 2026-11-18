#!/usr/bin/env python3
"""Run a command with complete disk logs and bounded terminal diagnostics."""

from collections import deque
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _entry = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _entry not in sys.path:
        sys.path.insert(0, _entry)

from workflow_processes import stop_process_tree

OUTPUT_LINE_LIMIT = 40
UI_AUTHORIZATION_TIMEOUT_SECONDS = 10


def ui_authorization_failure(line):
    if (
        "Timed out while enabling automation mode" in line
        or "Not authorized for performing UI testing" in line
    ):
        return "[测试未开始] 手机尚未完成 XCTest 自动化授权；请在手机上完成密码验证后重试。\n"
    if "failed to initialize for ui testing" in line.lower() and (
        "Canceled by user" in line or "认证已取消" in line
    ):
        return "[测试未开始] 手机返回 XCTest 认证已取消；请在手机上完成验证后重试。\n"
    if (
        "Run Destination Preflight: The destination is not ready." in line
        or "Run Destination Preflight: Waiting for the destination to become ready." in line
    ):
        return (
            "[设备断开] 测试或构建期间设备连接中断，已终止当前任务；请重新连接并解锁设备后重试。\n"
        )
    return None


class UIAuthorizationWait:
    def __init__(self, process, enabled, notify):
        self.process, self.enabled, self.notify = process, enabled, notify
        self.timer = None
        self.completed = False
        self.expired = False

    def observe(self, line):
        if not self.enabled or self.completed:
            return
        if re.search(r"Test (?:Suite|Case) .+ started", line) or "Failed to initialize" in line:
            self.cancel()
        elif "UITests-Runner[" in line and "Running tests..." in line and self.timer is None:
            self.timer = threading.Timer(UI_AUTHORIZATION_TIMEOUT_SECONDS, self.expire)
            self.timer.daemon = True
            self.timer.start()

    def expire(self):
        if self.completed:
            return
        self.completed = self.expired = True
        self.notify(
            "[授权启动超时] UI 测试程序启动后 10 秒仍未开始用例，已结束本次测试。"
            "请在手机上完成 XCTest 密码验证，保持解锁后重试。\n"
        )
        stop_process_tree(self.process.pid)

    def cancel(self):
        self.completed = True
        if self.timer:
            self.timer.cancel()
            self.timer.join()


def character_limit() -> int:
    return OUTPUT_LINE_LIMIT * shutil.get_terminal_size().columns


def bounded_text(value: str, limit: int) -> tuple[str, bool]:
    if len(value) <= limit:
        return value, False
    head = (limit - 1) // 2
    tail = limit - head - 1
    return value[:head] + "…" + (value[-tail:] if tail else ""), True


class BoundedLines:
    """Keep the initial diagnostics and the latest causes within one display budget."""

    def __init__(self, limit: int):
        self.head = []
        self.tail = deque(maxlen=limit - limit // 2)
        self.head_limit = limit // 2
        self.character_limit = character_limit()
        self.truncated = False

    def add(self, line: str) -> bool:
        line, truncated = bounded_text(line, self.character_limit)
        self.truncated |= truncated
        if line in self.head or line in self.tail:
            return False
        if len(self.head) < self.head_limit:
            self.head.append(line)
        else:
            self.tail.append(line)
        return True

    def lines(self) -> list[str]:
        return [*self.head, *self.tail]


def useful_line(line):
    if not line.strip():
        return False
    if "Retrying failed scroll-to-visible with containing cell" in line:
        return False
    if (
        line.startswith("[")
        and line[1:2].isdigit()
        and re.search(r"error:|warning:|fatal:|failed", line, re.IGNORECASE)
    ):
        return True
    if re.match(r"^\s*t =\s*(?:[\d.]+s|nans)\s", line) and not re.search(
        r"error:|failed", line, re.IGNORECASE
    ):
        return False
    if line.startswith(
        (
            "UI control inventory: ",
            "UI query metrics: ",
            "UI input replace: ",
            "UI scene preparation: ",
            "UI automation App process: ",
            "UI persistence App restart: ",
        )
    ):
        return False
    if line.startswith(("Test case ", "Test Case ")) and re.search(r"\bpassed(?: on | \(|$)", line):
        return False
    if line.startswith(("◇ ", "\u2714 ")):
        return False
    if (
        line.startswith(("Test case ", "Test suite ", "Test Case ", "Test Suite "))
        and "failed" not in line.lower()
    ):
        return False
    if line.rstrip().endswith(" seconds)") and "failed" not in line.lower():
        return False
    if line.startswith(
        (
            "note: Removed stale file ",
            "Failed frontend command:",
            "[Pre-planning",
            "[Computing dependencies]",
            "[Using on-disk description]",
            "[Planning deferred tasks]",
            "[Starting]",
        )
    ):
        return False
    if line.startswith("[") and line[1:2].isdigit():
        return False
    if "Executed 0 tests, with 0 failures" in line or "IDETestOperationsObserverDebug:" in line:
        return False
    if "IDELaunchParametersSnapshot:" in line and (
        "debugger version lookup failed" in line or "no debugger version" in line
    ):
        return False
    return "swift-frontend -frontend" not in line and not line.lstrip().startswith(
        "builtin-SwiftDriver -- "
    )


class FailureSummary:
    def __init__(self, limit=OUTPUT_LINE_LIMIT):
        self.errors, self.details = BoundedLines(limit), BoundedLines(limit)
        self.limit, self.count = limit, 0

    def add(self, line):
        if not useful_line(line):
            return
        self.count += 1
        self.details.add(line)
        if "error:" in line.lower() or line.lstrip().startswith("✘") or "failed" in line.lower():
            self.errors.add(line)

    def lines(self):
        return list(dict.fromkeys([*self.errors.lines(), *self.details.lines()]))[: self.limit]

    @property
    def truncated(self):
        return self.errors.truncated or self.details.truncated


def show_report_lines(lines, path: Path, label: str) -> None:
    """Show report excerpts within the shared terminal budget and retain its path."""
    first, last = [], deque(maxlen=OUTPUT_LINE_LIMIT - OUTPUT_LINE_LIMIT // 2)
    count = 0
    limit, truncated = character_limit(), False
    for line in lines:
        count += 1
        line, clipped = bounded_text(line, limit)
        truncated |= clipped
        if len(first) < OUTPUT_LINE_LIMIT // 2:
            first.append(line)
        else:
            last.append(line)
    shown = [*first, *last]
    rendered, clipped = bounded_text("".join(shown), limit)
    sys.stdout.write(rendered)
    if rendered and not rendered.endswith("\n"):
        print()
    if count > OUTPUT_LINE_LIMIT or truncated or clipped:
        print(f"[输出] {label} 共 {count} 行 · {path}")


def show_report(path: Path, label: str) -> None:
    with path.open() as report:
        show_report_lines(report, path, label)


def drill_progress(path: Path, offset: int, *, complete: bool = False) -> tuple[list[str], int]:
    markers = []
    with path.open("rb") as log:
        log.seek(offset)
        while line := log.readline():
            if not complete and not line.endswith(b"\n"):
                break
            offset = log.tell()
            match = re.search(
                (
                    "NETWORK_DRILL_(?:START|SMS_REQUIRED|PASS|FAIL|AUTH_BLOCKED|SUMMARY|REPORT_WRI"
                    "TE_FAIL|REQUEST_FAIL)\\b.*"
                ),
                line.decode("utf-8", errors="replace"),
            )
            if match:
                markers.append(match[0].rstrip("\r"))
    return markers, offset


def show_log(path: Path, failed: bool) -> None:
    summary = FailureSummary()
    ordinary, count = BoundedLines(OUTPUT_LINE_LIMIT), 0
    with path.open() as log:
        for line in log:
            count += 1
            if failed:
                summary.add(line)
            else:
                ordinary.add(line)
    selected = summary if failed else ordinary
    rendered, clipped = bounded_text("".join(selected.lines()), character_limit())
    sys.stdout.write(rendered)
    if rendered and not rendered.endswith("\n"):
        print()
    if count > OUTPUT_LINE_LIMIT or selected.truncated or clipped:
        print(f"[输出] {path.stem} 共 {count} 行 · {path}")


def temporary_result_bundle(line: str) -> Path | None:
    match = re.search(r"Writing error result bundle to (.+\.xcresult)\s*$", line)
    if not match:
        return None
    path = Path(match[1])
    temp_dir = Path(tempfile.gettempdir()).resolve()
    if path.parent.resolve() == temp_dir and path.name.startswith("ResultBundle_"):
        return path
    return None


class CommandStreamCollector:
    def __init__(self, display_limit: int, diagnostics: BoundedLines, failures: FailureSummary):
        self.display_limit = display_limit
        self.diagnostics = diagnostics
        self.failures = failures
        self.diagnostic_count = 0
        self.streamed = set()
        self.streamed_characters = 0
        self.summary_count = 0
        self.summary_tests = 0
        self.summary = ""
        self.dependency_warning_count = 0
        self.cache_warning_count = 0
        self.dependency_example = ""
        self.temporary_results = set()
        self.authorization_failure = None

    def process_line(self, line: str, build_command: bool, report) -> None:
        report.write(line)
        if build_command and (bundle := temporary_result_bundle(line)):
            self.temporary_results.add(bundle)
            return
        if not line.strip():
            return
        if build_command and (message := ui_authorization_failure(line)):
            self.authorization_failure = message
            self.handle_diagnostic(message)
            return
        if build_command and re.search(
            r"Unlock .+ to Continue|cannot launch .+ because the device is locked", line
        ):
            self.handle_diagnostic("[设备] 设备已找到，正在等待解锁；解锁后自动继续测试。\n")
            return
        self.failures.add(line)
        if (
            "error:" in line
            or "warning:" in line
            or useful_line(line)
            and (line.lstrip().startswith("✘") or "failed" in line.lower())
        ):
            report.flush()
            if self.handle_diagnostic(line):
                return
        if "Test run with" in line:
            self.summary, clipped = bounded_text(line.strip(), self.diagnostics.character_limit)
            self.diagnostics.truncated |= clipped
            self.summary_count += 1
            self.summary_tests += int(re.search(r"Test run with (\d+) tests?", line)[1])

    def handle_diagnostic(self, line: str) -> bool:
        if dependency := re.match(
            (
                "warning: '(.+)' is missing a dependency on '(.+)' because dependency "
                "scan of Swift module"
            ),
            line,
        ):
            self.dependency_warning_count += 1
            if not self.dependency_example:
                self.dependency_example = f"{dependency[1]} → {dependency[2]}"
            return True
        if re.match(
            (
                "warning: (?:failed to load CAS object: unknown object|.*llvmcas://.*:"
                " No such file or directory)"
            ),
            line,
        ):
            self.cache_warning_count += 1
            return True
        if self.diagnostics.add(line):
            self.diagnostic_count += 1
            if (
                len(self.streamed) < self.display_limit // 2
                and self.streamed_characters + len(line) <= self.diagnostics.character_limit // 2
            ):
                print(line, end="", flush=True)
                self.streamed.add(line)
                self.streamed_characters += len(line)
        return False


def run_command(arguments: list[str]) -> int:
    signal.signal(signal.SIGINT, lambda *_: sys.exit(130))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    report_path = Path(arguments[0])
    label = arguments[1]
    started = time.monotonic()
    build_command = any(Path(argument).name == "xcodebuild" for argument in arguments[2:])
    report_path.parent.mkdir(parents=True, exist_ok=True)
    process = subprocess.Popen(
        arguments[2:], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    display_limit = OUTPUT_LINE_LIMIT
    diagnostics = BoundedLines(display_limit)
    failures = FailureSummary(display_limit)
    collector = CommandStreamCollector(display_limit, diagnostics, failures)
    startup = UIAuthorizationWait(
        process,
        build_command
        and "test-without-building" in arguments
        and any("BIT101-iOSUITests" in value for value in arguments),
        collector.handle_diagnostic,
    )
    try:
        with report_path.open("w", encoding="utf-8", buffering=1) as report:
            for line in process.stdout:
                startup.observe(line)
                collector.process_line(line, build_command, report)
                if (
                    collector.authorization_failure
                    and "[设备断开]" in collector.authorization_failure
                ):
                    stop_process_tree(process.pid)
                    break
            if startup.expired:
                report.write("UI 自动化授权启动超时；测试用例尚未开始。\n")
        exit_code = process.wait()
    except BaseException:
        stop_process_tree(process.pid)
        process.wait()
        raise
    finally:
        startup.cancel()
    if startup.expired:
        exit_code = 124
    temporary_results = collector.temporary_results
    dependency_warning_count = collector.dependency_warning_count
    dependency_example = collector.dependency_example
    cache_warning_count = collector.cache_warning_count
    diagnostic_count = collector.diagnostic_count
    streamed = collector.streamed
    streamed_characters = collector.streamed_characters
    summary_count = collector.summary_count
    summary = collector.summary
    summary_tests = collector.summary_tests
    for path in temporary_results:
        if exit_code and path.is_dir():
            destination = Path(os.environ["BIT101_COMMAND_DIAGNOSTICS"]) / "test-results.xcresult"
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.rmtree(destination, ignore_errors=True)
            shutil.move(str(path), str(destination))
            print(f"[诊断] 构建失败结果包 · {destination}")
        else:
            shutil.rmtree(path, ignore_errors=True)
    if dependency_warning_count and not exit_code:
        diagnostics.add(
            f"[依赖扫描] {dependency_warning_count} 条提示 · {dependency_example} · 完整日志：{report_path}\n"
        )
        diagnostic_count += 1
    if cache_warning_count and not exit_code:
        diagnostics.add(
            f"[编译缓存] {cache_warning_count} 条已回收条目提示 · 完整日志：{report_path}\n"
        )
        diagnostic_count += 1
    output = failures.lines() if exit_code else diagnostics.lines()
    output_count = failures.count if exit_code else diagnostic_count
    if exit_code and (collector.authorization_failure or startup.expired):
        output, output_count = [], 0
        print(f"[日志] {report_path}")
    pending_lines = [line for line in output if line not in streamed][
        : display_limit - len(streamed)
    ]
    rendered, clipped = bounded_text(
        "".join(pending_lines), diagnostics.character_limit - streamed_characters
    )
    sys.stdout.write(rendered)
    if rendered and not rendered.endswith("\n"):
        print()
    if (
        output_count > display_limit
        or clipped
        or (failures if exit_code else diagnostics).truncated
    ):
        print(f"[输出] {label} 共 {output_count} 行诊断 · {report_path}")
    if not exit_code and summary_count:
        if summary_count == 1:
            print(summary)
        else:
            print(f"Swift Testing：{summary_tests} 项通过 · {summary_count} 个测试进程")
    state = "失败" if exit_code else "完成"
    print(f"[{state}] {label} · {time.monotonic() - started:.1f} 秒")
    return exit_code if exit_code >= 0 else 128 - exit_code


if __name__ == "__main__":
    if sys.argv[1:2] == ["show-report"]:
        show_report(Path(sys.argv[2]), sys.argv[3])
    elif sys.argv[1:2] == ["show-log"]:
        show_log(Path(sys.argv[2]), sys.argv[3] == "true")
    elif sys.argv[1:2] == ["drill-progress"]:
        markers, offset = drill_progress(
            Path(sys.argv[2]), int(sys.argv[3]), complete=sys.argv[4:5] == ["true"]
        )
        for marker in markers:
            print(marker)
        print(f"NETWORK_DRILL_OFFSET {offset}")
    else:
        raise SystemExit(run_command(sys.argv[1:]))
