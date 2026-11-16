"""Compare coverage with versioned policy and combine complete Simulator shards."""

from pathlib import Path
from validation_policy import CORE_GROUPS, RELEASE_GROUPS, SIMULATOR_SHARDS

ROOT = Path(__file__).resolve().parents[2]
RECEIPT = ROOT / ".build/extended-automation/release-receipt.json"

COVERAGE_GROUPS = frozenset({"modules", "all", "ui", "catalyst"})
SIMULATOR_KEYBOARD_TESTS = frozenset(
    {
        "ServiceInteractionUITests/testManualUpdatePromptAllActions",
        "AccountRecoveryUITests/testFutureScheduleImportUpdateCancel",
    }
)


def restore_test_host_permissions(products: Path) -> None:
    import plistlib
    import stat

    for directory in products.iterdir():
        if not directory.name.endswith(("-iphonesimulator", "-watchsimulator")):
            continue
        for info in directory.rglob("Info.plist"):
            metadata = plistlib.loads(info.read_bytes())
            if name := metadata.get("CFBundleExecutable"):
                executable = info.parent / name
                executable.chmod(
                    executable.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH
                )


def prepare_simulator_photos(device: str, root: Path) -> None:
    import subprocess

    marker = ["xcrun", "simctl", "spawn", device, "defaults"]
    domain = "BIT101-dev.BIT101-ui-fixtures"
    ready = subprocess.run([*marker, "read", domain, "photosReady"], capture_output=True, text=True)
    if ready.returncode == 0 and ready.stdout.strip() == "1":
        return
    subprocess.run(
        [
            "xcrun",
            "simctl",
            "addmedia",
            device,
            str(root / "BIT101-iOS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"),
        ],
        check=True,
    )
    subprocess.run([*marker, "write", domain, "photosReady", "-bool", "true"], check=True)


def prepare_simulator_system(device: str, root: Path, *, ui: bool) -> None:
    import os
    import subprocess
    import time

    container = Path.home() / "Library/Containers/com.apple.dt.Devices"
    if not container.is_dir():
        developer = Path(
            os.getenv("DEVELOPER_DIR")
            or subprocess.check_output(["xcode-select", "-p"], text=True).strip()
        )
        subprocess.run(
            ["open", "-g", "-j", "-a", str(developer.parent / "Applications/DeviceHub.app")],
            check=True,
        )
        deadline = time.monotonic() + 10
        while not container.is_dir():
            if time.monotonic() >= deadline:
                raise ValueError("Device Hub 首次启动需要建立应用容器。")
            time.sleep(0.1)
        subprocess.run(["pkill", "-KILL", "-x", "DeviceHub"], check=False)
    subprocess.run(
        [
            "defaults",
            "-container",
            "com.apple.dt.Devices",
            "write",
            "com.apple.dt.Devices",
            "alwaysSimulateHardwareKeyboard",
            "-bool",
            "true",
        ],
        check=True,
    )
    subprocess.run(["xcrun", "simctl", "bootstatus", device, "-b"], check=True)
    if ui:
        prepare_simulator_photos(device, root)


def prepare_simulator_ui(device: str, products: Path) -> None:
    import json
    import os
    import socket
    import subprocess
    import time

    app = products / "Debug-iphonesimulator/BIT101-iOS.app"
    subprocess.run(["xcrun", "simctl", "install", device, str(app)], check=True)
    port = 20000 + int(device[-4:], 16) % 40000
    environment = dict(
        os.environ,
        **{
            "SIMCTL_CHILD_" + key: value
            for key, value in {
                "BIT101_UI_TESTING": "1",
                "BIT101_UI_TEST_CONTROL_PORT": str(port),
                "BIT101_UI_TEST_CASE": "simulator-bootstrap",
                "BIT101_UI_TEST_RUN_ID": "ui",
                "BIT101_UI_TEST_RESET_STORAGE": "1",
            }.items()
        },
    )
    subprocess.run(
        [
            "xcrun",
            "simctl",
            "launch",
            "--terminate-running-process",
            device,
            "BIT101-dev.BIT101-iOS",
            "--ui-testing",
        ],
        env=environment,
        check=True,
        stdout=subprocess.DEVNULL,
    )
    try:
        request = json.dumps({"command": "observe"}).encode() + b"\n"
        deadline = time.monotonic() + 60

        def query_simulator_response() -> str:
            with socket.create_connection(("127.0.0.1", port), timeout=1) as connection:
                connection.sendall(request)
                with connection.makefile("rb") as stream:
                    return stream.readline().decode().strip()

        while time.monotonic() < deadline:
            try:
                if query_simulator_response() == "simulator-bootstrap / 登录":
                    break
            except OSError:
                pass
            time.sleep(0.1)
        else:
            raise ValueError("完整模拟器初始化需要呈现隔离测试 App 的登录首屏。")
    finally:
        subprocess.run(
            ["xcrun", "simctl", "terminate", device, "BIT101-dev.BIT101-iOS"], check=True
        )


def simulator_ui_batches(selections: list[str], workers: int) -> list[tuple[list[str], int]]:
    keyboard = [
        row
        for row in selections
        if row.removeprefix("-only-testing:BIT101-iOSUITests/") in SIMULATOR_KEYBOARD_TESTS
    ]
    remaining = [row for row in selections if row not in keyboard]
    count = min(workers, len({row.split("/")[1] for row in remaining}))
    if count <= 1:
        return [(selections, 1)] if selections else []
    return [(rows, size) for rows, size in ((keyboard, 1), (remaining, count)) if rows]


def capture_preview_diagnostics(device: str, derived: Path) -> None:
    import subprocess

    with (derived / "simulator.log").open("a") as log:
        try:
            subprocess.run(
                [
                    "xcrun",
                    "simctl",
                    "spawn",
                    device,
                    "log",
                    "show",
                    "--last",
                    "1h",
                    "--style",
                    "compact",
                    "--predicate",
                    (
                        'subsystem BEGINSWITH "com.apple.quicklook" OR process CONTAINS[c] "QuickL'
                        'ook" OR eventMessage CONTAINS[c] "com.apple.quicklook"'
                    ),
                ],
                stdout=log,
                stderr=subprocess.STDOUT,
                timeout=60,
            )
        except (OSError, subprocess.SubprocessError) as error:
            print(f"系统预览诊断：{error}", file=log)


def run_simulator_ui(
    plan: Path, derived: Path, device: str, workers: int, selections: list[str]
) -> int:
    import plistlib
    import shutil
    import subprocess
    from validation_performance import result_bundle_complete

    result = derived / "test-results.xcresult"
    keyboard_result = derived / "Build/keyboard-tests.xcresult"
    shutil.rmtree(keyboard_result, ignore_errors=True)
    keyboard_profile = derived / "Build/ProfileData/keyboard.profdata"
    batches = simulator_ui_batches(selections, workers)
    status = 0
    for index, (tests, count) in enumerate(batches):
        configuration = plistlib.loads(plan.read_bytes())
        for group in configuration.get("TestConfigurations", []):
            for target in group.get("TestTargets", []):
                target["ParallelizationEnabled"] = count > 1
        plan.write_bytes(plistlib.dumps(configuration))
        arguments = (
            ["-parallel-testing-enabled", "YES", "-parallel-testing-worker-count", str(count)]
            if count > 1
            else ["-parallel-testing-enabled", "NO"]
        )
        completed = subprocess.run(
            [
                "xcodebuild",
                "test-without-building",
                "-quiet",
                "-DVTiPhoneSimulatorAlwaysLaunchInCoreSimulatorSession=YES",
                "-IDELaunchSimulatorApplicationForTestSessions=NO",
                "-IDEAlwaysLaunchSimulatorWhenRunningAgainstSimulator=NO",
                "-xctestrun",
                str(plan),
                "-derivedDataPath",
                str(derived),
                "-destination",
                "platform=iOS Simulator,id=" + device,
                "-resultBundlePath",
                str(result),
                *arguments,
                "-test-timeouts-enabled",
                "YES",
                "-collect-test-diagnostics",
                "never",
                "-enableCodeCoverage",
                "YES",
                *tests,
            ]
        )
        status = status or completed.returncode
        if not result_bundle_complete(result) or completed.returncode and index + 1 < len(batches):
            return status or 1
        if index + 1 < len(batches):
            result.rename(keyboard_result)
            shutil.copyfile(
                derived / "Build/ProfileData" / device / "Coverage.profdata", keyboard_profile
            )
    if keyboard_result.exists():
        from validation_performance import merge_result_bundles

        merge_result_bundles(keyboard_result, result.with_suffix(".incoming.xcresult"))
    return status


def shard_inventory(group: str, index: int, count: int) -> list[str]:
    from validation_inputs import PERFORMANCE_SUITES
    from validation_test_areas import test_inventory

    if group not in SIMULATOR_SHARDS or count != SIMULATOR_SHARDS[group] or not 0 <= index < count:
        raise ValueError("模拟器分片需要匹配登记的完整库存分配。")
    inventory = sorted(
        test for test in test_inventory(group) if test.split("/", 1)[0] not in PERFORMANCE_SUITES
    )
    return inventory[index::count]


def coverage_source_path(filename: str, root: Path) -> Path:
    path = Path(filename)
    prefix = Path("/^src")
    return (root / path.relative_to(prefix)).resolve() if path.is_relative_to(prefix) else path


def lcov_lines(source: str, root: Path) -> dict[str, dict[str, list[int]]]:
    files, path, lines = {}, None, {}
    for row in source.splitlines():
        if row.startswith("SF:"):
            path, lines = coverage_source_path(row[3:], root), {}
        elif row.startswith("DA:"):
            number, hits, *_ = row[3:].split(",")
            lines[int(number)] = int(hits)
        elif row == "end_of_record" and path is not None and path.is_relative_to(root):
            name = path.relative_to(root).as_posix()
            files[name] = {
                "executable": sorted(lines),
                "covered": sorted(line for line, hits in lines.items() if hits > 0),
            }
    if not files:
        raise ValueError("分片覆盖率需要包含生产源码行。")
    return files


def combined_line_coverage(shards: list[dict]) -> dict:
    if not shards:
        raise ValueError("覆盖率汇总需要完整分片。")
    reference = {name: row["executable"] for name, row in shards[0].items()}
    covered: dict[str, set[int]] = {name: set() for name in reference}
    for shard in shards:
        if {name: row["executable"] for name, row in shard.items()} != reference:
            raise ValueError("分片覆盖率需要来自相同的可执行源码行。")
        for name, row in shard.items():
            if not set(row["covered"]) <= set(reference[name]):
                raise ValueError("覆盖行需要归属于可执行源码行。")
            covered[name].update(row["covered"])
    result: dict[str, dict[str, int]] = {}
    for name, executable in reference.items():
        targets = ["BIT101-iOS.app"]
        if name.startswith("Modules/") and "/Sources/" in name:
            targets.append("iOS/" + name.split("/")[1])
        for target in targets:
            row = result.setdefault(target, {"coveredLines": 0, "executableLines": 0})
            row["coveredLines"] += len(covered[name])
            row["executableLines"] += len(executable)
    return result


def policy_floors(group: str, policy: dict) -> dict[str, int]:
    from validation_policy import (
        APP_COVERAGE_FLOOR,
        IOS_MODULE_COVERAGE_FLOORS,
        MODULE_COVERAGE_FLOORS,
        UI_PRODUCTION_MODULES,
    )

    current = MODULE_COVERAGE_FLOORS if group == "modules" else IOS_MODULE_COVERAGE_FLOORS
    if group == "ui":
        current = {name: current[name] for name in UI_PRODUCTION_MODULES}
    if group == "catalyst":
        current = {
            name: value for name, value in current.items() if name != "ScheduleActivityContracts"
        }
    prefix = "" if group == "modules" else "Catalyst/" if group == "catalyst" else "iOS/"
    target_group = "all" if group in {"ui", "catalyst"} else group
    floors = {
        prefix + name: max(value, policy.get(target_group, {}).get(name, value))
        for name, value in current.items()
    }
    if group in {"all", "ui", "catalyst"}:
        floors["BIT101-iOS.app"] = max(
            APP_COVERAGE_FLOOR, policy.get("all", {}).get("BIT101-iOS.app", APP_COVERAGE_FLOOR)
        )
    return floors


def percentages(coverage: dict) -> dict[str, int]:
    return {
        name: row["coveredLines"] * 100 // row["executableLines"]
        for name, row in coverage.items()
        if type(row.get("coveredLines")) is int
        and type(row.get("executableLines")) is int
        and row["executableLines"] > 0
    }


def regressions(coverage: dict, floors: dict) -> list[str]:
    current = percentages(coverage)
    return [
        f"{name}: {current[name]}% < {floor}%"
        for name, floor in floors.items()
        if name in current and current[name] < floor
    ]


def policy_findings(report: dict, group: str) -> list[str]:
    if group not in COVERAGE_GROUPS:
        return []
    from validation_provenance import complete_group_row

    row = complete_group_row(report.get("groups", {}).get(group, {}))
    return [
        f"{group} 覆盖率退化：{problem}"
        for problem in regressions(
            row.get("summary", {}).get("coverage", {}),
            policy_floors(group, report.get("coveragePolicy", {})),
        )
    ]


def merge_acceptance_findings(
    report: dict, *, digest, complete, commit: str, recorded_environment: bool = False
) -> list[str]:
    from validation_environment import (
        ci_commit_findings,
        complete_environment,
        environment_context,
        toolchain_identity,
    )
    from validation_performance import (
        merge_findings as performance_findings,
        result_bundle_findings,
    )
    from validation_provenance import complete_group_row, group_evidence_current

    errors = ci_commit_findings(commit)
    if report.get("mergeCommit", report.get("releaseCommit")) != commit:
        errors.append("合并验收需要绑定当前提交。")
    reference = complete_group_row(report.get("groups", {}).get("all", {})).get("environment", {})
    if recorded_environment and toolchain_identity(reference) != toolchain_identity(
        environment_context("build-release")
    ):
        errors.append("核心真机验收需要匹配当前 CI 编译工具链及 SDK。")
    for group in sorted(CORE_GROUPS):
        errors.extend(policy_findings(report, group))
        row = complete_group_row(report.get("groups", {}).get(group, {}))
        if group == "restore" and any(
            row.get("summary", {}).get(key) != row.get(key) for key in ("runID", "inputDigest")
        ):
            errors.append("restore 的就绪信号需要对应所属运行与输入摘要。")
        inputs = (
            digest(group, environment=row.get("environment", {}))
            if recorded_environment
            else digest(group)
        )
        if recorded_environment and toolchain_identity(
            row.get("environment", {})
        ) != toolchain_identity(reference):
            errors.append("核心真机验收的编译工具链及 SDK 需要一致。")
        if (
            row.get("inputDigest") != inputs
            or not complete_environment(group, row.get("environment", {}))
            or row.get("scope") != "full"
            or row.get("exitCode") != 0
            or not complete(group, row.get("summary", {}))
            or not group_evidence_current(group, row)
        ):
            errors.append(f"{group} 需要当前输入的完整真机验收，并在 24 小时内执行。")
    errors.extend(performance_findings(report))
    errors.extend(result_bundle_findings(report, recorded_environment=recorded_environment))
    return list(dict.fromkeys(errors))


def release_receipt(report: dict, tag: str, digest) -> dict:
    from validation_environment import toolchain_identity
    from validation_provenance import complete_group_row

    rows = {}
    for group in sorted(RELEASE_GROUPS):
        original = complete_group_row(report["groups"][group])
        summary = original["summary"]
        toolchain = toolchain_identity(original["environment"])
        rows[group] = {
            "passed": True,
            "scope": "full",
            "toolchain": toolchain,
            "inputDigest": digest(group, environment=toolchain),
            "sampling": {
                key: summary[key] for key in ("startedAt", "finishedAt") if key in summary
            },
        }
        if group in CORE_GROUPS:
            rows[group]["recordedAt"] = original["recordedAt"]
        if group == "audit":
            rows[group]["releaseVersionChecked"] = summary.get("releaseVersionChecked") is True
    return {
        "schemaVersion": 3,
        "tag": tag,
        "releaseCommit": report["releaseCommit"],
        "groups": rows,
    }


def receipt_findings(receipt: dict, tag: str, commit: str, digest) -> list[str]:
    """Validate the maintainer's release declaration and its producing inputs."""
    from validation_environment import environment_context, toolchain_identity
    from validation_provenance import group_evidence_current

    if not isinstance(receipt, dict):
        return ["公开发布回执需要结构化格式。"]
    errors = []
    if (
        set(receipt) != {"schemaVersion", "tag", "releaseCommit", "groups"}
        or receipt.get("schemaVersion") != 3
        or receipt.get("tag") != tag
        or receipt.get("releaseCommit") != commit
    ):
        errors.append("公开发布回执需要绑定当前版本标签与提交。")
    rows = receipt.get("groups", {})
    if not isinstance(rows, dict) or set(rows) != RELEASE_GROUPS:
        return errors + ["公开发布回执需要完整验收组。"]
    for group, row in rows.items():
        fields = (
            {"passed", "scope", "toolchain", "inputDigest", "sampling"}
            | ({"recordedAt"} if group in CORE_GROUPS else set())
            | ({"releaseVersionChecked"} if group == "audit" else set())
        )
        if not isinstance(row, dict) or set(row) != fields:
            errors.append(f"{group} 需要公开验收回执格式。")
            continue
        expected = toolchain_identity(environment_context(group))
        if (
            row.get("passed") is not True
            or row.get("scope") != "full"
            or row.get("toolchain") != expected
            or group == "audit"
            and row.get("releaseVersionChecked") is not True
            or row.get("inputDigest") != digest(group, environment=expected)
            or not isinstance(row.get("sampling"), dict)
            or set(row["sampling"]) - {"startedAt", "finishedAt"}
            or not group_evidence_current(
                group, {"summary": row["sampling"], "recordedAt": row.get("recordedAt")}
            )
        ):
            errors.append(f"{group} 需要当前源码、工具链与有效采样时间的完整验收回执。")
    return errors
