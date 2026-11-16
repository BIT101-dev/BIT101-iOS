#!/bin/zsh
if [[ -z "${ZSH_EXECUTION_STRING:-}" ]]; then
  exec zsh -c "$(<"$0")" "$0" "$@"
fi
set -euo pipefail
if [[ "${1:-}" == (--help|-h) ]]; then
  print -r -- '用法：Scripts/run-extended-tests.sh simulator 操作 [参数...]'
  print -r -- '设备：info、prepare、inspect、preview；沿已有设备选择复用。'
  print -r -- '测试：build-ui；app|ui [用例...]；verify；merge。'
  print -r -- '运行时：runtime info；runtime 平台 版本或构建号；runtime prune [平台] 版本。'
  print -r -- '升级：runtime upgrade [平台] 版本 设备UDID...；省略平台采用 iOS。'
  print -r -- '清理：devices clean 设备UDID...；移除：devices remove 目标设备UDID...。'
  exit 0
fi
simulator_usage_error() {
  print -u2 -- "用法：Scripts/run-extended-tests.sh simulator --help"
  exit 64
}
SIMULATOR_STARTED_SECONDS=$SECONDS
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/Scripts/script-support.sh"
operation="${1:-info}"
shift $(( $# > 0 ? 1 : 0 ))
case "$operation" in
  info|prepare|inspect|merge|verify|build-ui|preview) [[ $# -eq 0 ]] || \
    simulator_usage_error;;
  runtime)
    version_pattern='^[0-9]+(\.[0-9]+){1,2}$'
    runtime_pattern='^([0-9]+(\.[0-9]+){1,2}|[0-9]+[A-Z][0-9]+[a-z]?)$'
    [[ $# -eq 1 && "$1" == info ]] \
      || [[ $# -eq 2 && "$1" == prune && "$2" =~ '^[0-9]+(\.[0-9]+){1,2}$' ]] \
      || [[ $# -eq 3 && "$1" == prune && "$2" == (iOS|watchOS|tvOS|visionOS) && \
        "$3" =~ "$version_pattern" ]] \
      || [[ $# -ge 3 && "$1" == upgrade && "$2" =~ '^[0-9]+(\.[0-9]+){1,2}$' ]] \
      || [[ $# -ge 4 && "$1" == upgrade && "$2" == (iOS|watchOS|tvOS|visionOS) && \
        "$3" =~ "$version_pattern" ]] \
      || [[ $# -eq 2 && "$1" == (iOS|watchOS|tvOS|visionOS) && "$2" =~ "$runtime_pattern" ]] || \
        simulator_usage_error;;
  devices) [[ $# -ge 2 && "$1" == (remove|clean) ]] || simulator_usage_error;;
  app|ui)
    if [[ "${1:-}" == --reuse ]]; then
      export BIT101_REUSE_TEST_HOST=1
      shift
    fi
    ;;
  *) simulator_usage_error;;
esac
if [[ "$operation" == preview && "${GITHUB_ACTIONS:-false}" == true ]]; then
  echo "界面预览使用本机模拟器设备。" >&2
  exit 64
fi
SIMULATOR_WORKERS="${BIT101_SIMULATOR_WORKERS:-1}"
[[ "$SIMULATOR_WORKERS" == <1-> ]] || { echo "模拟器工作进程数需要为正整数。" >&2; exit 64; }
TEST_SCOPE=selected
if (( $# == 0 )); then TEST_SCOPE=full; fi
if [[ "$operation" == ui ]]; then
  bit101_limit_ui_workflow "$0" "$operation" "$@"
  bit101_set_workflow_budget ui
fi
bit101_acquire_workflow_lock "$0" "$operation" "$@"
DERIVED_ROOT="$ROOT_DIR/.build/extended-automation"
mkdir -p "$DERIVED_ROOT"
if [[ "$operation" == devices ]]; then
  python3 - "$ROOT_DIR/Scripts" "$@" <<'PYDEVICEPRUNE'
import sys

sys.path.insert(0, sys.argv[1])
from validation_simulator import clean_device_caches, remove_devices

if sys.argv[2] == "clean":
    clean_device_caches(sys.argv[3:])
else:
    remove_devices(sys.argv[3:])
PYDEVICEPRUNE
  exit 0
fi
if [[ "$operation" == runtime ]]; then
  if [[ "$1" == (upgrade|prune) ]]; then
    runtime_action="$1"
    shift
    runtime_platform=iOS
    if [[ "$1" == (iOS|watchOS|tvOS|visionOS) ]]; then runtime_platform="$1"; shift; fi
    runtime_version="$1"
    shift
    python3 - "$ROOT_DIR/Scripts" "$runtime_action" "$runtime_version" "$runtime_platform" "$@" \
      <<'PYRUNTIMEMANAGE'
import sys

sys.path.insert(0, sys.argv[1])
from validation_simulator import manage_runtimes

manage_runtimes(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:])
PYRUNTIMEMANAGE
    exit 0
  fi
  if [[ "$1" == info ]]; then
    python3 - <<'PYRUNTIMEINFO'
import json
import subprocess

inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True))
for runtime in inventory["runtimes"]:
    devices = inventory["devices"].get(runtime["identifier"], [])
    print(
        (
            f"{runtime['name']}"
            f" · "
            f"{runtime['buildversion']}"
            f" · 可用="
            f"{runtime['isAvailable']}"
            f" · 设备="
            f"{len(devices)}"
        )
    )
    for device in devices:
        print(
            (
                f"  "
                f"{device['name']}"
                f" · "
                f"{device['udid']}"
                f" · "
                f"{device['deviceTypeIdentifier']}"
                f" · "
                f"{device['state']}"
            )
        )
images = json.loads(
    subprocess.check_output(["xcrun", "simctl", "runtime", "list", "--json"], text=True)
)
for identifier, image in images.items():
    print(
        f"镜像 {identifier} · {image['runtimeIdentifier']} · {image['sizeBytes'] / 1024**3:.2f} GiB"
    )
PYRUNTIMEINFO
    exit 0
  fi
  bit101_run_logged "$DERIVED_ROOT/runtime.log" "运行时更新" script -q /dev/null xcodebuild \
    -downloadPlatform "$1" -buildVersion "$2" -architectureVariant arm64
  python3 - "$1" "$2" <<'PYRUNTIME'
import json
import subprocess
import sys

platform, version = sys.argv[1:]
rows = json.loads(
    subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "--json"], text=True)
)["runtimes"]
if not any(
    row["isAvailable"]
    and version in (row["version"], row["buildversion"])
    and row["name"].startswith(platform + " ")
    for row in rows
):
    raise SystemExit(f"{platform} {version} 运行时需要安装完成并可用。")
PYRUNTIME
  exit 0
fi
if [[ "$operation" == verify ]]; then
  python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" simulator-verify
  exit $?
fi
if [[ "$operation" == merge ]]; then
  python3 "$ROOT_DIR/Scripts/ci_evidence.py" simulator-merge
  exit 0
fi
if [[ "$operation" != preview && "$operation" != info \
  && "${GITHUB_ACTIONS:-false}" != true ]]; then
  if pgrep -x DeviceHub >/dev/null 2>&1; then pkill -KILL -x DeviceHub || true; fi
fi
simulator_device_started=$SECONDS
if SIMULATOR_DEVICE="$(python3 - "$DERIVED_ROOT/simulator-device.json" "$operation" 2>> \
  "$DERIVED_ROOT/simulator.log" <<'PYDEVICE'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

path, operation = Path(sys.argv[1]), sys.argv[2]
if os.getenv("GITHUB_ACTIONS") == "true" and operation in {"app", "ui"} and path.is_file():
    print(json.loads(path.read_text())["identifier"])
    raise SystemExit(0)


def inventory():
    return json.loads(subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True))


def runtimes(data):
    return [
        row for row in data["runtimes"] if row.get("isAvailable") and ".iOS-" in row["identifier"]
    ]


hosted = os.getenv("GITHUB_ACTIONS") == "true"
requested_type = "" if hosted else os.getenv("BIT101_SIMULATOR_DEVICE_TYPE", "")


def matching_types(platforms):
    return [
        (platform, row)
        for platform in platforms
        for row in platform["supportedDeviceTypes"]
        if requested_type in {row["name"], row["identifier"]}
    ]


data = inventory()
if requested_type and not any(
    requested_type in {row["name"], row["identifier"]} for row in data["devicetypes"]
):
    raise SystemExit("Xcode 设备库存需要包含指定类型：" + requested_type)
available = runtimes(data)
if operation == "info":
    print("可用 iOS 模拟器运行时：" + ", ".join(row["version"] for row in available))
    raise SystemExit(0)
if not available or requested_type and not matching_types(available):
    subprocess.run(
        ["xcodebuild", "-downloadPlatform", "iOS"], check=True, stdout=sys.stderr, stderr=sys.stderr
    )
    data = inventory()
    available = runtimes(data)
if not available:
    raise SystemExit("iOS 模拟器运行时安装完成后需要出现在系统库存。")
runtime = max(available, key=lambda row: tuple(map(int, row["version"].split("."))))
if requested_type:
    candidates = matching_types(available)
    if not candidates:
        raise SystemExit("可用 iOS 运行时需要支持指定设备类型：" + requested_type)
    runtime, phone = max(
        candidates, key=lambda pair: tuple(map(int, pair[0]["version"].split(".")))
    )
if hosted:
    candidates = [
        (platform, row)
        for platform in available
        for row in platform["supportedDeviceTypes"]
        if re.match(r"iPhone \d+(?: |$)", row["name"])
    ]
    if not candidates:
        raise SystemExit(
            "CI 完整验收需要数字型号 iPhone；运行时设备类型："
            + ", ".join(
                f"{platform['version']}: {row['name']}"
                for platform in available
                for row in platform["supportedDeviceTypes"]
            )
        )
    runtime, phone = max(
        candidates,
        key=lambda pair: (
            tuple(map(int, pair[0]["version"].split("."))),
            int(pair[1]["name"].split()[1]),
            -len(pair[1]["name"]),
        ),
    )
owned = json.loads(path.read_text()) if path.is_file() else None
device = next(
    (
        row
        for rows in data["devices"].values()
        for row in rows
        if owned and row["udid"] == owned["identifier"]
    ),
    None,
)
if (
    (hosted or requested_type)
    and device
    and (
        device.get("deviceTypeIdentifier") != phone["identifier"]
        or owned.get("runtime") != runtime["identifier"]
    )
):
    if not hosted and device.get("state") == "Booted":
        subprocess.run(
            ["xcrun", "simctl", "shutdown", device["udid"]],
            check=True,
            stdout=sys.stderr,
            stderr=sys.stderr,
        )
    device = None


def default_phone(runtime):
    return next(row for row in runtime["supportedDeviceTypes"] if row["name"].startswith("iPhone"))


if device and device.get("isAvailable"):
    identifier = owned["identifier"]
else:
    if device and device.get("name") == "BIT101":
        subprocess.run(
            ["xcrun", "simctl", "delete", device["udid"]],
            check=True,
            stdout=sys.stderr,
            stderr=sys.stderr,
        )
    reusable_types = (
        {phone["identifier"]}
        if hosted or requested_type
        else {
            row["identifier"]
            for row in runtime["supportedDeviceTypes"]
            if row["name"].startswith("iPhone")
        }
    )
    reusable = [
        row
        for row in data["devices"].get(runtime["identifier"], [])
        if row.get("isAvailable") and row.get("deviceTypeIdentifier") in reusable_types
    ]
    if reusable:
        device = min(
            reusable,
            key=lambda row: (row["name"] != "BIT101", row["state"] != "Booted", row["udid"]),
        )
        identifier = device["udid"]
    else:
        if not hosted and not requested_type:
            phone = default_phone(runtime)
        identifier = subprocess.check_output(
            ["xcrun", "simctl", "create", "BIT101", phone["identifier"], runtime["identifier"]],
            text=True,
        ).strip()
        device = {"state": "Shutdown"}
    path.write_text(json.dumps({"identifier": identifier, "runtime": runtime["identifier"]}) + "\n")
if os.getenv("GITHUB_ACTIONS") == "true" and operation == "prepare" and device["state"] != "Booted":
    subprocess.run(
        ["xcrun", "simctl", "boot", identifier], check=True, stdout=sys.stderr, stderr=sys.stderr
    )
if operation != "build-ui" and (
    os.getenv("GITHUB_ACTIONS") != "true" or operation not in {"prepare", "app", "ui"}
):
    if device["state"] != "Booted":
        subprocess.run(
            ["xcrun", "simctl", "boot", identifier],
            check=True,
            stdout=sys.stderr,
            stderr=sys.stderr,
        )
        subprocess.run(
            ["xcrun", "simctl", "bootstatus", identifier, "-b"],
            check=True,
            stdout=sys.stderr,
            stderr=sys.stderr,
        )
    if operation == "preview":
        developer = Path(
            os.getenv("DEVELOPER_DIR")
            or subprocess.check_output(["xcode-select", "-p"], text=True).strip()
        )
        subprocess.run(
            ["open", "-g", "-a", str(developer.parent / "Applications/DeviceHub.app")], check=True
        )
print(identifier)
PYDEVICE
)"; then
  :
else
  bit101_show_audit_log "$DERIVED_ROOT/simulator.log" true
  echo "模拟器准备失败：$DERIVED_ROOT/simulator.log" >&2
  exit 1
fi
echo "[完成] 模拟器设备选择 · $(( SECONDS - simulator_device_started )) 秒"
if [[ "$operation" == build-ui || "$operation" == preview ]]; then
  bit101_run_logged "$DERIVED_ROOT/ui.log" "UI 宿主库存" python3 - "$ROOT_DIR/Scripts" <<'PYINVENTORY'
import sys

sys.path.insert(0, sys.argv[1])
from validation_test_areas import test_inventory

print(f"UI 测试宿主库存：{len(test_inventory('ui'))} 项。")
PYINVENTORY
  bit101_run_logged "$DERIVED_ROOT/ui.log" "共享 UI 测试宿主编译" xcodebuild build-for-testing -quiet \
    -project "$ROOT_DIR/BIT101-iOS.xcodeproj" -scheme BIT101-iOS -configuration \
      Debug -derivedDataPath "$DERIVED_ROOT" \
    -destination "platform=iOS Simulator,id=$SIMULATOR_DEVICE" ONLY_ACTIVE_ARCH=YES \
    ENABLE_TESTABILITY=YES -enableCodeCoverage YES \
      ENABLE_CODE_COVERAGE=YES \
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES CODE_SIGN_IDENTITY=-
  if [[ "$operation" == preview ]]; then
    bit101_invalidate_restore
    bit101_run_logged "$DERIVED_ROOT/ui.log" "界面预览安装" xcrun simctl install "$SIMULATOR_DEVICE" \
      "$DERIVED_ROOT/Build/Products/Debug-iphonesimulator/BIT101-iOS.app"
    SIMCTL_CHILD_BIT101_UI_TESTING=1 SIMCTL_CHILD_BIT101_UI_TEST_RUN_ID=ui \
      SIMCTL_CHILD_BIT101_UI_TEST_RESET_STORAGE=1 \
        SIMCTL_CHILD_BIT101_UI_TEST_ACCOUNT=ui-test-student \
      SIMCTL_CHILD_BIT101_UI_TEST_CONTENT=1 SIMCTL_CHILD_BIT101_UI_TEST_SCHOOL=1 \
      SIMCTL_CHILD_BIT101_UI_TEST_TAB=schedule SIMCTL_CHILD_BIT101_UI_TEST_CONTROL_PORT=0 \
      bit101_run_logged "$DERIVED_ROOT/ui.log" "界面预览启动" xcrun simctl launch \
        --terminate-running-process \
      "$SIMULATOR_DEVICE" BIT101-dev.BIT101-iOS --ui-testing -AppleLanguages '(zh-Hans)' \
        -AppleLocale zh_CN
    echo "样例界面已打开；常规启动直接打开标准 BIT101 应用。"
  fi
  exit 0
fi
if [[ "$operation" == info ]]; then print -r -- "$SIMULATOR_DEVICE"; exit 0; fi
if [[ "$operation" == prepare ]]; then echo "项目模拟器已准备。"; exit 0; fi
if [[ "$operation" == inspect ]]; then
  python3 - "$SIMULATOR_DEVICE" "$ROOT_DIR/.build/screenshot.png" <<'PYINSPECT'
import json
import os
import plistlib
from pathlib import Path
import subprocess
import sys
import time

app = Path(
    subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", sys.argv[1], "BIT101-dev.BIT101-iOS", "app"],
        text=True,
    ).strip()
)
metadata = plistlib.loads((app / "Info.plist").read_bytes())
launched = subprocess.check_output(
    [
        "xcrun",
        "simctl",
        "launch",
        "--terminate-running-process",
        sys.argv[1],
        "BIT101-dev.BIT101-iOS",
    ],
    text=True,
).strip()
pid = int(launched.rsplit(":", 1)[1].strip())
time.sleep(2.0)
os.kill(pid, 0)
print(
    json.dumps(
        {
            "device": sys.argv[1],
            "version": metadata["CFBundleShortVersionString"],
            "build": metadata["CFBundleVersion"],
            "pid": pid,
            "alive": True,
        },
        ensure_ascii=False,
    )
)
Path(sys.argv[2]).parent.mkdir(parents=True, exist_ok=True)
shot = subprocess.run(
    ["xcrun", "simctl", "io", sys.argv[1], "screenshot", "--type=png", sys.argv[2]],
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
if shot.returncode == 0:
    print(sys.argv[2])
PYINSPECT
  exit 0
fi
typeset -a retained_result_groups=()
restore_on_exit() {
  local workflow_result=$?
  trap - EXIT INT TERM
  if (( ${#retained_result_groups[@]} )); then
    python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" retain-evidence \
      "${retained_result_groups[@]}" || workflow_result=$?
  fi
  exit "$workflow_result"
}
mode=all
scheme=BIT101-iOS
bundle=BIT101-iOSTests
configuration=Debug
selections=("$@")
if [[ "$operation" == ui ]]; then
  mode=ui
  bundle=BIT101-iOSUITests
  if [[ "${BIT101_REUSE_UI_HOST:-0}" == 1 ]]; then chmod +x \
    "$ROOT_DIR/.build/compiler-cache/swift-syntax-indexer"; fi
  if (( $# )); then
    selections=("${(@f)$(BIT101_UI_SELECTION_SIMULATOR=1 bit101_ui_test_selections "$@")}")
  fi
fi
selection_started=$SECONDS
selection_plan="$(python3 - "$ROOT_DIR/Scripts" "$mode" "$TEST_SCOPE" "${selections[@]}" \
  <<'PYSELECT'
import json, os, sys

sys.path.insert(0, sys.argv[1])
from validation_evidence import simulator_test_selection

try:
    mode, scope, shard = sys.argv[2], sys.argv[3], os.getenv("BIT101_CI_SHARD")
    if shard and mode in {"all", "ui"}:
        if scope != "full":
            raise ValueError("分片验收使用登记的完整库存。")
        scope = "shard"
    expected, selectors = simulator_test_selection(mode, scope, sys.argv[4:], shard)
except ValueError as error:
    print(error, file=sys.stderr)
    raise SystemExit(64)
print(scope)
print(json.dumps(expected))
print("\n".join(selectors))
PYSELECT
)"
echo "[完成] 模拟器库存规划 · $(( SECONDS - selection_started )) 秒"
selection_rows=("${(@f)selection_plan}")
TEST_SCOPE="${selection_rows[1]}"
EXPECTED_TESTS="${selection_rows[2]}"
selections=("${selection_rows[@]:2}")
only_testing=()
for selection in "${selections[@]}"; do only_testing+=("-only-testing:$bundle/$selection"); done
destination="platform=iOS Simulator,id=$SIMULATOR_DEVICE"
result="$DERIVED_ROOT/test-results.xcresult"
bit101_prepare_simulator_test_host
plan="$(python3 - "$DERIVED_ROOT/Build/Products" "$scheme" "$SIMULATOR_WORKERS" \
  "$ROOT_DIR/Scripts" <<'PYPLAN'
from pathlib import Path
import plistlib
import sys

sys.path.insert(0, sys.argv[4])
from test_results import simulator_plan

plan = simulator_plan(Path(sys.argv[1]), sys.argv[2])
configuration = plistlib.loads(plan.read_bytes())
for group in configuration.get("TestConfigurations", []):
    for target in group.get("TestTargets", []):
        target["ParallelizationEnabled"] = sys.argv[3] != "1"
plan.write_bytes(plistlib.dumps(configuration))
print(plan)
PYPLAN
)"
if [[ "${BIT101_VALIDATION_RESULT_BATCH_HELD:-0}" != 1 ]]; then
  result_lines="$(python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" begin-selected)"
  retained_result_groups=("${(@f)result_lines}")
  retained_result_groups=("${(@)retained_result_groups:#}")
fi
rm -f "$DERIVED_ROOT/test-metrics.txt" "$DERIVED_ROOT/test-failures.txt"
rm -f "$DERIVED_ROOT/Build/ProfileData/"*/Coverage.profdata(N)
rm -f "$DERIVED_ROOT/Build/ProfileData/keyboard.profdata"
parallel_arguments=(-parallel-testing-enabled NO)
test_logging=(-quiet)
if [[ "$mode" == ui ]]; then test_logging=(); fi
if (( SIMULATOR_WORKERS > 1 )); then
  parallel_arguments=(-parallel-testing-enabled YES -parallel-testing-worker-count \
    "$SIMULATOR_WORKERS")
fi
sim_coverage_flag=YES
if [[ "$TEST_SCOPE" == selected ]]; then sim_coverage_flag=NO; fi
test_status=0
trap restore_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ "$mode" == ui && "$SIMULATOR_WORKERS" -gt 1 ]]; then
  bit101_run_logged "$DERIVED_ROOT/$mode.log" "模拟器测试" python3 - "$ROOT_DIR/Scripts" "$plan" \
    "$DERIVED_ROOT" "$SIMULATOR_DEVICE" "$SIMULATOR_WORKERS" "${only_testing[@]}" <<'PYUI' || \
      test_status=$?
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from validation_coverage import run_simulator_ui

raise SystemExit(
    run_simulator_ui(
        Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4], int(sys.argv[5]), sys.argv[6:]
    )
)
PYUI
else
  bit101_run_logged "$DERIVED_ROOT/$mode.log" "模拟器测试" xcodebuild test-without-building \
    "${test_logging[@]}" \
    -DVTiPhoneSimulatorAlwaysLaunchInCoreSimulatorSession=YES \
    -IDELaunchSimulatorApplicationForTestSessions=NO \
    -IDEAlwaysLaunchSimulatorWhenRunningAgainstSimulator=NO \
    -xctestrun "$plan" -derivedDataPath "$DERIVED_ROOT" -destination "$destination" \
    -resultBundlePath "$result" \
    "${parallel_arguments[@]}" -test-timeouts-enabled YES -collect-test-diagnostics never \
    -enableCodeCoverage "$sim_coverage_flag" "${only_testing[@]}" || test_status=$?
fi
if [[ "$mode" == ui && "$test_status" -ne 0 ]]; then
  python3 - "$ROOT_DIR/Scripts" "$SIMULATOR_DEVICE" "$DERIVED_ROOT" <<'PYPREVIEWDIAGNOSTICS'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from validation_coverage import capture_preview_diagnostics

capture_preview_diagnostics(sys.argv[2], Path(sys.argv[3]))
PYPREVIEWDIAGNOSTICS
fi
BIT101_VALIDATION_ELAPSED_SECONDS="$(( SECONDS - SIMULATOR_STARTED_SECONDS ))" python3 - "$result" \
  "$DERIVED_ROOT/test-metrics.txt" "$ROOT_DIR/Scripts" "$EXPECTED_TESTS" "$test_status" "$mode" \
  "$SIMULATOR_DEVICE" "$configuration" "$TEST_SCOPE" "$SIMULATOR_WORKERS" <<'PYRESULT'
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, sys.argv[3])
from validation_evidence import (
    normalized_test_id,
    validate_community_write_test_output,
    native_case_summary,
    selected_test_summary_complete,
    native_source_coverage,
    coverage_complete,
    REPORT,
)
from validation_environment import ci_commit_findings
from validation_coverage import regressions, policy_floors
from validation_performance import result_bundle_complete

result = Path(sys.argv[1])
if not result_bundle_complete(result):
    raise SystemExit("模拟器测试执行结束，结果包处于未完成状态；请查看 simulator.log 并重新采样。")


def read(kind):
    return json.loads(
        subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", kind, "--path", sys.argv[1]], text=True
        )
    )


summary, tree = read("summary"), read("tests")
executed = set()
raw_executed = set()


def visit(value):
    if isinstance(value, dict):
        if value.get("nodeType") == "Test Case":
            raw_executed.add(value["nodeIdentifier"])
            executed.add(normalized_test_id(value["nodeIdentifier"]))
        for child in value.values():
            visit(child)
    elif isinstance(value, list):
        for child in value:
            visit(child)


visit(tree)
expected = set(json.loads(sys.argv[4]))
scope = (
    "完整验收" if sys.argv[9] == "full" else "分片验收" if sys.argv[9] == "shard" else "定向复验"
)
headline = (
    f"模拟器"
    f"{scope}"
    f"\n结果："
    f"{summary.get('result', '?')}"
    f"；总计 "
    f"{summary.get('totalTestCount', 0)}"
    f"；通过 "
    f"{summary.get('passedTests', 0)}"
    f"；失败 "
    f"{summary.get('failedTests', 0)}"
    f"；跳过 "
    f"{summary.get('skippedTests', 0)}"
    f"\n"
)
text = headline + "已执行用例：" + json.dumps(sorted(executed)) + "\n"
cases = native_case_summary(
    tree, sys.argv[6], simulator=True, device_identifier=sys.argv[7] if sys.argv[10] == "1" else ""
)
text += "测试实例：" + json.dumps(cases) + "\n"
for failure in summary.get("testFailures", []):
    text += f"{failure.get('testIdentifierString', '?')}: {failure.get('failureText', '?')}\n"
Path(sys.argv[2]).write_text(text)
native_summary = {
    "passed": summary.get("result") == "Passed",
    "totalTests": summary.get("totalTestCount"),
    "passedTests": summary.get("passedTests"),
    "failedTests": summary.get("failedTests"),
    "skippedTests": summary.get("skippedTests"),
    "executedTests": sorted(executed),
    "testCases": cases,
}
if int(sys.argv[5]) or not selected_test_summary_complete(
    native_summary, sorted(expected), group=sys.argv[6], simulator=True
):
    print(headline, file=sys.stderr, end="")
    for failure in summary.get("testFailures", []):
        message = str(failure.get("failureText", "?")).splitlines()[0]
        print(f"{failure.get('testIdentifierString', '?')}: {message}", file=sys.stderr)
    if executed != expected:
        print(
            f"库存差异：缺少 {sorted(expected - executed)}；额外 {sorted(executed - expected)}",
            file=sys.stderr,
        )
    print(f"详细结果：{sys.argv[2]}", file=sys.stderr)
    raise SystemExit("模拟器测试需要全部用例通过，并匹配实际执行库存。")
build = result.parent / "Build"
profile = build / "ProfileData" / sys.argv[7] / "Coverage.profdata"
if sys.argv[9] in {"full", "shard"} and sys.argv[6] in {"all", "ui"}:
    profiles = sorted((build / "ProfileData").glob("*/Coverage.profdata"))
    devices = {row["deviceIdentifier"] for row in cases["destinations"]} | {sys.argv[7]}
    if not profiles or any(path.parent.name not in devices for path in profiles):
        raise SystemExit("模拟器覆盖率需要来自本次实际执行设备。")
    keyboard_profile = build / "ProfileData/keyboard.profdata"
    if keyboard_profile.is_file():
        profiles.append(keyboard_profile)
    merged = profile.with_suffix(".incoming.profdata")
    merged.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["xcrun", "llvm-profdata", "merge", "-sparse", *map(str, profiles), "-o", str(merged)],
        check=True,
    )
    merged.replace(profile)
    for source in profiles:
        if source != profile:
            source.unlink()
if sys.argv[9] == "full" and sys.argv[6] in {"all", "ui"}:
    build = result.parent / "Build"
    modules = native_source_coverage(
        build / "Products" / (sys.argv[8] + "-iphonesimulator"), profile, include_app=True
    )
    coverage = {
        name if name == "BIT101-iOS.app" else "iOS/" + name: dict(
            coveredLines=covered, executableLines=executable
        )
        for name, (covered, executable) in modules.items()
    }
    native_summary["coverage"] = coverage
    policy = json.loads(REPORT.read_text()).get("coveragePolicy", {}) if REPORT.is_file() else {}
    failures = regressions(coverage, policy_floors(sys.argv[6], policy))
    with Path(sys.argv[2]).open("a") as metrics:
        metrics.write("覆盖率：" + json.dumps(coverage) + "\n")
    if not coverage_complete(sys.argv[6], native_summary) or failures:
        raise SystemExit(
            "模拟器完整覆盖率需要有效原始行计数及版本化阈值："
            + ("；".join(failures) or f"请查看 {sys.argv[2]}")
        )
commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
if failures := ci_commit_findings(commit):
    raise SystemExit("\n".join(failures))
validate_community_write_test_output(Path(sys.argv[1]), raw_executed)
coverage_lines = None
if sys.argv[9] == "shard" and sys.argv[6] in {"all", "ui"}:
    build = result.parent / "Build"
    coverage_lines = native_source_coverage(
        build / "Products" / (sys.argv[8] + "-iphonesimulator"), profile, line_details=True
    )
from validation_simulator import write_result_metadata

write_result_metadata(
    Path(sys.argv[2]), sys.argv[6], sys.argv[9], commit, sys.argv[7], coverage_lines
)
print(f"模拟器{scope}通过：{summary['passedTests']} 项。")
PYRESULT
