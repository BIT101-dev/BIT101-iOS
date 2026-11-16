#!/bin/zsh
if [[ -z "${ZSH_EXECUTION_STRING:-}" ]]; then
  exec zsh -c "$(<"$0")" "$0" "$@"
fi
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/BIT101-iOS.xcodeproj"

source "$ROOT_DIR/Scripts/script-support.sh"

CHECK_CONFIG_ONLY=false
PREPARE_ONLY=false
if [[ "${1:-}" == --check-config ]]; then CHECK_CONFIG_ONLY=true; shift; fi

DERIVED_DATA="$ROOT_DIR/.build/release-network-smoke"
DERIVED_ROOT="$ROOT_DIR/.build/extended-automation"
COMMUNITY_CONFIGURATION="$DERIVED_DATA/community-configuration.json"
BUILD_LOG="$DERIVED_DATA/build.log"
CONSOLE_LOG="$DERIVED_DATA/console.log"
console_process=""
community_started=false
report_ready=false
REPORT_DIR="$DERIVED_DATA/report"
SUMMARY_OUTPUT="$REPORT_DIR/network-smoke-summary.txt"
APP_GROUP_ID="group.BIT101-dev.BIT101-iOS.shared"
APP_BUNDLE_ID="BIT101-dev.BIT101-iOS"
SMOKE_SCOPE="${1:-all}"
SMOKE_CAPTURE="${BIT101_NETWORK_SMOKE_CAPTURE:-none}"
if [[ "$SMOKE_SCOPE" == prepare ]]; then PREPARE_ONLY=true; SMOKE_SCOPE=bit101; \
  SMOKE_CAPTURE=communityFixtures; fi
SMOKE_TERM="${BIT101_NETWORK_SMOKE_TERM:-}"
SMOKE_FIXTURES="${BIT101_NETWORK_SMOKE_FIXTURES:-}"
SMOKE_ACCOUNT="${BIT101_COMMUNITY_SMOKE_ACCOUNT:-}"
RECOVERY_CONFIRMATION="${BIT101_COMMUNITY_RECOVERY_CONFIRMATION:-}"
SMS_MODE="${2:-preflight}"
[[ $# -le 2 ]] || { echo "用法：Scripts/release-network-smoke.sh [范围] [sms]" >&2; exit 64; }
[[ "$SMS_MODE" == preflight || "$SMS_MODE" == sms && ( "$SMOKE_SCOPE" == school || "$SMOKE_SCOPE" \
  == all ) ]] \
  || { echo "短信专项使用 all sms 或 school sms。" >&2; exit 64; }

case "$SMOKE_SCOPE" in
  all|bit101|school|transcript|schedule|ddl|community-writes|community-cleanup) ;;
  -h|--help)
    echo "Scripts/release-network-smoke.sh   自动选机、验证全部网络采样项"
    echo "Scripts/release-network-smoke.sh prepare  从当前账号采集验收配置"
    echo "指定范围：bit101、school、transcript、schedule、ddl、community-writes、community-cleanup。"
    echo "短信专项：all sms、school sms；真实发送与验证码输入按用户授权执行。"
    echo "all、bit101、community-writes 使用 prepare 保存的维护对象；环境变量可指定账号与对象。"
    exit 0
    ;;
  *) echo "网络范围：all、bit101、school、transcript、schedule、ddl、community-writes、community-cleanup。" \
    >&2; exit 64 ;;
esac
case "$SMOKE_CAPTURE" in
  ""|none|scheduleCache|rawCourseResponse|communityFixtures) ;;
  *) echo "BIT101_NETWORK_SMOKE_CAPTURE 参数无效。" >&2; exit 64 ;;
esac
if [[ "$SMOKE_CAPTURE" == communityFixtures ]] && ! $PREPARE_ONLY; then echo \
  "社区配置采样使用 prepare 入口。" >&2; exit 64; fi
if [[ -n "$RECOVERY_CONFIRMATION" ]]; then
  [[ "$SMOKE_SCOPE" == community-cleanup ]] || { echo "服务端未创建确认使用 community-cleanup 范围。" >&2; exit \
    64; }
  python3 - "$RECOVERY_CONFIRMATION" <<'PYCONFIRMATION' || { echo "服务端未创建确认需要账号、验收标记、服务端凭据及待确认对象。" \
    >&2; exit 64; }
import json
import re
import sys

try:
    value = json.loads(sys.argv[1])
    valid = isinstance(value, dict) and type(value.get("account")) is int and value["account"] > 0
    valid = (
        valid and isinstance(value.get("marker"), str) and value["marker"].startswith("功能验收 ")
    )
    receipt = value.get("serverReceipt", "")
    valid = (
        valid
        and isinstance(receipt, str)
        and bool(receipt.strip())
        and all(ord(char) >= 32 and ord(char) != 127 for char in receipt)
    )
    kinds, parents = value.get("kinds"), value.get("parents")
    mutations = value.get("settledMutations", [])
    valid = (
        valid
        and isinstance(kinds, list)
        and isinstance(parents, list)
        and isinstance(mutations, list)
        and bool(kinds or parents or mutations)
    )
    valid = (
        valid
        and all(kind in ("poster", "paper") for kind in kinds)
        and all(
            isinstance(parent, str)
            and re.fullmatch(r"(?:poster|paper|course|comment)[1-9][0-9]*", parent)
            for parent in parents
        )
    )
    valid = valid and all(
        isinstance(item, str)
        and re.fullmatch(r"(?:follow:user|like:(?:poster|paper|course))[1-9][0-9]*", item)
        for item in mutations
    )
except (ValueError, TypeError):
    valid = False
raise SystemExit(0 if valid else 1)
PYCONFIRMATION
fi
if [[ "$SMOKE_CAPTURE" == scheduleCache || "$SMOKE_CAPTURE" == rawCourseResponse ]]; then
  [[ "$SMOKE_SCOPE" == all || "$SMOKE_SCOPE" == school || "$SMOKE_SCOPE" == schedule ]] \
    || { echo "课表采样使用 all、school 或 schedule 范围。" >&2; exit 64; }
fi
if ! $PREPARE_ONLY && [[ "$SMOKE_SCOPE" == all || "$SMOKE_SCOPE" == bit101 || "$SMOKE_SCOPE" == \
  community-writes ]]; then
    result_lines="$(python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" smoke-load \
      "$COMMUNITY_CONFIGURATION" "$SMOKE_ACCOUNT" "$SMOKE_FIXTURES" \
      "${BIT101_COMMUNITY_FOLLOW_TARGET:-}")" || exit $?
    CONFIGURATION=("${(@f)result_lines}")
  SMOKE_ACCOUNT="${CONFIGURATION[1]}"
  SMOKE_FIXTURES="${CONFIGURATION[2]}"
  BIT101_COMMUNITY_FOLLOW_TARGET="${CONFIGURATION[3]:-}"
elif [[ -n "$SMOKE_FIXTURES" ]]; then
  python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" smoke-fixtures "$SMOKE_FIXTURES" || \
    exit $?
fi
if [[ "$SMOKE_SCOPE" == community-writes ]]; then
  python3 -c 'import sys

value = sys.argv[1]
sys.exit(
    0
    if len(value) <= 19 and value.isascii() and value.isdecimal() and 0 < int(value) <= 2**63 - 1
    else 1
)' "${BIT101_COMMUNITY_FOLLOW_TARGET:-}" || { echo \
  "社区写入需要已关注的专用目标 BIT101_COMMUNITY_FOLLOW_TARGET。" >&2; exit 64; }
fi
if $CHECK_CONFIG_ONLY; then exit 0; fi
bit101_acquire_workflow_lock "$0" "$@"
SIMULATOR_DEVICE=""
SMOKE_PLATFORM=iphoneos
SMOKE_SIGNING=(-allowProvisioningUpdates)
if [[ -n "${BIT101_SIMULATOR_DEVICE_TYPE:-}" ]]; then
  "$ROOT_DIR/Scripts/run-extended-tests.sh" simulator prepare
  SIMULATOR_DEVICE="$(python3 -c 'import json, sys

print(json.load(open(sys.argv[1]))["identifier"])' \
  "$ROOT_DIR/.build/extended-automation/simulator-device.json")"
  BIT101_DEVICE_NAME="$BIT101_SIMULATOR_DEVICE_TYPE"
  SMOKE_DESTINATION="platform=iOS Simulator,id=$SIMULATOR_DEVICE"
  SMOKE_PLATFORM=iphonesimulator
  SMOKE_SIGNING=(CODE_SIGN_IDENTITY=-)
else
  bit101_require_device || exit 1
  SMOKE_DESTINATION="platform=iOS,id=$BIT101_XCODE_DEVICE_ID"
fi
validation_group=network
validation_scope=full
if [[ "$SMOKE_SCOPE" == community-writes ]]; then
  validation_group=community-writes
elif [[ "$SMOKE_SCOPE" == community-cleanup ]]; then
  validation_group=community-cleanup
elif [[ "$SMOKE_SCOPE" == ddl ]]; then
  validation_group=ddl
elif [[ "$SMOKE_SCOPE" != all ]]; then
  validation_scope=selected
fi
if [[ "$SMS_MODE" == sms && "$SMOKE_SCOPE" == school ]]; then validation_group=school-sms; \
  validation_scope=full; fi
if [[ -n "$SMOKE_TERM" && ( "$SMOKE_SCOPE" == all || "$SMOKE_SCOPE" == school || "$SMOKE_SCOPE" == \
  schedule ) ]]; then validation_scope=selected; fi
RUN_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
BIT101_VALIDATION_RUN_ID="$RUN_ID"
BIT101_VALIDATION_INPUT_IDENTITY=""
if ! $PREPARE_ONLY; then BIT101_VALIDATION_INPUT_IDENTITY="$(python3 \
  "$ROOT_DIR/Scripts/validation_evidence.py" digest "$validation_group")"; fi
SCHOOL_SMS_STARTED_DIGEST=""
if [[ "$SMS_MODE" == sms && "$SMOKE_SCOPE" == all ]]; then
  SCHOOL_SMS_STARTED_DIGEST="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" digest \
    school-sms)"
fi
export BIT101_VALIDATION_INPUT_IDENTITY BIT101_VALIDATION_RUN_ID

REMOTE_REPORT_PATH="Library/NetworkSmoke/release-network-smoke.json"
REMOTE_RAW_COURSE_PATH="Library/NetworkSmoke/raw-course-response.json"
LOCAL_REPORT_PATH="$REPORT_DIR/release-network-smoke.json"
LOCAL_RAW_COURSE_PATH="$REPORT_DIR/raw-course-response.json"
LOCAL_REQUEST_PATH="$REPORT_DIR/network-smoke-request.json"

emit_output() {
  local output_path="$1"
  local label="$2"
  local output="$3"
  printf '%s\n' "$output" > "$output_path"
  python3 "$ROOT_DIR/Scripts/workflow/command_output.py" show-report "$output_path" "$label"
}

finish_smoke() {
  local smoke_status=$?
  local school_sms_status=$smoke_status
  if $report_ready && (( smoke_status <= 2 )); then school_sms_status=0; fi
  trap - EXIT ZERR INT TERM
  if [[ -n "$console_process" ]]; then kill "$console_process" 2>/dev/null || true; wait \
    "$console_process" 2>/dev/null || true; fi
  if $community_started && [[ "$SMOKE_SCOPE" == community-writes ]] && (( smoke_status != 0 )); then
    echo "[社区清理] 读取待清理记录并确认服务端结果"
    if ! python3 - "$ROOT_DIR/Scripts" "$ROOT_DIR/Scripts/release-network-smoke.sh" \
      "$DERIVED_DATA" "$RUN_ID" "$smoke_status" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from validation_evidence import recover_community_smoke

raise SystemExit(
    recover_community_smoke(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4], int(sys.argv[5]))
)
PY
    then
      echo "社区清理待完成，设备恢复记录保留全部待清理对象；恢复连接后执行 community-cleanup。" >&2
      smoke_status=1
    fi
  fi
  if ! $PREPARE_ONLY && [[ -z "$SIMULATOR_DEVICE" ]]; then
    python3 "$ROOT_DIR/Scripts/validation_evidence.py" record "$validation_group" "$smoke_status" \
      "$validation_scope" || smoke_status=$?
  fi
  if [[ -z "$SIMULATOR_DEVICE" && "$SMS_MODE" == sms && "$SMOKE_SCOPE" == all ]]; then
    BIT101_VALIDATION_INPUT_IDENTITY="$SCHOOL_SMS_STARTED_DIGEST" \
      python3 "$ROOT_DIR/Scripts/validation_evidence.py" record school-sms "$school_sms_status" \
        "$validation_scope" || smoke_status=$?
  fi
  exit "$smoke_status"
}
trap finish_smoke EXIT ZERR
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$DERIVED_DATA" "$REPORT_DIR"
rm -f "$BUILD_LOG" "$SUMMARY_OUTPUT" "$LOCAL_REPORT_PATH" "$LOCAL_RAW_COURSE_PATH" \
  "$LOCAL_REQUEST_PATH"
WORKER_SNAPSHOT=""
if ! $PREPARE_ONLY && ! WORKER_SNAPSHOT="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" \
  worker-snapshot "$SMOKE_SCOPE")"; then
  echo "Worker 部署身份待补齐，继续汇总网络健康采样。" >&2
fi
DEVICETCL_DEVICE_ID="${BIT101_DEVICETCL_DEVICE_ID:-}"

echo "[网络 Smoke] $SMOKE_SCOPE · $BIT101_DEVICE_NAME"
SMOKE_BUILD_ARGS=()
if [[ -n "$SIMULATOR_DEVICE" ]]; then SMOKE_BUILD_ARGS=(ONLY_ACTIVE_ARCH=YES); fi
if bit101_run_logged "$BUILD_LOG" "Debug 网络采样构建输出" xcodebuild build \
  -quiet \
  -project "$PROJECT" \
  -scheme BIT101-iOS \
  -configuration Debug \
  -destination "$SMOKE_DESTINATION" \
  -derivedDataPath "$DERIVED_ROOT" \
  "${SMOKE_BUILD_ARGS[@]}" \
  ENABLE_TESTABILITY=YES ENABLE_CODE_COVERAGE=YES \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES \
  "${SMOKE_SIGNING[@]}"; then
  BUILD_STATUS=0
else
  BUILD_STATUS=$?
fi
if [[ $BUILD_STATUS -ne 0 ]]; then
  echo "构建失败。" >&2
  exit $BUILD_STATUS
fi

SMOKE_APP_PATH="$DERIVED_ROOT/Build/Products/Debug-$SMOKE_PLATFORM/BIT101-iOS.app"
bit101_invalidate_restore
if [[ -n "$SIMULATOR_DEVICE" ]]; then
  xcrun simctl install "$SIMULATOR_DEVICE" "$SMOKE_APP_PATH"
  SIMULATOR_DATA="$(xcrun simctl get_app_container "$SIMULATOR_DEVICE" "$APP_BUNDLE_ID" data)"
else
  xcrun devicectl device install app --device "$DEVICETCL_DEVICE_ID" "$SMOKE_APP_PATH" >/dev/null
fi

copy_smoke_report() {
  if [[ -n "$SIMULATOR_DEVICE" ]]; then
    python3 - "$SIMULATOR_DATA" "$APP_GROUP_ID" "$1" "$2" <<'PYCOPYREPORT'
from pathlib import Path
import plistlib
import shutil
import sys

groups = Path(sys.argv[1]).parents[3] / "Containers/Shared/AppGroup"
container = next(
    path
    for path in groups.iterdir()
    if plistlib.loads(
        (path / ".com.apple.mobile_container_manager.metadata.plist").read_bytes()
    ).get("MCMMetadataIdentifier")
    == sys.argv[2]
)
shutil.copyfile(container / sys.argv[3], sys.argv[4])
PYCOPYREPORT
  else
    xcrun devicectl device copy from --device "$DEVICETCL_DEVICE_ID" \
      --domain-type appGroupDataContainer --domain-identifier "$APP_GROUP_ID" \
      --source "$1" --destination "$2" >/dev/null
  fi
}

python3 - "$LOCAL_REQUEST_PATH" "$SMOKE_SCOPE" "$RUN_ID" "$SMOKE_CAPTURE" "$SMOKE_TERM" \
  "$SMS_MODE" "${BIT101_COMMUNITY_FOLLOW_TARGET:-}" "$SMOKE_ACCOUNT" "$SMOKE_FIXTURES" \
  "$RECOVERY_CONFIRMATION" <<'PY'
import json
import sys

(
    path,
    scope,
    run_id,
    capture,
    term,
    sms_mode,
    follow_target,
    smoke_account,
    fixtures,
    confirmation,
) = sys.argv[1:]
with open(path, "w", encoding="utf-8") as stream:
    json.dump(
        {
            "scope": scope,
            "runID": run_id,
            "capture": capture or "none",
            "term": term or None,
            "interactiveSMS": sms_mode == "sms",
            "communityFollowTarget": int(follow_target) if scope == "community-writes" else None,
            "communityExpectedAccount": int(smoke_account)
            if capture != "communityFixtures" and scope in {"all", "bit101", "community-writes"}
            else None,
            "communityRecoveryConfirmation": json.loads(confirmation) if confirmation else None,
            "fixtures": json.loads(fixtures) if fixtures else None,
        },
        stream,
    )
PY
if [[ -n "$SIMULATOR_DEVICE" ]]; then
  cp "$LOCAL_REQUEST_PATH" "$SIMULATOR_DATA/Documents/network-smoke-request.json"
else
  xcrun devicectl device copy to --device "$DEVICETCL_DEVICE_ID" \
    --domain-type appDataContainer --domain-identifier "$APP_BUNDLE_ID" \
    --source "$LOCAL_REQUEST_PATH" --destination "Documents/network-smoke-request.json" >/dev/null
fi

: > "$CONSOLE_LOG"
if [[ "$SMOKE_SCOPE" == community-writes ]]; then community_started=true; fi
if [[ -n "$SIMULATOR_DEVICE" ]]; then
  SIMCTL_CHILD_BIT101_NETWORK_SMOKE_HOST=1 SIMCTL_CHILD_NSUnbufferedIO=YES xcrun simctl launch \
    --terminate-running-process --console "$SIMULATOR_DEVICE" "$APP_BUNDLE_ID" > "$CONSOLE_LOG" \
    2>&1 &
else
  DEVICECTL_CHILD_BIT101_NETWORK_SMOKE_HOST=1 xcrun devicectl device process launch \
    --device "$DEVICETCL_DEVICE_ID" --console "$APP_BUNDLE_ID" > "$CONSOLE_LOG" 2>&1 &
fi
console_process=$!

echo "[网络采样] 执行 $SMOKE_SCOPE"
DEADLINE=$(( SECONDS + 1800 ))
REPORT_READY=false
typeset -A shown_smoke_progress=()
smoke_stream_offset=0
smoke_summary_seen=false
smoke_report_write_failed=false
smoke_request_failed=false
show_smoke_progress() {
  local line progress_lines
  progress_lines="$(python3 "$ROOT_DIR/Scripts/workflow/command_output.py" smoke-progress \
    "$CONSOLE_LOG" \
    "$smoke_stream_offset" "${1:-false}")" || return $?
  while IFS= read -r line; do
    case "$line" in
      'NETWORK_SMOKE_OFFSET '*) smoke_stream_offset="${line##* }"; continue;;
      "NETWORK_SMOKE_SUMMARY run_id=$RUN_ID "*) smoke_summary_seen=true; continue;;
      "NETWORK_SMOKE_REPORT_WRITE_FAIL run_id=$RUN_ID"*) smoke_report_write_failed=true; continue;;
      NETWORK_SMOKE_REQUEST_FAIL*) smoke_request_failed=true; continue;;
      NETWORK_SMOKE_SMS_REQUIRED*|NETWORK_SMOKE_FAIL*|NETWORK_SMOKE_AUTH_BLOCKED*) ;;
      *) continue;;
    esac
    [[ -n "${shown_smoke_progress[$line]-}" ]] && continue
    shown_smoke_progress[$line]=1
    print -r -- "$line"
  done <<< "$progress_lines"
}
while (( SECONDS < DEADLINE )); do
  smoke_console_complete=false
  if ! kill -0 "$console_process" 2>/dev/null; then smoke_console_complete=true; fi
  show_smoke_progress "$smoke_console_complete"
  if $smoke_report_write_failed; then
    echo "网络 Smoke 报告写入失败 · $CONSOLE_LOG" >&2
    exit 1
  fi
  if $smoke_request_failed; then
    echo "网络 Smoke 启动请求消费失败 · $CONSOLE_LOG" >&2
    exit 1
  fi
  if ! $smoke_summary_seen; then
    if $smoke_console_complete; then
      echo "网络 Smoke 控制台进程已结束 · $CONSOLE_LOG" >&2
      exit 1
    fi
    sleep 0.3
    continue
  fi
  # 完成标记在报告写入后发出，此时复制错误可直接定位设备或容器状态。
  if ! copy_smoke_report "$REMOTE_REPORT_PATH" "$LOCAL_REPORT_PATH"; then
    echo "网络 Smoke 报告读取失败：$REMOTE_REPORT_PATH" >&2
    exit 1
  fi
  if ! python3 - "$LOCAL_REPORT_PATH" "$RUN_ID" <<'PYREPORT'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    report = json.load(stream)

sys.exit(0 if report.get("runID") == sys.argv[2] else 1)
PYREPORT
  then
    echo "网络 Smoke 报告与当前采样不匹配：$LOCAL_REPORT_PATH" >&2
    exit 1
  fi
  REPORT_READY=true
  break
done
if ! $REPORT_READY; then
  echo "网络 Smoke 等待超过 30 分钟：$REMOTE_REPORT_PATH" >&2
  exit 1
fi
if [[ -n "$SIMULATOR_DEVICE" ]]; then
  python3 - "$LOCAL_REPORT_PATH" "$SIMULATOR_DEVICE" "$ROOT_DIR/Scripts" <<'PYSIMULATORENV'
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, sys.argv[3])
from validation_environment import host_environment

inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "--json"], text=True))
runtime_id, device = next(
    (runtime, device)
    for runtime, devices in inventory["devices"].items()
    for device in devices
    if device["udid"] == sys.argv[2]
)
runtime = next(value for value in inventory["runtimes"] if value["identifier"] == runtime_id)
path = Path(sys.argv[1])
report = json.loads(path.read_text())
report["environment"] = dict(
    host_environment(),
    device=dict(
        identifier=sys.argv[2],
        platform="iOS Simulator",
        model=device["deviceTypeIdentifier"],
        systemVersion=runtime["version"],
        systemBuild=runtime["buildversion"],
    ),
)
path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
PYSIMULATORENV
fi
if ! $PREPARE_ONLY && ! { [[ -n "$WORKER_SNAPSHOT" ]] && python3 \
  "$ROOT_DIR/Scripts/validation_evidence.py" worker-attach "$LOCAL_REPORT_PATH" \
  "$WORKER_SNAPSHOT"; }; then
  python3 - "$LOCAL_REPORT_PATH" <<'PYWORKER'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
report = json.loads(path.read_text())
report.setdefault("coverageGaps", []).append("Worker 部署身份验收待完成，请核对控制面认证与部署。")
path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
PYWORKER
fi

if [[ "$SMOKE_CAPTURE" == "rawCourseResponse" ]]; then
  if ! copy_smoke_report "$REMOTE_RAW_COURSE_PATH" "$LOCAL_RAW_COURSE_PATH" 2>/dev/null; then
    echo "未读取到原始课表响应：$REMOTE_RAW_COURSE_PATH" >&2
    exit 1
  fi
  python3 - "$LOCAL_RAW_COURSE_PATH" "$RUN_ID" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    capture = json.load(stream)
if capture.get("runID") != sys.argv[2] or "response" not in capture:
    raise SystemExit("原始课表采样需要匹配本次运行标记和响应正文。")
PY
  echo "原始课表响应已保存：$LOCAL_RAW_COURSE_PATH"
fi

if $PREPARE_ONLY; then
  python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" smoke-capture "$LOCAL_REPORT_PATH" \
    "$COMMUNITY_CONFIGURATION"
  exit 0
fi

if SUMMARY_OUTPUT_TEXT="$(python3 - "$LOCAL_REPORT_PATH" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as stream:
    report = json.load(stream)

passed = bool(report.get("passed"))
failures = report.get("failures", [])
auth_blocked = report.get("authenticationBlockers", [])
scope = report.get("scope")
executed = report.get("executedProbes", [])
sms_coverage = report.get("schoolSMSCoverage", "unknown")
coverage_gaps = report.get("coverageGaps", [])
coverage_complete = not coverage_gaps

state = "通过" if passed and coverage_complete else "失败" if not passed else "覆盖待补齐"
print(f"网络 Smoke：{scope} · {state} · {len(executed)} 项采样")
if scope in {"all", "school", "transcript"}:
    print(f"学校短信覆盖：{sms_coverage}")
if failures:
    print("网络或业务失败：")
    for line in failures:
        print(line)
if auth_blocked:
    print("需要人工认证：")
    for line in auth_blocked:
        print(line)
if coverage_gaps:
    print("验证覆盖不完整：")
    for line in coverage_gaps:
        print(line)

sys.exit(0 if passed and coverage_complete else 1 if not passed else 2)
PY
)"; then
  SMOKE_STATUS=0
else
  SMOKE_STATUS=$?
fi
emit_output "$SUMMARY_OUTPUT" "网络验收结果" "$SUMMARY_OUTPUT_TEXT"
report_ready=true
exit $SMOKE_STATUS
