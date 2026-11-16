#!/usr/bin/env python3
"""Validate normal App readiness, startup diagnostics and network community config."""

import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import time
from urllib.parse import unquote, urlsplit
import uuid

sys.dont_write_bytecode = True
_SCRIPTS = Path(__file__).resolve().parents[1]
for _sub in ("", "syntax", "checks", "workflow", "selftests"):
    _entry = str(_SCRIPTS / _sub if _sub else _SCRIPTS)
    if _entry not in sys.path:
        sys.path.insert(0, _entry)

from validation_environment import input_identity_complete
from validation_provenance import sampling_evidence_current

ROOT = _SCRIPTS.parent
PROOF = ROOT / "build/DeviceInstall/restore-readiness.json"
PROCESS = ROOT / "build/DeviceInstall/restore-process.json"


def simulator_startup_diagnostics(device: str, process: int) -> None:
    subprocess.run(
        [
            "xcrun",
            "simctl",
            "spawn",
            device,
            "log",
            "show",
            "--style",
            "compact",
            "--info",
            "--last",
            "2m",
            "--predicate",
            (
                'subsystem == "BIT101" AND (category == "RestoreReadiness" OR category == "LoginKe'
                'ychain" OR category == "PersistentBackup")'
            ),
        ],
        check=False,
        stdout=sys.stderr,
        stderr=sys.stderr,
    )
    reports = Path.home() / "Library/Logs/DiagnosticReports"
    for report in reports.glob("BIT101-iOS-*.ips"):
        try:
            payload = json.loads(report.read_text().partition("\n")[2])
            if not isinstance(payload, dict) or payload.get("pid") != process:
                continue
            print(
                f"启动崩溃：{report} · {json.dumps(payload.get('exception'), ensure_ascii=False)}",
                file=sys.stderr,
            )
            thread = payload.get("threads", [])[payload.get("faultingThread", 0)]
            for frame in thread.get("frames", []):
                print("  " + str(frame.get("symbol") or frame.get("imageOffset")), file=sys.stderr)
            break
        except (OSError, ValueError, TypeError, IndexError):
            continue


def mac_app_pids(app: Path | None = None) -> list[int]:
    expected = str(app / "Contents/MacOS/BIT101-iOS") if app else None
    processes = subprocess.check_output(
        ["/bin/ps", "-ww", "-u", str(os.getuid()), "-o", "pid=,comm="], text=True
    )
    result = []
    for line in processes.splitlines():
        pid, _, executable = line.lstrip().partition(" ")
        executable = executable.strip()
        if expected is not None:
            matches = executable == expected
        else:
            matches = False
            if Path(executable).is_absolute() and executable.endswith(
                ".app/Contents/MacOS/BIT101-iOS"
            ):
                info = Path(executable).parents[1] / "Info.plist"
                try:
                    identifier = plistlib.loads(info.read_bytes()).get("CFBundleIdentifier")
                    matches = identifier == "BIT101-dev.BIT101-iOS"
                except (OSError, ValueError):
                    pass
        if matches:
            result.append(int(pid))
    return result


def mac_app_session(action: str, installed: str, restore: str = "0") -> None:
    app = Path(installed)
    was_open = bool(mac_app_pids(app)) if action == "mac-pause" else restore == "1"
    for pid in mac_app_pids():
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 5
    while mac_app_pids():
        if time.monotonic() >= deadline:
            raise RuntimeError("101 仍在退出，请稍后重试。")
        time.sleep(0.1)
    if action == "mac-pause":
        print(int(was_open))
    elif was_open:
        subprocess.run(["open", "-n", str(app)], check=True)


def invalidate() -> None:
    from validation_provenance import REPORT, report_lock, write_report

    with report_lock():
        if not REPORT.is_file():
            return
        report = json.loads(REPORT.read_text())
        report.get("groups", {}).pop("restore", None)
        for key in ("mergeCommit", "releaseCommit"):
            report.pop(key, None)
        write_report(report)


def valid_identity(proof: dict) -> bool:
    try:
        return str(uuid.UUID(proof["runID"])).lower() == proof[
            "runID"
        ].lower() and input_identity_complete(proof["inputDigest"])
    except (ValueError, TypeError, KeyError, AttributeError):
        return False


def complete(proof: dict) -> bool:
    return (
        proof.get("kind") == "restore"
        and proof.get("initialized") is True
        and proof.get("sessionRecovered") is True
        and proof.get("active") is True
        and proof.get("processAlive") is True
        and type(proof.get("processIdentifier")) is int
        and proof["processIdentifier"] > 0
        and valid_identity(proof)
        and sampling_evidence_current(proof)
    )


def matches_app(proof: dict, info: dict, run_id: str, digest: str) -> bool:
    return (
        proof.get("schemaVersion") == 1
        and proof.get("runID") == run_id
        and proof.get("inputDigest") == digest == info.get("BIT101RestoreInputDigest")
        and all(
            proof.get(key) == info.get(field)
            for key, field in [
                ("bundleIdentifier", "CFBundleIdentifier"),
                ("version", "CFBundleShortVersionString"),
                ("build", "CFBundleVersion"),
            ]
        )
    )


def executable_path(value) -> str | None:
    if not isinstance(value, str) or not value:
        return None
    parsed = urlsplit(value)
    if parsed.scheme and (parsed.scheme != "file" or parsed.netloc not in {"", "localhost"}):
        return None
    path = unquote(parsed.path)
    if not path.startswith("/"):
        return None
    if path.startswith("/var/"):
        path = "/private" + path
    return path


def owned_process_alive(proof: dict, processes: list[dict]) -> bool:
    expected = executable_path(proof.get("executablePath"))
    return expected is not None and any(
        row.get("processIdentifier") == proof.get("processIdentifier")
        and executable_path(row.get("executable")) == expected
        for row in processes
    )


def summary(run_id: str, digest: str) -> dict:
    proof = json.loads(PROOF.read_text())
    processes = json.loads(PROCESS.read_text())["result"]["runningProcesses"]
    info_path = (
        ROOT / "build/DeviceInstall/Build/Products/Release-iphoneos/BIT101-iOS.app/Info.plist"
    )
    info = plistlib.loads(info_path.read_bytes())
    proof = dict(
        proof,
        kind="restore",
        startedAt=proof.get("readyAt"),
        finishedAt=proof.get("readyAt"),
        processAlive=owned_process_alive(proof, processes),
    )
    proof["identityMatches"] = matches_app(proof, info, run_id, digest)
    proof["passed"] = complete(proof) and proof["identityMatches"]
    return proof


def readiness_diagnostic(proof: dict) -> None:
    state = dict(
        App身份=proof.get("identityMatches"),
        就绪身份=valid_identity(proof),
        初始化=proof.get("initialized"),
        会话恢复=proof.get("sessionRecovered"),
        活跃=proof.get("active"),
        进程存活=proof.get("processAlive"),
        进程编号=proof.get("processIdentifier"),
        采样有效=sampling_evidence_current(proof),
    )
    print("App 就绪状态：" + json.dumps(state, ensure_ascii=False), file=sys.stderr)


def mac_ready(
    app: Path, proof_path: Path, run_id: str, digest: str, *, diagnose: bool = False
) -> bool:
    proof = json.loads(proof_path.read_text())
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    process = subprocess.run(
        ["/bin/ps", "-p", str(proof["processIdentifier"]), "-o", "comm="],
        capture_output=True,
        text=True,
        check=False,
    )
    proof = dict(
        proof,
        kind="restore",
        startedAt=proof.get("readyAt"),
        finishedAt=proof.get("readyAt"),
        processAlive=process.returncode == 0
        and process.stdout.strip() == str(app / "Contents/MacOS/BIT101-iOS"),
    )
    proof["identityMatches"] = matches_app(proof, info, run_id, digest)
    passed = complete(proof) and proof["identityMatches"]
    if diagnose and not passed:
        readiness_diagnostic(proof)
    return passed


def verify_simulator() -> int:
    environment = dict(os.environ, BIT101_VALIDATION_RESULT_BATCH_HELD="1")
    started = float(environment.get("BIT101_WORKFLOW_STARTED_AT", time.monotonic()))

    def run(*arguments, extra_env=None):
        run_env = dict(environment, **(extra_env or {}))
        return subprocess.run(arguments, cwd=ROOT, env=run_env).returncode

    status = run("Scripts/run-static-audit.sh", "prepare")
    audit = None
    completed = []
    try:
        if status == 0:
            status = run("Scripts/run-extended-tests.sh", "simulator", "prepare")
        if status == 0:
            audit = subprocess.Popen(
                ["Scripts/run-static-audit.sh"],
                cwd=ROOT,
                env=dict(
                    environment, BIT101_AUDIT_BACKGROUND="1", BIT101_AUDIT_ARTIFACTS_PREPARED="1"
                ),
            )
            status = run("Scripts/run-extended-tests.sh", "modules")
        for operation, group in [("app", "all"), ("ui", "ui")]:
            if status:
                break
            status = run(
                "python3",
                "-B",
                "Scripts/workflow/validation_performance.py",
                "begin-batch",
                "append" if completed else "first",
            )
            if status:
                break
            extra_env = {"BIT101_REUSE_UI_HOST": "1"} if operation == "ui" and completed else None
            status = run(
                "Scripts/run-extended-tests.sh", "simulator", operation, extra_env=extra_env
            )
            completed.append(group)
            retained = run(
                "python3",
                "-B",
                "Scripts/workflow/validation_performance.py",
                "retain-batch",
                *completed,
            )
            status = status or retained
    finally:
        if audit is not None:
            audited = audit.wait()
            status = status or audited
        print(
            f"[完整验证总耗时] {time.monotonic() - started:.1f} 秒（含等待、编译、测试及汇总）",
            flush=True,
        )
    return status


def account_identifier(value) -> int:
    text = str(value)
    if (
        len(text) > 19
        or not text.isascii()
        or not text.isdecimal()
        or not 0 < int(text) <= 2**63 - 1
    ):
        raise ValueError(
            "社区验收需要有效账号，请执行 prepare 或设置 BIT101_COMMUNITY_SMOKE_ACCOUNT。"
        )
    return int(text)


def smoke_fixtures(value) -> dict:
    if not isinstance(value, dict) or not all(
        type(value.get(key)) is int and 0 < value[key] <= 2**63 - 1
        for key in ("posterID", "courseID", "paperID")
    ):
        raise ValueError("社区维护对象需要有效的 posterID、courseID 和 paperID。")
    number = value.get("courseNumber")
    if not isinstance(number, str) or not number or number != number.strip():
        raise ValueError("社区维护对象需要有效的 courseNumber。")
    return value


def smoke_configuration(account, objects, target=None) -> dict:
    account = account_identifier(account)
    target = account_identifier(target) if target not in (None, "") else None
    if target == account:
        raise ValueError("关注验收需要当前账号以外的已关注用户。")
    return {
        "schemaVersion": 1,
        "accountID": account,
        "fixtures": smoke_fixtures(objects),
        "followTarget": target,
    }


def smoke_load(
    path: Path, explicit_account: str = "", explicit_fixtures: str = "", explicit_target: str = ""
) -> dict:
    stored = None
    if not explicit_account or not explicit_fixtures:
        try:
            stored = json.loads(path.read_text())
        except FileNotFoundError:
            raise ValueError(
                "社区验收配置待准备，请执行 Scripts/release-network-smoke.sh prepare。"
            ) from None
        if not isinstance(stored, dict) or stored.get("schemaVersion") != 1:
            raise ValueError("社区验收配置需要重新执行 prepare。")
        if (
            explicit_account
            and not explicit_fixtures
            and account_identifier(explicit_account) != stored.get("accountID")
        ):
            raise ValueError(
                "当前指定账号与已准备配置发生变化，请重新执行 prepare 或提供该账号的完整维护对象。"
            )
    return smoke_configuration(
        explicit_account or stored.get("accountID"),
        json.loads(explicit_fixtures) if explicit_fixtures else stored.get("fixtures"),
        explicit_target or (stored.get("followTarget") if stored else None),
    )


def smoke_capture(report_path: Path, path: Path) -> dict:
    report = json.loads(report_path.read_text())
    value = report.get("communityConfiguration")
    if report.get("passed") is not True or not isinstance(value, dict):
        raise ValueError("\n".join(report.get("failures", [])) or "社区验收配置采样待完成。")
    prepared = smoke_configuration(
        value.get("accountID"), value.get("fixtures"), value.get("followTarget")
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(prepared, ensure_ascii=False) + "\n")
    return prepared


def _smoke_cli(argv: list[str]) -> int:
    action = argv[0]
    try:
        if action == "smoke-load":
            target = argv[4] if len(argv) > 4 else ""
            value = smoke_load(Path(argv[1]), argv[2], argv[3], target)
            print(value["accountID"])
            print(json.dumps(value["fixtures"], ensure_ascii=False))
            print(value["followTarget"] or "")
        elif action == "smoke-capture":
            value = smoke_capture(Path(argv[1]), Path(argv[2]))
            print(f"社区验收配置：账号 {value['accountID']} · {argv[2]}")
        else:
            smoke_fixtures(json.loads(argv[1]))
    except (OSError, ValueError, TypeError) as error:
        print(str(error), file=sys.stderr)
        return 64
    return 0


def _main() -> int:
    if sys.argv[1:2] in (["smoke-load"], ["smoke-capture"], ["smoke-fixtures"]):
        return _smoke_cli(sys.argv[1:])
    try:
        if sys.argv[1:] == ["simulator-verify"]:
            return verify_simulator()
        if sys.argv[1:] == ["invalidate"]:
            invalidate()
            return 0
        if sys.argv[1:2] in (["mac-pause"], ["mac-resume"]):
            mac_app_session(*sys.argv[1:])
            return 0
        if sys.argv[1:2] == ["mac-pids"]:
            sys.stdout.write("".join(f"{pid}\n" for pid in mac_app_pids(Path(sys.argv[2]))))
            return 0
        if sys.argv[1:2] == ["mac-ready"]:
            return (
                0
                if mac_ready(Path(sys.argv[2]), Path(sys.argv[3]), *sys.argv[4:], diagnose=True)
                else 1
            )
        result = summary(*sys.argv[1:])
        if not result["passed"]:
            readiness_diagnostic(result)
        return 0 if result["passed"] else 1
    except (
        OSError,
        ValueError,
        KeyError,
        TypeError,
        RuntimeError,
        subprocess.SubprocessError,
    ) as error:
        print(f"App 就绪采样失败：{type(error).__name__}：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(_main())
