#!/bin/zsh
if [[ -z "${ZSH_EXECUTION_STRING:-}" ]]; then
  exec zsh -c "$(<"$0")" "$0" "$@"
fi
set -euo pipefail
if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
  echo "Scripts/run-extended-tests.sh                    自动选机、运行完整行为测试"
  echo "Scripts/run-extended-tests.sh modules            本机模块测试"
  echo \
    "Scripts/run-extended-tests.sh simulator 操作 [用例]  模拟器验收
操作：info、prepare、build-ui、preview、inspect、app、ui、merge"
  echo "Scripts/run-extended-tests.sh simulator runtime 平台 版本或构建号  下载并安装 Apple silicon 运行时"
  echo \
    "Scripts/run-extended-tests.sh simulator runtime info
运行时迁移：simulator runtime upgrade [平台] 版本 设备UDID...
运行时回收：simulator runtime prune [平台] 版本；平台默认 iOS"
  echo "Scripts/run-extended-tests.sh simulator devices remove 目标设备UDID...  移除指定模拟器设备"
  echo "Scripts/run-extended-tests.sh simulator devices clean 设备UDID...  保留登录与设置，清理缓存和临时文件"
  echo "Scripts/run-extended-tests.sh ui [用例关键词]...  真机 UI 测试，多个筛选合并执行"
  echo "Scripts/run-extended-tests.sh build [宿主]        编译测试宿主，默认 all"
  echo "Scripts/run-extended-tests.sh report [json|coverage] 读取测试结果、用例树或覆盖率"
  echo "Scripts/run-extended-tests.sh cache [info]        缓存维护与分项占用查询"
  echo "性能：performance baseline 批准人；performance current；report performance-schema。"
  echo "分组：schedule、infrastructure、login、extensions、catalyst；组后可填写测试类/方法。"
  echo "宿主：all、modules、catalyst。"
  echo "专项：verify [--sms] [--self-test] [分组]... 聚合已授权专项；默认含真机、线上社区写入、iCloud 往返和归档。"
  echo "日常定向复测示例：verify audit modules；专项可单独执行 verify network、verify community-writes、verify icloud。"
  echo "诊断：diagnostics；report|screenshot|activities 测试类/方法。"
  echo "附件：activities '测试类/方法()' [json]；screenshot '测试类/方法()' [附件标识]。"
  exit 0
fi
WORKFLOW_STARTED_SECONDS=$SECONDS

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/BIT101-iOS.xcodeproj"
source "$ROOT_DIR/Scripts/script-support.sh"
if [[ -z "${BIT101_WORKFLOW_STARTED_AT:-}" ]]; then
  BIT101_WORKFLOW_STARTED_AT="$(python3 "$ROOT_DIR/Scripts/workflow/test_results.py" start)"
fi
export BIT101_WORKFLOW_STARTED_AT
DERIVED_ROOT="$ROOT_DIR/.build/extended-automation"
if [[ "${1:-}" == simulator ]]; then
  exec zsh "$ROOT_DIR/Scripts/simulator-tests.sh" "${@:2}"
fi
if [[ "${1:-}" == cache ]]; then
  if [[ $# -eq 2 && "$2" == info ]]; then
    exec python3 "$ROOT_DIR/Scripts/workflow/compiler_cache.py" "$ROOT_DIR" --info
  fi
  [[ $# -eq 1 ]] || { echo "用法：Scripts/run-extended-tests.sh cache [info]" >&2; exit 64; }
  bit101_acquire_artifact_lock "$0" "$@"
  bit101_build_cache --maintenance
  exit 0
fi
if [[ "${1:-}" == performance ]]; then
  bit101_acquire_artifact_lock "$0" "$@"
  python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" "${@:2}"
  exit 0
fi
if [[ "${1:-}" == report || "${1:-}" == screenshot || "${1:-}" == activities || "${1:-}" == \
  diagnostics ]]; then
  case "$1" in
    report) [[ $# -le 2 ]] || { echo \
      "用法：Scripts/run-extended-tests.sh report [json|coverage|测试类/方法]" >&2; exit 64; } ;;
    diagnostics) [[ $# -eq 1 ]] || { echo "用法：Scripts/run-extended-tests.sh diagnostics" >&2; exit \
      64; } ;;
    activities) [[ $# -eq 2 || ( $# -eq 3 && "$3" == json ) ]] || { echo \
      "用法：Scripts/run-extended-tests.sh activities 测试类/方法 [json]" >&2; exit 64; } ;;
    screenshot) [[ $# -eq 2 || $# -eq 3 ]] || { echo \
      "用法：Scripts/run-extended-tests.sh screenshot 测试类/方法 [附件标识]" >&2; exit 64; } ;;
    *) [[ $# -eq 2 ]] || { echo "请提供测试类/方法。" >&2; exit 64; } ;;
  esac
  case "$1:${2:-}" in
      report:|report:json|report:coverage|report:performance|report:performance-run|\
      report:performance-schema|activities:*) ;;
    *) bit101_acquire_artifact_lock "$0" "$@" ;;
  esac
  python3 "$ROOT_DIR/Scripts/workflow/test_results.py" report \
    "$DERIVED_ROOT/test-results.xcresult" \
    "${2:-}" "$1" "$ROOT_DIR/Scripts" "${3:-}"
  exit 0
fi

SCRIPT_PATH="$0"
SCRIPT_ARGS=("$@")
acquire_test_lock() {
  if $GENERIC_BUILD || [[ "$BUILD_ONLY" == true && ( "$MODE" == modules || \
    "$MODE" == catalyst ) ]] \
      || [[ "$MODE" == verify && "$verification_needs_device" == false ]]; then
    bit101_acquire_artifact_lock "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
  else
    bit101_acquire_workflow_lock "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
  fi
}
TEST_BUNDLE="BIT101-iOSTests"
TEST_SCHEME="BIT101-iOS"
RESULT_BUNDLE="$DERIVED_ROOT/test-results.xcresult"
typeset -aU TEST_SELECTIONS
TEST_SELECTIONS=()
BUILD_ONLY=false
GENERIC_BUILD=false
TEST_DURATION_SECONDS=0

MODE="all"
if [[ "${1:-}" == build ]]; then
  BUILD_ONLY=true
  shift
  MODE="${1:-all}"
  if (( $# > 0 )); then shift; fi
  case "$MODE" in
    all) GENERIC_BUILD=true ;;
    modules|catalyst) ;;
    *) echo "编译宿主：all、modules、catalyst。" >&2; exit 64 ;;
  esac
fi
if ! $BUILD_ONLY && [[ $# -gt 0 ]]; then
  case "$1" in
      all|network-smoke|schedule|infrastructure|login|extensions|ui|catalyst|modules|verify)
      MODE="$1"
      shift
      ;;
  esac
fi
if [[ "$MODE" == network-smoke ]]; then
  export TEST_RUNNER_BIT101_NETWORK_SMOKE_ISOLATED=1
  export BIT101_NETWORK_SMOKE_ISOLATED=1
fi

if [[ "$MODE" == ui ]]; then
  bit101_limit_ui_workflow "$0" "${SCRIPT_ARGS[@]}"
  bit101_set_workflow_budget ui
fi
export BIT101_VALIDATION_INPUT_IDENTITY

if [[ "$MODE" == "verify" ]]; then
  verification_network_args=(all)
  verification_audit_args=()
  while [[ "${1:-}" == --sms || "${1:-}" == --self-test ]]; do
    case "$1" in
      --sms) verification_network_args=(all sms) ;;
      --self-test) verification_audit_args=(--self-test) ;;
    esac
    shift
  done
  typeset -aU verification_groups
  verification_groups=("$@")
  if (( ${#verification_groups[@]} == 0 )); then
      result_lines="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" verify-defaults)"
      verification_groups=("${(@f)result_lines}")
  fi
  verification_needs_device=false
  for group in "${verification_groups[@]}"; do
    case "$group" in
      all|ui|network|community-writes|ddl|icloud) verification_needs_device=true ;;
      modules|catalyst|build-archive|audit) ;;
      *) echo \
        "验证组：modules all catalyst ui network community-writes ddl icloud build-archive audit" \
        >&2; exit 64 ;;
    esac
  done
  for group in "${verification_groups[@]}"; do
    case "$group" in
      network) "$ROOT_DIR/Scripts/release-network-smoke.sh" --check-config \
        "${verification_network_args[@]}" ;;
      community-writes|ddl) "$ROOT_DIR/Scripts/release-network-smoke.sh" --check-config "$group" ;;
    esac
  done
  bit101_set_workflow_budget "${verification_groups[@]}"
  acquire_test_lock
  print -r -- "[验证分组] ${(j:, :)verification_groups}"
  if $verification_needs_device; then
    bit101_require_device || exit 1
  fi
  verification_audit_pid=
  if (( ${verification_groups[(Ie)audit]} )); then verification_groups=(audit \
    ${verification_groups:#audit}); fi

  trap bit101_finish_verification EXIT ZERR
  trap 'exit 130' INT
  trap 'exit 143' TERM
  typeset -a completed_result_groups=()

  for group in "${verification_groups[@]}"; do
    case "$group" in
      modules|catalyst) bit101_verify_step "$group" "$0" "$group" ;;
      all|ui) bit101_verify_step "$group" "$0" "$group" ;;
      network) bit101_verify_step network "$ROOT_DIR/Scripts/release-network-smoke.sh" \
        "${verification_network_args[@]}" ;;
      community-writes) bit101_verify_step community-writes \
        "$ROOT_DIR/Scripts/release-network-smoke.sh" community-writes ;;
      ddl) bit101_verify_step ddl "$ROOT_DIR/Scripts/release-network-smoke.sh" ddl ;;
      icloud) bit101_verify_step icloud "$ROOT_DIR/Scripts/run_icloud_cross_device_smoke.sh" ;;
      build-archive) bit101_verify_step build-archive "$ROOT_DIR/Scripts/build-install-device.sh" \
        archive ;;
      audit) bit101_verify_step audit "$ROOT_DIR/Scripts/run-static-audit.sh" \
        "${verification_audit_args[@]}" ;;
    esac
  done
  exit 0
fi

if [[ "$MODE" == "ui" ]]; then
  TEST_BUNDLE="BIT101-iOSUITests"
fi

if [[ "${1:-}" == --reuse ]]; then
  export BIT101_REUSE_TEST_HOST=1
  shift
fi

for selection in "$@"; do
  [[ "$selection" != -* ]] || { echo "请直接填写测试类/方法；编译使用 build 宿主。" >&2; exit 64; }
  if [[ "$MODE" != ui && "$MODE" != modules && "$selection" != [A-Z]* ]]; then
    echo "请填写测试类/方法，或通过 --help 查看操作。" >&2
    exit 64
  fi
done
TEST_SELECTIONS=("$@")
if [[ "$MODE" == network-smoke && "$BUILD_ONLY" == false && ${#TEST_SELECTIONS[@]} -eq 0 ]]; then
  echo "请提供定向网络测试类或方法。" >&2; exit 64
fi

if [[ "$MODE" == ui && ${#TEST_SELECTIONS[@]} -gt 0 ]]; then
  selections="$(bit101_ui_test_selections "${TEST_SELECTIONS[@]}")" || exit 64
  TEST_SELECTIONS=("${(@f)selections}")
fi
if [[ "$BUILD_ONLY" == true && ${#TEST_SELECTIONS[@]} -gt 0 ]]; then
  echo "宿主编译直接使用对应操作名。" >&2
  exit 64
fi

validation_scope=full
unset BIT101_VALIDATION_EXPECTED_TESTS
if (( ${#TEST_SELECTIONS[@]} > 0 )); then
  validation_scope=selected
  BIT101_VALIDATION_EXPECTED_TESTS="$(python3 "$ROOT_DIR/Scripts/workflow/test_results.py" select \
    "$MODE" "${TEST_SELECTIONS[@]}")" || exit 64
  export BIT101_VALIDATION_EXPECTED_TESTS
fi
if [[ "$MODE" == schedule || "$MODE" == infrastructure || "$MODE" == login || "$MODE" == \
  extensions ]] \
    && (( ${#TEST_SELECTIONS[@]} == 0 )); then
  selections="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" suites "$MODE")" || exit 1
  TEST_SELECTIONS=("${(@f)selections}")
fi
validation_group="$MODE"
if $BUILD_ONLY; then validation_group="build-$MODE"; fi
if [[ "$MODE" == "modules" ]]; then
  acquire_test_lock
elif $GENERIC_BUILD; then
  acquire_test_lock
  TEST_DESTINATION="generic/platform=iOS"
  SIGNING_ARGS=(CODE_SIGNING_ALLOWED=NO)
elif [[ "$MODE" == catalyst ]]; then
  acquire_test_lock
  TEST_DESTINATION="platform=macOS,variant=Mac Catalyst"
  result_lines="$(bit101_catalyst_signing_arguments)"
  SIGNING_ARGS=("${(@f)result_lines}")
else
  acquire_test_lock
  bit101_require_device || exit 1
  TEST_DESTINATION="platform=iOS,id=$BIT101_XCODE_DEVICE_ID"
  SIGNING_ARGS=(-allowProvisioningUpdates)
fi
BIT101_VALIDATION_RUN_ID="$(uuidgen)"
BIT101_VALIDATION_INPUT_IDENTITY="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" digest \
  "$validation_group")"
export BIT101_VALIDATION_RUN_ID BIT101_VALIDATION_INPUT_IDENTITY
typeset -a retained_result_groups=()
MAC_TEST_SESSION=0
MAC_APP_RESTORE=0
finish_validation() {
  local validation_status=$?
  trap - EXIT ZERR INT TERM
  if [[ "$MAC_TEST_SESSION" == 1 ]]; then
    python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" mac-resume \
      "$HOME/Applications/BIT101-iOS.app" "$MAC_APP_RESTORE" || validation_status=$?
  fi
  export BIT101_VALIDATION_ELAPSED_SECONDS="$(( SECONDS - WORKFLOW_STARTED_SECONDS ))"
  if [[ "$validation_group" == modules && "$BUILD_ONLY" == false ]] && (( validation_status )); then
    python3 "$ROOT_DIR/Scripts/workflow/test_results.py" module-metrics "" \
      "$DERIVED_ROOT/test-metrics.txt" "$ROOT_DIR" "$validation_status" || true
  fi
  if ! $BUILD_ONLY; then
    local workflow_seconds=$(( SECONDS - WORKFLOW_STARTED_SECONDS ))
    if [[ -f "$DERIVED_ROOT/test-metrics.txt" ]]; then
      print -r -- "$validation_group 工作流总耗时：${workflow_seconds} 秒" >> \
        "$DERIVED_ROOT/test-metrics.txt"
    fi
    echo "[测试工作流] ${workflow_seconds} 秒"
  fi
  python3 "$ROOT_DIR/Scripts/validation_evidence.py" record "$validation_group" \
    "$validation_status" "$validation_scope" || validation_status=$?
  if (( ${#retained_result_groups[@]} )); then
    python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" retain-selected \
      "$validation_group" "${retained_result_groups[@]}" || validation_status=$?
  fi
  exit "$validation_status"
}
trap finish_validation EXIT ZERR
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "$MODE" == catalyst && "$BUILD_ONLY" == false ]]; then
  MAC_APP_RESTORE="$(python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" mac-pause \
    "$HOME/Applications/BIT101-iOS.app")"
  MAC_TEST_SESSION=1
fi


if [[ "$MODE" == ui && ${#TEST_SELECTIONS[@]} -gt 0 ]]; then
  echo "[筛选] ${#TEST_SELECTIONS[@]} 项 UI 用例 · 同一批次执行"
fi

mkdir -p "$DERIVED_ROOT"
if ! $BUILD_ONLY; then
  if [[ "$MODE" != modules && "${BIT101_VALIDATION_RESULT_BATCH_HELD:-0}" != 1 ]]; then
    if [[ "$validation_scope" == selected ]]; then
      result_lines="$(python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" \
        begin-selected)"
      retained_result_groups=("${(@f)result_lines}")
      retained_result_groups=("${(@)retained_result_groups:#}")
    else
      result_lines="$(python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" begin-full \
        "$validation_group")"
      retained_result_groups=("${(@f)result_lines}")
      retained_result_groups=("${(@)retained_result_groups:#}")
    fi
  fi
  python3 - "$DERIVED_ROOT/diagnostics" <<'PYDIAGNOSTICS'
from pathlib import Path
import sys
from validation_artifacts import clear_diagnostic_exports

clear_diagnostic_exports(Path(sys.argv[1]))
PYDIAGNOSTICS
  rm -f "$DERIVED_ROOT/test-metrics.txt" "$DERIVED_ROOT/test-failures.txt"
  if [[ "$MODE" == ui ]]; then : > "$DERIVED_ROOT/ui-tests.log"; fi
fi

if [[ "$MODE" == "modules" ]]; then
  if $BUILD_ONLY; then
    echo "[编译] 模块消费者 · macOS 原生 Debug"
    bit101_run_logged "$DERIVED_ROOT/$validation_group.log" "模块编译" \
      xcrun swift test --quiet --skip '.*' --enable-code-coverage \
        --package-path "$ROOT_DIR" \
        --scratch-path "$DERIVED_ROOT" \
        --configuration debug
  else
    echo "[测试] 模块消费者 · macOS 原生 Debug 并行"
    MODULE_FILTER_ARGS=()
    if (( ${#TEST_SELECTIONS[@]} > 0 )); then
      module_filter="$(python3 "$ROOT_DIR/Scripts/workflow/test_results.py" module-filter \
        "${TEST_SELECTIONS[@]}")"
      MODULE_FILTER_ARGS=(--filter "$module_filter")
    fi
    rm -f "$DERIVED_ROOT/module-events.jsonl"
    bit101_run_logged "$DERIVED_ROOT/$validation_group.log" "模块离线测试" \
      xcrun swift test --parallel --enable-code-coverage \
        --event-stream-version 0 --event-stream-output-path "$DERIVED_ROOT/module-events.jsonl" \
        --package-path "$ROOT_DIR" \
        --scratch-path "$DERIVED_ROOT" \
        --configuration debug "${MODULE_FILTER_ARGS[@]}"
    CODECOV_PATH=""
    if [[ "$validation_scope" == full ]] && ! CODECOV_PATH="$(xcrun swift test \
      --show-codecov-path --package-path "$ROOT_DIR" --scratch-path "$DERIVED_ROOT" \
      --configuration debug 2>> "$DERIVED_ROOT/$validation_group.log")"; then
      echo "[失败] 模块覆盖率路径 · $DERIVED_ROOT/$validation_group.log" >&2
      exit 1
    fi
    python3 "$ROOT_DIR/Scripts/workflow/test_results.py" module-metrics "$CODECOV_PATH" \
      "$DERIVED_ROOT/test-metrics.txt" "$ROOT_DIR"
  fi
  exit 0
fi

ui_test_plan() {
  python3 "$ROOT_DIR/Scripts/workflow/test_results.py" ui-plan "$DERIVED_ROOT/Build/Products"
}

run_native_test_batch() {
  local performance_only="$1"
  shift 1
  local only_testing=("$@")
  local log="$DERIVED_ROOT/$validation_group.log"
  local exit_code diagnostics=never test_action=test
  local execution_args=() coverage_args=(-enableCodeCoverage YES ENABLE_CODE_COVERAGE=YES)
  export BIT101_TEST_PERFORMANCE_ONLY="$performance_only"
  if (( performance_only )); then
    coverage_args=(-enableCodeCoverage NO ENABLE_CODE_COVERAGE=NO)
  elif [[ "${validation_scope:-}" == selected ]]; then
    coverage_args=(-enableCodeCoverage NO ENABLE_CODE_COVERAGE=YES)
  fi
  if $BUILD_ONLY; then
    test_action=build-for-testing
  else
    execution_args+=(-resultBundlePath "$RESULT_BUNDLE" -parallel-testing-enabled NO)
    rm -f "$DERIVED_ROOT/Build/ProfileData/"*/*.profdata(N) || return $?
  fi
  local project_args=(-project "$PROJECT" -scheme "$TEST_SCHEME" -configuration Debug \
    -derivedDataPath "$DERIVED_ROOT")
  local target_testing=("${only_testing[@]}")
  if $BUILD_ONLY; then target_testing=(); fi
  if [[ "$BUILD_ONLY" == false ]]; then project_args+=(ONLY_ACTIVE_ARCH=YES); fi
  if [[ "$MODE" == ui && "$BUILD_ONLY" == false ]]; then
    if [[ "$performance_only" != 0 || ( "${BIT101_REUSE_UI_HOST:-0}" != 1 && \
      "${BIT101_REUSE_TEST_HOST:-0}" != 1 ) ]]; then
      if ! bit101_run_logged "$DERIVED_ROOT/ui-tests-build.log" "UI 宿主编译" xcodebuild \
        build-for-testing -quiet \
        "${project_args[@]}" -destination "$TEST_DESTINATION" \
        -enableCodeCoverage YES ENABLE_CODE_COVERAGE=YES \
        ENABLE_TESTABILITY=YES SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES \
        "${target_testing[@]}" "${SIGNING_ARGS[@]}"; then
        return 1
      fi
    fi
    local ui_plan_path
    ui_plan_path="$(ui_test_plan)" || return 1
    project_args=(-xctestrun "$ui_plan_path" -derivedDataPath "$DERIVED_ROOT")
    test_action=test-without-building
  fi
  if [[ "$BUILD_ONLY" == false && "$MODE" != catalyst ]]; then
    bit101_invalidate_restore || return $?
  fi
  if [[ "$BUILD_ONLY" == false ]]; then execution_args+=(-test-timeouts-enabled YES); fi
  local inventory_label="$MODE · 功能覆盖率"
  if (( performance_only )); then inventory_label="$MODE · 性能测量"; fi
  if [[ "${validation_scope:-}" == selected ]]; then \
    inventory_label+=" · 定向复测 · ${#only_testing[@]} 个筛选"; fi
  echo "[$test_action] $inventory_label"
  local verbosity_args=(-quiet)
  if [[ "$MODE" == ui ]]; then
    verbosity_args=()
    export NSUnbufferedIO=YES
  fi
  if bit101_run_logged "$log" "$inventory_label 输出" xcodebuild "$test_action" \
    "${verbosity_args[@]}" \
    "${project_args[@]}" \
    -destination "$TEST_DESTINATION" \
    -collect-test-diagnostics "$diagnostics" \
    "${coverage_args[@]}" \
    ENABLE_TESTABILITY=YES \
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES \
    "${execution_args[@]}" \
    "${target_testing[@]}" \
    "${SIGNING_ARGS[@]}"; then
    exit_code=0
  else
    exit_code=$?
  fi
  return "$exit_code"
}

run_tests() {
  local group="$1"
  local only_testing=("-only-testing:$TEST_BUNDLE")
  local failure_summary exit_code=0 started_at=$SECONDS
  if (( ${#TEST_SELECTIONS[@]} > 0 )); then
    only_testing=()
    local selection
    local resolved_selections
    resolved_selections="$(bit101_xcode_test_selections "$MODE" "${TEST_SELECTIONS[@]}")" || \
      return 64
    for selection in "${(@f)resolved_selections}"; do
      only_testing+=("-only-testing:$TEST_BUNDLE/$selection")
    done
  elif [[ "$group" != "all-tests" && "$group" != "ui-tests" ]]; then
    only_testing=("-only-testing:$TEST_BUNDLE/$group")
  fi

  local performance_testing=() functional_testing=()
  local selected_test performance_suite="$TEST_BUNDLE/MaintenancePerformanceTests"
  if [[ "$MODE" == ui ]]; then performance_suite="$TEST_BUNDLE/MaintenancePerformanceUITests"; fi
  if ! $BUILD_ONLY && (( ${#only_testing[@]} == 1 )) \
    && [[ "${only_testing[1]}" == "-only-testing:$TEST_BUNDLE" ]]; then
    local smoke_skips=()
    if [[ "$TEST_BUNDLE" == "BIT101-iOSTests" ]]; then
      local smoke_suites smoke_suite
      smoke_suites="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" smoke-suites)"
      for smoke_suite in "${(@f)smoke_suites}"; do
        if [[ -n "$smoke_suite" ]]; then
          smoke_skips+=("-skip-testing:$TEST_BUNDLE/$smoke_suite")
        fi
      done
    fi
    performance_testing=("-only-testing:$performance_suite")
    functional_testing=("${only_testing[@]}" "-skip-testing:$performance_suite" "${smoke_skips[@]}")
  else
    for selected_test in "${only_testing[@]}"; do
      case "$selected_test" in
        */MaintenancePerformanceTests|*/MaintenancePerformanceTests/*|\
        */MaintenancePerformanceUITests|*/MaintenancePerformanceUITests/*)
          performance_testing+=("$selected_test") ;;
        *) functional_testing+=("$selected_test") ;;
      esac
    done
  fi
  if ! $BUILD_ONLY && (( ${#performance_testing[@]} && ${#functional_testing[@]} )); then
    if run_native_test_batch 1 "${performance_testing[@]}"; then :
    else exit_code=$?; fi
    python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" stage-native-performance || \
      return $?
    if run_native_test_batch 0 "${functional_testing[@]}"; then :
    else exit_code=$?; fi
    python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" merge-native-performance || \
      return $?
    export BIT101_TEST_PERFORMANCE_ONLY=0
  else
    local performance_only=0
    if ! $BUILD_ONLY && (( ${#performance_testing[@]} )); then performance_only=1; fi
    if run_native_test_batch "$performance_only" "${only_testing[@]}"; then :
    else exit_code=$?; fi
  fi
  TEST_DURATION_SECONDS=$(( SECONDS - started_at ))

  if (( exit_code != 0 )) && ! $BUILD_ONLY; then
    echo "测试执行失败：$MODE / $group；以下为失败摘要。" >&2
    failure_summary="$(python3 "$ROOT_DIR/Scripts/workflow/test_results.py" failures \
      "$RESULT_BUNDLE")"
    if [[ -n "$failure_summary" ]]; then
      printf '%s\n' "$failure_summary" > "$DERIVED_ROOT/test-failures.txt"
      if (( ${#${(f)failure_summary}} <= 40 )); then
        print -r -- "$failure_summary"
      else
        echo "失败摘要共 ${#${(f)failure_summary}} 行 · $DERIVED_ROOT/test-failures.txt"
      fi
    fi
  fi

  if (( exit_code != 0 )); then
    if ! $BUILD_ONLY; then record_metrics; fi
    exit 1
  fi
}

record_metrics() {
  python3 "$ROOT_DIR/Scripts/workflow/test_results.py" native-metrics "$RESULT_BUNDLE" \
    "$DERIVED_ROOT/test-metrics.txt" "$MODE" "$TEST_DURATION_SECONDS" \
    "${BIT101_XCODE_DEVICE_ID:-}" "$ROOT_DIR"
}

case "$MODE" in
  network-smoke)
    export BIT101_NETWORK_SMOKE_ISOLATED=1
    export TEST_RUNNER_BIT101_NETWORK_SMOKE_ISOLATED=1
    run_tests NetworkSmokeRegressionTests
    ;;
  all)
    run_tests all-tests
    ;;
  schedule)
    run_tests ExtendedSchedulePolicyTests
    ;;
  infrastructure)
    run_tests NetworkDiagnosticSupportTests
    ;;
  login)
    run_tests ExtendedLoginTests
    ;;
  extensions)
    run_tests ExternalScheduleInfrastructureTests
    ;;
  ui)
    run_tests ui-tests
    ;;
  catalyst)
    run_tests all-tests
    ;;
esac

if $BUILD_ONLY; then
  if [[ "$MODE" == all ]]; then ui_test_plan >/dev/null; fi
  echo "测试宿主编译完成，可通过同一入口批量执行用例。"
else
  record_metrics
fi
