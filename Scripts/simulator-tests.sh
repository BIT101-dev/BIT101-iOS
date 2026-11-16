#!/bin/zsh
if [[ -z "${ZSH_EXECUTION_STRING:-}" ]]; then
  exec zsh -c "$(<"$0")" "$0" "$@"
fi
set -euo pipefail
if [[ "${1:-}" == (--help|-h) ]]; then
  print -r -- '用法：Scripts/run-extended-tests.sh simulator 操作 [参数...]'
  print -r -- '设备：info、prepare、inspect、preview；沿已有设备选择复用。'
  print -r -- '测试：build-ui；app|ui [用例...]。'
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
  info|prepare|inspect|build-ui|preview) [[ $# -eq 0 ]] || \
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
if [[ "$operation" != preview && "$operation" != info ]]; then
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
    selections=("${(@f)$(bit101_ui_test_selections "$@")}")
  fi
elif (( $# )); then
  selections=("${(@f)$(bit101_xcode_test_selections all "$@")}")
fi
only_testing=()
extra_skips=()
if (( ${#selections[@]} )); then
  for selection in "${selections[@]}"; do only_testing+=("-only-testing:$bundle/$selection"); done
else
  only_testing=("-only-testing:$bundle")
  if [[ "$bundle" == "BIT101-iOSTests" ]]; then
    for drill_suite in $(python3 -c 'from validation_test_areas import DRILL_ONLY_SUITES

print(" ".join(DRILL_ONLY_SUITES))'); do
      extra_skips+=("-skip-testing:$bundle/$drill_suite")
    done
  fi
fi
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
rm -rf "$result"
rm -f "$DERIVED_ROOT/test-metrics.txt" "$DERIVED_ROOT/test-failures.txt"
rm -f "$DERIVED_ROOT/Build/ProfileData/"*/Coverage.profdata(N)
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
bit101_run_logged "$DERIVED_ROOT/$mode.log" "模拟器测试" xcodebuild test-without-building \
  "${test_logging[@]}" \
  -DVTiPhoneSimulatorAlwaysLaunchInCoreSimulatorSession=YES \
  -IDELaunchSimulatorApplicationForTestSessions=NO \
  -IDEAlwaysLaunchSimulatorWhenRunningAgainstSimulator=NO \
  -xctestrun "$plan" -derivedDataPath "$DERIVED_ROOT" -destination "$destination" \
  -resultBundlePath "$result" \
  "${parallel_arguments[@]}" -test-timeouts-enabled YES -collect-test-diagnostics never \
  -enableCodeCoverage "$sim_coverage_flag" "${only_testing[@]}" "${extra_skips[@]}" || \
  test_status=$?
if [[ "$mode" == ui && "$test_status" -ne 0 ]]; then
  python3 - "$ROOT_DIR/Scripts" "$SIMULATOR_DEVICE" "$DERIVED_ROOT" <<'PYPREVIEWDIAGNOSTICS'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from validation_coverage import capture_preview_diagnostics

capture_preview_diagnostics(sys.argv[2], Path(sys.argv[3]))
PYPREVIEWDIAGNOSTICS
fi
elapsed="$(( SECONDS - SIMULATOR_STARTED_SECONDS ))"
if [[ -d "$result" ]]; then
  python3 "$ROOT_DIR/Scripts/workflow/test_results.py" native-metrics "$result" \
    "$DERIVED_ROOT/test-metrics.txt" "$mode" "$elapsed"
fi
if (( test_status != 0 )); then
  if [[ -d "$result" ]]; then
    python3 "$ROOT_DIR/Scripts/workflow/test_results.py" failures "$result" >&2 || true
  fi
  exit "$test_status"
fi
echo "模拟器测试通过（${elapsed} 秒）。"
