#!/bin/zsh
set -euo pipefail

all_group_names=(swift-parse shell-parse python-parse worker-parse dependency-audit \
  module-boundary git-diff docs checkers)
requested_groups=()
self_tests_requested=0

for argument in "$@"; do
  case "$argument" in
    --help|-h)
      print -r -- "用法：Scripts/run-static-audit.sh [--self-test] [分组...]"
      print -r -- "运行 Swift、架构、界面、脚本、文档和依赖静态检查。"
      print -r -- "分组：${(j:, :)all_group_names}, artifact-hygiene"
      print -r -- "默认记录完整静态检查；显式分组执行定向检查，例如 docs、python-parse、checkers。"
      exit 0
      ;;
    --self-test) self_tests_requested=1 ;;
    prepare)
      [[ $# -eq 1 ]] || { print -u2 -- "用法：Scripts/run-static-audit.sh [--help]"; exit 64; }
      ;;
    *)
      if (( ${all_group_names[(Ie)$argument]} == 0 )) && [[ "$argument" != artifact-hygiene ]]; then
        print -u2 -- "用法：Scripts/run-static-audit.sh [--self-test] [分组...]；分组见 --help。"
        exit 64
      fi
      if (( ${requested_groups[(Ie)$argument]} == 0 )); then requested_groups+=("$argument"); fi
      ;;
  esac
done

full_audit=1
if (( ${#requested_groups} )); then full_audit=0; fi
if (( ! full_audit )) && [[ "${GITHUB_ACTIONS:-false}" == true || \
  "${BIT101_RELEASE_CHECK:-false}" == true ]]; then
  print -u2 -- "CI 与发布验收采用默认完整静态检查入口。"
  exit 64
fi

run_artifacts=$full_audit
if (( ${requested_groups[(Ie)artifact-hygiene]} )); then run_artifacts=1; fi

group_names=("${all_group_names[@]}")
if (( ! full_audit )); then
  selected_names=()
  for name in "${all_group_names[@]}"; do
    if (( ${requested_groups[(Ie)$name]} )); then selected_names+=("$name"); fi
  done
  group_names=("${selected_names[@]}")
fi

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT_DIR/Scripts/script-support.sh"

need_artifact_lock=0
if (( run_artifacts || ${group_names[(Ie)swift-parse]} || \
  ${group_names[(Ie)module-boundary]} || ${group_names[(Ie)checkers]} )); then
  need_artifact_lock=1
fi
if (( need_artifact_lock )) && [[ "${BIT101_EXTENDED_TESTS_LOCK_HELD:-0}" != 1 || \
  "${BIT101_STATIC_AUDIT_LOCK_HELD:-0}" != 1 ]]; then
  exec python3 "$ROOT_DIR/Scripts/workflow/workflow_processes.py" acquire-locks \
    "$ROOT_DIR/.build/extended-automation.lock" BIT101_EXTENDED_TESTS_LOCK_HELD \
    "$ROOT_DIR/.build/static-audit/audit.lock" BIT101_STATIC_AUDIT_LOCK_HELD \
    -- "$0" "$@"
elif (( ! need_artifact_lock )); then
  bit101_acquire_script_lock "$ROOT_DIR/.build/static-audit/audit.lock" \
    BIT101_STATIC_AUDIT_LOCK_HELD "$0" "$@"
fi

LOG_DIR="$ROOT_DIR/.build/static-audit"
if [[ "${1:-}" == prepare && $# -eq 1 ]]; then
  python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" recover-batch
  python3 "$ROOT_DIR/Scripts/workflow/validation_artifacts.py" "$ROOT_DIR"
  exit 0
fi

run_self_tests=0
if (( self_tests_requested )) || [[ "${GITHUB_ACTIONS:-false}" == true || \
  "${BIT101_RELEASE_CHECK:-false}" == true ]]; then
  run_self_tests=1
fi

AUDIT_STARTED=$SECONDS
bg_pids=()
bg_names=()
BIT101_VALIDATION_STARTED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
export BIT101_VALIDATION_STARTED_AT

finish_audit() {
  local audit_status=$?
  trap - EXIT
  trap '' INT TERM
  for pid in "${bg_pids[@]}"; do
    if (( pid > 0 )); then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; \
      fi
  done
  local record_status=0
  if (( full_audit )); then
    export BIT101_VALIDATION_ELAPSED_SECONDS="$(( SECONDS - AUDIT_STARTED ))"
    python3 "$ROOT_DIR/Scripts/validation_evidence.py" record audit "$audit_status" || \
      record_status=$?
  fi
  if (( audit_status == 0 )); then audit_status=$record_status; fi
  if (( audit_status == 0 )); then
    if (( full_audit )); then echo "静态检查通过 · 10 组 · $(( SECONDS - AUDIT_STARTED )) 秒"
    else echo "定向静态检查通过 · ${(j:, :)requested_groups} · $(( SECONDS - AUDIT_STARTED )) 秒"; fi
  fi
  exit "$audit_status"
}
trap finish_audit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if (( ${group_names[(Ie)checkers]} )); then
  rm -f "$ROOT_DIR/.build/"{code-quality-report,ui-consistency-report,explanatory-text-report}.txt
fi

SWIFT_FRONTEND=""
if (( ${group_names[(Ie)swift-parse]} || ${group_names[(Ie)module-boundary]} || \
  ${group_names[(Ie)checkers]} )); then
  SWIFT_FRONTEND="$(xcrun --find swift-frontend 2>/dev/null || true)"
  if [[ -z "$SWIFT_FRONTEND" || ! -x "$SWIFT_FRONTEND" ]]; then
    echo "[失败] 找不到可用的 swift-frontend；请检查当前 Xcode 工具链" >&2
    exit 1
  fi
fi

if (( full_audit )) && [[ "${BIT101_AUDIT_ARTIFACTS_PREPARED:-0}" != 1 ]]; then
  python3 "$ROOT_DIR/Scripts/workflow/validation_performance.py" recover-batch
fi
if (( full_audit )); then
  BIT101_VALIDATION_INPUT_IDENTITY="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" digest \
    audit)"
  BIT101_VALIDATION_RUN_ID="$(uuidgen)"
  export BIT101_VALIDATION_INPUT_IDENTITY BIT101_VALIDATION_RUN_ID
fi

mkdir -p "$LOG_DIR"
if (( full_audit )); then rm -f "$LOG_DIR"/*.log(N)
else
  for name in "${group_names[@]}"; do rm -f "$LOG_DIR/$name.log"; done
fi
if [[ "${BIT101_AUDIT_BACKGROUND:-0}" == 1 ]]; then
  python3 -c 'import os

os.nice(10)' || true
fi

swift_parse() {
  local parse_jobs=6
  if [[ "${BIT101_AUDIT_BACKGROUND:-0}" == 1 ]]; then parse_jobs=2; fi
  find "$ROOT_DIR/Modules" "$ROOT_DIR/BIT101-iOS" "$ROOT_DIR/BIT101ScheduleWidgets" \
    "$ROOT_DIR/BIT101Watch" "$ROOT_DIR/BIT101WatchWidgets" "$ROOT_DIR/BIT101-iOSTests" \
    "$ROOT_DIR/BIT101-iOSUITests" "$ROOT_DIR/ModuleTests" -type f -name '*.swift' -print0 \
    | xargs -0 -n 80 -P "$parse_jobs" "$SWIFT_FRONTEND" -frontend -parse -D DEBUG || return 1
  local -a conditional_files=("${(@f)$(grep -rl '#if' \
    "$ROOT_DIR/Modules" "$ROOT_DIR/BIT101-iOS" "$ROOT_DIR/BIT101ScheduleWidgets" \
    "$ROOT_DIR/BIT101Watch" "$ROOT_DIR/BIT101WatchWidgets" --include='*.swift' || true)}")
  conditional_files=("${(@)conditional_files:#}")
  if (( ${#conditional_files} > 0 )); then
    "$SWIFT_FRONTEND" -frontend -parse "${conditional_files[@]}"
  fi
}

worker_parse() {
  find "$ROOT_DIR/Cloudflare" \
    \( -name node_modules -o -name .wrangler -o -name .git \) -prune -o \
    -type f -name '*.js' -print0 \
    | xargs -0 -n 1 -P 4 node --check
}

dependency_audit() {
  (cd "$ROOT_DIR/Cloudflare/EmergencyUpdateWorker" && npm audit --audit-level=high \
    --fetch-retries=0 --fetch-timeout=30000)
}

git_check() {
  git -C "$ROOT_DIR" diff --check || return 1
  git -C "$ROOT_DIR" diff --cached --check
}

artifact_hygiene() {
  python3 "$ROOT_DIR/Scripts/workflow/validation_artifacts.py" "$ROOT_DIR"
}

failed_groups=()
export BIT101_SOURCE_FACTS_CACHE="$LOG_DIR/source-facts.sqlite"
rm -f "$LOG_DIR/source-facts.json"

if (( run_artifacts )) && [[ "${BIT101_AUDIT_ARTIFACTS_PREPARED:-0}" != 1 ]]; then
  bit101_run_audit_group artifact-hygiene artifact_hygiene || failed_groups+=(artifact-hygiene)
fi

start_bg_group() {
  local name="$1" fn="$2"
  (bit101_run_audit_group "$name" "$fn") &
  bg_pids+=($!)
  bg_names+=("$name")
}

python_groups=()
for name in "${group_names[@]}"; do
  case "$name" in
    swift-parse) start_bg_group swift-parse swift_parse ;;
    worker-parse) start_bg_group worker-parse worker_parse ;;
    dependency-audit) start_bg_group dependency-audit dependency_audit ;;
    git-diff) start_bg_group git-diff git_check ;;
    shell-parse) python_groups+=(shell-parse) ;;
    python-parse) python_groups+=(python-parse) ;;
    docs) python_groups+=(docs versions) ;;
    module-boundary) python_groups+=(module-boundary) ;;
    checkers) python_groups+=(checkers) ;;
  esac
done

if (( ${#python_groups} > 0 )); then
  runner_args=()
  if (( run_self_tests )); then runner_args+=(--self-test); fi
  if [[ -n "${BIT101_VERSION_BASE_REF:-}" ]]; then
    runner_args+=(--compare-git-ref "$BIT101_VERSION_BASE_REF")
  fi
  if [[ "${BIT101_RELEASE_CHECK:-false}" == "true" ]]; then
    runner_args+=(--check-app-store)
  fi
  if [[ "${GITHUB_REF:-}" == refs/tags/* ]]; then
    runner_args+=(--release-tag "${GITHUB_REF#refs/tags/}")
  fi
  runner_log="$LOG_DIR/checkers.log"
  if ! python3 "$ROOT_DIR/Scripts/checks/audit_runner.py" "${runner_args[@]}" \
    "${python_groups[@]}" > "$runner_log" 2>&1; then
    bit101_show_audit_log "$runner_log" true
    failed_groups+=(python-checks)
  elif (( ${python_groups[(Ie)checkers]} )); then
    bit101_show_audit_log "$runner_log" false
  fi
fi

for (( i = 1; i <= ${#bg_pids}; i++ )); do
  pid=$bg_pids[$i]
  bg_status=0
  wait "$pid" || bg_status=$?
  bg_pids[$i]=0
  if (( bg_status != 0 )); then
    failed_groups+=("$bg_names[$i]")
  fi
done

if (( ${#failed_groups[@]} > 0 )); then
  printf '[失败汇总] %s\n' "${(j:, :)failed_groups}" >&2
  exit 1
fi
exit 0
