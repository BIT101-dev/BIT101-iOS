#!/bin/zsh
if [[ -z "${ZSH_EXECUTION_STRING:-}" ]]; then
  exec zsh -c "$(<"$0")" "$0" "$@"
fi
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/BIT101-iOS.xcodeproj"
DERIVED_DATA="$ROOT_DIR/build/DeviceInstall"
RESTORE_LOG="$ROOT_DIR/.build/extended-automation/restore.log"
source "$ROOT_DIR/Scripts/script-support.sh"

ACTION="${1:-install}"
case "$ACTION" in
  install-archive)
    if [[ $# -lt 2 || $# -gt 3 || ( $# -eq 3 && "$3" != --clean ) ]]; then
      echo "用法：Scripts/build-install-device.sh install-archive <归档路径> [--clean]" >&2
      exit 64
    fi
    ;;
  *)
    if [[ $# -gt 1 ]]; then
      echo \
        "用法：Scripts/build-install-device.sh [操作]；运行 --help 查看操作列表。" >&2
      exit 64
    fi
    ;;
esac
case "$ACTION" in
  -h|--help)
    echo "Scripts/build-install-device.sh              自动选机、构建、安装并启动"
    echo "Scripts/build-install-device.sh build        编译 iOS App 与扩展"
    echo "Scripts/build-install-device.sh archive      编译正式归档及 dSYM"
    echo "Scripts/build-install-device.sh archive-signed 归档并签名，供 App Store 导出"
    echo \
      "Scripts/build-install-device.sh install-archive <归档路径> [--clean] 安装并启动归档；--clean 先卸载现有 App"
    echo "Scripts/build-install-device.sh mac          构建并安装到本机 Mac"
    echo "Scripts/build-install-device.sh screenshot   真机截图"
    echo "Scripts/build-install-device.sh info         真机连接与密码要求"
    echo "Scripts/build-install-device.sh toolchain    核对 Xcode 工具链版本"
    exit 0
    ;;
  install|install-archive|build|archive|archive-signed|mac|screenshot|info|toolchain) ;;
  *) echo \
    "操作：build、archive、archive-signed、install-archive、mac、screenshot、info、toolchain；直接运行自动装机。" >&2; \
    exit 64 ;;
esac

if [[ "$ACTION" == toolchain ]]; then
  version="$(xcodebuild -version)"
  printf '%s\n' "$version"
  grep -Eq '^Xcode (2[7-9]|[3-9][0-9]|[1-9][0-9]{2,})\.' <<<"$version"
  exit 0
fi

if [[ "$ACTION" == screenshot || "$ACTION" == info ]]; then
  if [[ "$ACTION" == screenshot ]]; then bit101_acquire_workflow_lock "$0" "$@"; fi
  bit101_require_device || exit 1
  if [[ "$ACTION" == screenshot ]]; then
    mkdir -p "$ROOT_DIR/.build"
    xcrun devicectl device capture screenshot --device "$BIT101_DEVICETCL_DEVICE_ID" \
      --destination "$ROOT_DIR/.build/screenshot.png" --quiet
    echo "截图已保存：$ROOT_DIR/.build/screenshot.png"
  else
    connection="无线"
    if [[ "$BIT101_DEVICE_TRANSPORT" == wired ]]; then connection="USB"; fi
    lock_state="$(xcrun devicectl device info lockState --device "$BIT101_DEVICETCL_DEVICE_ID" \
      --quiet --json-output /dev/stdout)" || {
      connection_exit=$?
      echo "$BIT101_DEVICE_NAME 的开发连接建立失败；请解锁设备后重试，具体错误见上方。" >&2
      exit "$connection_exit"
    }
    printf '%s' "$lock_state" |
      python3 -c 'import json, sys

state = json.load(sys.stdin)["result"]
required = state.get("passcodeRequired")
description = "开发工具尚未提供密码状态"
if required is True:
    description = "需要输入锁屏密码，请解锁设备"
elif required is False:
    description = "当前未要求输入密码"
print(f"真机连接：{sys.argv[1]} · {sys.argv[2]}")
print("设备要求：" + description)' \
      "$BIT101_DEVICE_NAME" "$connection"
  fi
  exit 0
fi

if [[ "$ACTION" == install || "$ACTION" == mac || "$ACTION" == install-archive ]]; then
  bit101_acquire_workflow_lock "$0" "$@"
else
  bit101_acquire_artifact_lock "$0" "$@"
fi
if [[ "$ACTION" == install-archive ]]; then
  APP_PATH="${2:A}/Products/Applications/BIT101-iOS.app"
  if [[ ! -f "$APP_PATH/Info.plist" || ! -f "$APP_PATH/embedded.mobileprovision" ]]; then
    echo "请提供包含已签名 BIT101-iOS App 的归档。" >&2
    exit 64
  fi
  APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "$APP_PATH/Info.plist")"
  APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Info.plist")"
  python3 "$ROOT_DIR/Scripts/workflow/validation_artifacts.py" --app-size "$APP_PATH"
  bit101_require_device || exit 1
  bit101_invalidate_restore
  if [[ "${3:-}" == --clean ]]; then
    xcrun devicectl device uninstall app --device "$BIT101_DEVICETCL_DEVICE_ID" \
      BIT101-dev.BIT101-iOS --quiet
  fi
  xcrun devicectl device install app --device "$BIT101_DEVICETCL_DEVICE_ID" "$APP_PATH" --quiet
  xcrun devicectl device process launch --device "$BIT101_DEVICETCL_DEVICE_ID" \
    --terminate-existing \
    BIT101-dev.BIT101-iOS --quiet
  echo "归档 App 已安装并启动：$APP_VERSION ($APP_BUILD) · $BIT101_DEVICE_NAME"
  exit 0
fi
if [[ "$ACTION" == install ]]; then
  bit101_require_device || exit 1
  BIT101_VALIDATION_INPUT_IDENTITY="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" digest \
    restore)"
  BIT101_VALIDATION_RUN_ID="$(uuidgen)"
  export BIT101_VALIDATION_INPUT_IDENTITY BIT101_VALIDATION_RUN_ID
  finish_install() {
    local install_status=$?
    trap - EXIT
    python3 "$ROOT_DIR/Scripts/validation_evidence.py" record restore "$install_status" || \
      install_status=$?
    exit "$install_status"
  }
  trap finish_install EXIT
fi
if [[ "$ACTION" == mac ]]; then
  MAC_INPUT_DIGEST="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" digest catalyst)"
  MAC_RUN_ID="$(uuidgen)"
  MAC_DOCUMENTS="$HOME/Documents"
  MAC_READINESS="$MAC_DOCUMENTS/restore-readiness.json"
  mkdir -p "$DERIVED_DATA"
  bit101_run_logged "$DERIVED_DATA/build.log" "Catalyst Release 编译" xcodebuild build \
    -quiet \
    -project "$PROJECT" \
    -scheme BIT101-iOS \
    -configuration Release \
    -destination "platform=macOS,variant=Mac Catalyst" \
    -derivedDataPath "$DERIVED_DATA" \
    ONLY_ACTIVE_ARCH=YES \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS= \
    "BIT101_RESTORE_INPUT_DIGEST=$MAC_INPUT_DIGEST" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration

  APP_PATH="$DERIVED_DATA/Build/Products/Release-maccatalyst/BIT101-iOS.app"
  python3 "$ROOT_DIR/Scripts/workflow/validation_artifacts.py" --app-size "$APP_PATH"
  INSTALL_PATH="$HOME/Applications/BIT101-iOS.app"
  python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" mac-pause "$INSTALL_PATH" >/dev/null
  mkdir -p "$HOME/Applications"
  bit101_install_mac_app "$APP_PATH" "$INSTALL_PATH"
  open -n "$INSTALL_PATH" --args --restore-run-id "$MAC_RUN_ID"
  mkdir -p "${RESTORE_LOG:h}"
  mac_deadline=$(( SECONDS + 60 ))
  while (( SECONDS < mac_deadline )); do
    if python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" mac-ready "$INSTALL_PATH" \
      "$MAC_READINESS" "$MAC_RUN_ID" "$MAC_INPUT_DIGEST" > "$RESTORE_LOG" 2>&1; then
      python3 "$ROOT_DIR/Scripts/workflow/validation_artifacts.py" --disk-usage "$INSTALL_PATH"
      echo "Catalyst 初始化与活跃进程已确认：$INSTALL_PATH"
      exit 0
    fi
    sleep 0.2
  done
  echo "Catalyst 就绪验收超时 · $RESTORE_LOG" >&2
  python3 "$ROOT_DIR/Scripts/workflow/command_output.py" show-log "$RESTORE_LOG" true >&2
  exit 1
fi

BUILD_OVERRIDES=()
if [[ "$ACTION" == install ]]; then
  BUILD_OVERRIDES+=("BIT101_RESTORE_INPUT_DIGEST=$BIT101_VALIDATION_INPUT_IDENTITY")
  rm -f "$DERIVED_DATA/restore-readiness.json" "$DERIVED_DATA/restore-process.json"
fi
BUILD_ACTION=build
if [[ "$ACTION" == build || "$ACTION" == archive || "$ACTION" == archive-signed ]]; then
  BUILD_DESTINATION="generic/platform=iOS"
  if [[ "$ACTION" != archive-signed ]]; then BUILD_OVERRIDES=(CODE_SIGNING_ALLOWED=NO); fi
else
  bit101_require_device || exit 1
  BUILD_DESTINATION="platform=iOS,id=$BIT101_XCODE_DEVICE_ID"
fi
if [[ "$ACTION" == archive || "$ACTION" == archive-signed ]]; then
  BUILD_ACTION=archive
  BUILD_OVERRIDES+=(-archivePath "$DERIVED_DATA/BIT101-iOS.xcarchive")
  BIT101_VALIDATION_INPUT_IDENTITY="$(python3 "$ROOT_DIR/Scripts/validation_evidence.py" digest \
    build-archive)"
  BIT101_VALIDATION_RUN_ID="$(uuidgen)"
  export BIT101_VALIDATION_INPUT_IDENTITY BIT101_VALIDATION_RUN_ID
  BUILD_OVERRIDES+=("BIT101_ARCHIVE_INPUT_DIGEST=$BIT101_VALIDATION_INPUT_IDENTITY" \
    "BIT101_ARCHIVE_RUN_ID=$BIT101_VALIDATION_RUN_ID")
  rm -rf "$DERIVED_DATA/BIT101-iOS.xcarchive"
  finish_archive() {
    local archive_status=$?
    trap - EXIT
    python3 "$ROOT_DIR/Scripts/validation_evidence.py" record build-archive "$archive_status" || \
      archive_status=$?
    exit "$archive_status"
  }
  trap finish_archive EXIT
fi

mkdir -p "$DERIVED_DATA"
bit101_run_logged "$DERIVED_DATA/build.log" "iOS Release 编译" xcodebuild "$BUILD_ACTION" \
  -quiet \
  -project "$PROJECT" \
  -scheme BIT101-iOS \
  -configuration Release \
  -destination "$BUILD_DESTINATION" \
  -derivedDataPath "$DERIVED_DATA" \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS= \
  "${BUILD_OVERRIDES[@]}" \
    -allowProvisioningUpdates

APP_PATH="$DERIVED_DATA/Build/Products/Release-iphoneos/BIT101-iOS.app"
if [[ "$ACTION" == archive || "$ACTION" == archive-signed ]]; then
  APP_PATH="$DERIVED_DATA/BIT101-iOS.xcarchive/Products/Applications/BIT101-iOS.app"
fi
python3 "$ROOT_DIR/Scripts/workflow/validation_artifacts.py" --app-size "$APP_PATH"
if [[ "$ACTION" == build || "$ACTION" == archive || "$ACTION" == archive-signed ]]; then
  exit 0
fi

bit101_invalidate_restore
xcrun devicectl device install app \
  --device "$BIT101_DEVICETCL_DEVICE_ID" \
  "$APP_PATH" >/dev/null
xcrun devicectl device process launch \
  --device "$BIT101_DEVICETCL_DEVICE_ID" --terminate-existing \
  BIT101-dev.BIT101-iOS -- --restore-run-id "$BIT101_VALIDATION_RUN_ID" >/dev/null
restore_deadline=$(( SECONDS + 60 ))
mkdir -p "${RESTORE_LOG:h}"
while (( SECONDS < restore_deadline )); do
  if xcrun devicectl device copy from --device "$BIT101_DEVICETCL_DEVICE_ID" \
      --domain-type appDataContainer --domain-identifier BIT101-dev.BIT101-iOS \
      --source Documents/restore-readiness.json --destination \
        "$DERIVED_DATA/restore-readiness.json" > "$RESTORE_LOG" 2>&1; then
    if xcrun devicectl device info processes --device "$BIT101_DEVICETCL_DEVICE_ID" \
        --quiet --json-output "$DERIVED_DATA/restore-process.json" >> "$RESTORE_LOG" 2>&1; then
      if python3 "$ROOT_DIR/Scripts/workflow/validation_restore.py" "$BIT101_VALIDATION_RUN_ID" \
        "$BIT101_VALIDATION_INPUT_IDENTITY" >> "$RESTORE_LOG" 2>&1; then
        echo "iOS Release 初始化与活跃进程已确认：$BIT101_DEVICE_NAME"
        exit 0
      fi
    fi
  fi
  sleep 0.2
done
echo "正式 App 就绪验收超时 · $RESTORE_LOG" >&2
python3 "$ROOT_DIR/Scripts/workflow/command_output.py" show-log "$RESTORE_LOG" true >&2
exit 1
