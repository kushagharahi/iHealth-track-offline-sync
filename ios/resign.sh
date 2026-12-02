#!/usr/bin/env bash
# Wireless Xcode Personal-Team Re-Signing Script for BPTrack
# Designed to be triggered automatically from an iPhone Shortcut ("Run Script over SSH").
#
# Usage:
#   ./resign.sh                 # Skips in <0.1s if already refreshed within the last 5 days
#   ./resign.sh --force         # Forces an immediate wireless rebuild + reinstall
#   ./resign.sh --device "Name" # Explicitly target a specific iPhone name or CoreDevice UUID

set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_PATH="${SCRIPT_DIR}/BPTrack.xcodeproj"
DERIVED_DATA="${SCRIPT_DIR}/.build"
STAMP_FILE="${HOME}/.bptrack_last_resign"
COOLDOWN_DAYS=5

FORCE=0
TARGET_DEVICE="${BPTRACK_DEVICE:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force|-f)
      FORCE=1
      shift
      ;;
    --device|-d)
      TARGET_DEVICE="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

# 1. Fast cooldown exit so a daily Shortcut automation costs ~0s unless >=5 days elapsed
if [[ "$FORCE" -eq 0 && -f "$STAMP_FILE" ]]; then
  LAST_TS="$(cat "$STAMP_FILE" 2>/dev/null || echo 0)"
  NOW_TS="$(date +%s)"
  ELAPSED=$(( NOW_TS - LAST_TS ))
  MIN_SECONDS=$(( COOLDOWN_DAYS * 86400 ))
  if (( ELAPSED < MIN_SECONDS )); then
    DAYS_AGO=$(( ELAPSED / 86400 ))
    echo "BPTrack certificate is still fresh (refreshed ${DAYS_AGO}d ago; threshold=${COOLDOWN_DAYS}d)."
    exit 0
  fi
fi

# Auto-resolve DEVELOPER_DIR if Xcode was installed via Xcodes (e.g. /Applications/Xcode-27.2.0.app)
if ! xcodebuild -version >/dev/null 2>&1; then
  LATEST_XCODE="$(ls -1d /Applications/Xcode*.app/Contents/Developer 2>/dev/null | sort -V | tail -n 1 || true)"
  if [[ -n "$LATEST_XCODE" ]]; then
    export DEVELOPER_DIR="$LATEST_XCODE"
  fi
fi

if ! command -v xcodebuild >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
  echo "Error: Full Xcode is not active. Run: sudo xcode-select -s /Applications/Xcode*.app/Contents/Developer" >&2
  exit 1
fi

# 2. Auto-discover paired iPhone (wireless or USB) if --device / BPTRACK_DEVICE wasn't passed
if [[ -z "$TARGET_DEVICE" ]]; then
  JSON_TMP="$(mktemp)"
  trap 'rm -f "$JSON_TMP"' EXIT
  xcrun devicectl list devices --json-output "$JSON_TMP" >/dev/null 2>&1 || true

  TARGET_DEVICE="$(python3 - "$JSON_TMP" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    devices = data.get("result", {}).get("devices", [])
    for d in devices:
        hw = d.get("hardwareProperties", {})
        conn = d.get("connectionProperties", {})
        platform = hw.get("platform", "")
        pairing = conn.get("pairingState", "")
        tunnel = conn.get("tunnelState", "")
        if platform == "iOS" and pairing == "paired" and tunnel != "unavailable":
            # Prefer CoreDevice identifier or udid
            print(hw.get("udid") or d.get("identifier") or d.get("deviceProperties", {}).get("name", ""))
            break
except Exception:
    pass
PY
)"
fi

if [[ -z "$TARGET_DEVICE" ]]; then
  echo "No paired/reachable iPhone found on local network. Ensure iPhone is unlocked and on the same Wi-Fi." >&2
  exit 1
fi

echo "Refreshing BPTrack on device [${TARGET_DEVICE}]..."

# 3. Incremental build & re-sign (refreshes the 7-day Personal Team provisioning profile)
xcodebuild \
  -project "$PROJECT_PATH" \
  -scheme "BPTrack" \
  -configuration Debug \
  -destination "platform=iOS,id=${TARGET_DEVICE}" \
  -derivedDataPath "$DERIVED_DATA" \
  -allowProvisioningUpdates \
  build \
  | tail -n 5

APP_BUNDLE="${DERIVED_DATA}/Build/Products/Debug-iphoneos/BPTrack.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: Built app bundle not found at ${APP_BUNDLE}" >&2
  exit 1
fi

# 4. Install wirelessly over existing app (preserves all app data, paired cuff UUID, and HealthKit auth)
xcrun devicectl device install app \
  --device "$TARGET_DEVICE" \
  "$APP_BUNDLE"

date +%s > "$STAMP_FILE"
echo "✅ BPTrack successfully refreshed for another 7 days!"
