#!/bin/zsh

record_result() {
  python3 - "$SUMMARY_PATH" "$RESULT_BUNDLE" "$1" "$2" "$3" <<'PY'
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

from swift_scope_facts import file_lock, normalized_test_id

report_path, bundle, stage, process_status, log_path = sys.argv[1:]
exit_code = int(process_status)
row = {
    "stage": stage,
    "exitCode": exit_code,
    "runID": os.environ.get("BIT101_VALIDATION_RUN_ID", ""),
}
generated_bundle = None
if stage in {"testCleanup", "testMacReceiveAndRestore", "testMacCleanup"}:
    host = "Phone" if stage == "testCleanup" else "Mac"
    bundles = list((Path(log_path).parent / host / "Logs/Test").glob("*.xcresult"))
    if stage == "testMacCleanup":
        bundles = [path for path in bundles if path.name != "test-results.xcresult"]
    bundle = str(bundles[0]) if len(bundles) == 1 else ""
    generated_bundle = bundles[0] if len(bundles) == 1 else None
if bundle and Path(bundle).is_dir():
    result = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle],
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        summary = json.loads(result.stdout)
        for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests", "testFailures"):
            row[key] = summary.get(key, [] if key == "testFailures" else 0)
        if summary.get("failedTests", 0) > 0:
            row["exitCode"] = exit_code or 1
        result = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle],
            capture_output=True,
            text=True,
        )
        if result.returncode == 0:
            tree = json.loads(result.stdout)
            executed = set()

            def visit(value):
                if isinstance(value, dict):
                    if value.get("nodeType") == "Test Case":
                        executed.add(normalized_test_id(value["nodeIdentifier"]))
                    for child in value.values():
                        visit(child)
                elif isinstance(value, list):
                    for child in value:
                        visit(child)

            visit(tree)
            row["executedTests"] = sorted(executed)
if generated_bundle is not None and row["exitCode"] == 0:
    shutil.rmtree(generated_bundle, ignore_errors=True)
row["recordedAt"] = datetime.now(timezone.utc).isoformat()
path = Path(report_path)
with file_lock(path=path):
    report = json.loads(path.read_text()) if path.is_file() else {"stages": []}
    report["validatedDomains"] = ["score-kvs", "schedule-cloudkit"]
    report["cloudKitEnvironment"] = "Production"
    report["runID"] = os.environ.get("BIT101_VALIDATION_RUN_ID", "")
    if stage == "testCleanup":
        report["cleanup"] = row
    elif stage == "testMacCleanup":
        report["macCleanup"] = row
    else:
        report["stages"].append(row)
    path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
raise SystemExit(row["exitCode"])
PY
}

run_phone_test() {
  local method="$1"
  if [[ "$method" == testCleanup ]]; then PHONE_CLEANUP_ATTEMPTED=true; fi
  local log="$DERIVED_ROOT/$method.log"
  local result_args=()
  local test_status=0
  rm -rf "$DERIVED_ROOT/Phone/Logs/Test"
  if [[ "$method" != "testCleanup" ]]; then
    rm -rf "$RESULT_BUNDLE"
    result_args=(-resultBundlePath "$RESULT_BUNDLE")
  fi
  bit101_run_logged "$log" "$method" xcodebuild test-without-building "${common_args[@]}" \
    -test-timeouts-enabled YES \
    -destination "platform=iOS,id=$DEVICE_ID" -derivedDataPath "$DERIVED_ROOT/Phone" \
    "${result_args[@]}" "-only-testing:$TEST_CLASS/$method" || test_status=$?
  record_result "$method" "$test_status" "$log"
}

run_mac_cleanup() {
  MAC_CLEANUP_ATTEMPTED=true
  local log="$DERIVED_ROOT/mac-cleanup.log"
  local test_status=0
  python3 - "$DERIVED_ROOT/Mac/Logs/Test" <<'PYCLEANLOGS'
from pathlib import Path
import shutil
import sys

for path in Path(sys.argv[1]).glob("*.xcresult"):
    if path.name != "test-results.xcresult":
        shutil.rmtree(path)
PYCLEANLOGS
  bit101_run_logged "$log" "Mac 本地验收清理" xcodebuild test "${common_args[@]}" \
    -test-timeouts-enabled YES -destination 'platform=macOS,variant=Mac Catalyst' \
    -derivedDataPath "$DERIVED_ROOT/Mac" ONLY_ACTIVE_ARCH=YES \
    "-only-testing:$TEST_CLASS/testMacCleanup" || test_status=$?
  record_result testMacCleanup "$test_status" "$log"
}
