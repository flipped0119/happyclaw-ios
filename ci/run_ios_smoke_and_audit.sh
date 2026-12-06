#!/usr/bin/env bash
# Runs real iOS Simulator Unit + UI smoke tests AND audits Simulator logs & crash reports
# (modeled after Persona's apple.sh diagnostic gate + SimSlim daemon trimming).
#
# Resource optimizations:
#   - Boots native arm64 simulator when on Apple Silicon
#   - Disables heavyweight non-essential background daemons inside the simulator
#     (Siri, Spotlight indexing, PhotoAnalysis, FitnessIntelligence, News, CloudKit)
#     cutting simulator RAM footprint by ~50% and accelerating XCUITest startup
#   - Reuses CLONED_SOURCE_PACKAGES_DIR when set (avoids re-downloading sherpa-onnx/onnxruntime)
#   - Builds once (build-for-testing) and runs test-without-building on every destination
#     (SIM_UDID plus EXTRA_SIM_UDIDS) concurrently from the same products
#   - Boots simulators after the build; persistent CI simulators (SIM_PERSISTENT=1) are never
#     shut down or erased, only the app is uninstalled before testing
#   - Optionally shuts down non-persistent simulators on exit (SHUTDOWN_AFTER_TEST=1)
#
# Fails CI immediately if ANY of the following occur during UI navigation:
#   1. Any XCTest / XCUITest failure (including tapping into a chat session)
#   2. Any `UIObservationTrackingFeedbackLoopDetected` layout infinite loop assertion
#   3. Any `BUG IN CLIENT OF KVS` iCloud entitlement fault
#   4. Any `AttributeGraph: cycle` feedback warning
#   5. Any new `HappyClaw*.ips` crash report generated during the test run

set -euo pipefail

PROJECT_PATH="${PROJECT_PATH:-HappyClaw.xcodeproj}"
SCHEME="${SCHEME:-HappyClaw}"
DERIVED_DATA="${DERIVED_DATA:-DerivedData}"
SIM_UDID="${SIM_UDID:-}"
CLONED_SOURCE_PACKAGES_DIR="${CLONED_SOURCE_PACKAGES_DIR:-}"
SHUTDOWN_AFTER_TEST="${SHUTDOWN_AFTER_TEST:-0}"
# Default off locally so developer simulators keep Siri/Spotlight intact; CI sets TRIM_SIM_DAEMONS=1 explicitly.
TRIM_SIM_DAEMONS="${TRIM_SIM_DAEMONS:-0}"
# On a shared Mac other tools may run HappyClaw in their own simulators; set to 1 to count only
# crash reports that come from SIM_UDID (simulator crash reports embed the device's data path).
CRASH_REPORT_FILTER_UDID="${CRASH_REPORT_FILTER_UDID:-0}"
# Space-separated UDIDs tested together with SIM_UDID from the same build (e.g. an iPad).
EXTRA_SIM_UDIDS="${EXTRA_SIM_UDIDS:-}"
# 1 = the simulators are long-lived CI devices: never shut down; uninstall the app before testing.
SIM_PERSISTENT="${SIM_PERSISTENT:-0}"
# 1 = reuse an existing build-for-testing product in DERIVED_DATA.
SKIP_BUILD="${SKIP_BUILD:-0}"
APP_BUNDLE_ID="${APP_BUNDLE_ID:-io.happyclaw.ios}"

# Regenerate with the same opt-in capability flags as the archive. Custom projects remain caller-owned.
if [ "$PROJECT_PATH" = "HappyClaw.xcodeproj" ]; then
  ruby ci/generate_project.rb
fi

if [ -z "$SIM_UDID" ]; then
  SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
candidates = []
for runtime, devs in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devs:
        if d.get("isAvailable") and "iPhone" in d.get("name", "") and "Duo" not in d.get("name", ""):
            candidates.append((runtime, d.get("state") == "Booted", d["udid"], d["name"]))
candidates.sort(key=lambda x: (x[1], x[0]), reverse=True)
print(candidates[0][2] if candidates else "")
')"
fi

if [ -z "$SIM_UDID" ]; then
  echo "ERROR: No available iPhone Simulator found." >&2
  exit 1
fi

trim_simulator_background_daemons() {
  local udid="$1"
  local services=(
    com.apple.assistantd
    com.apple.siriactionsd
    com.apple.siriknowledged
    com.apple.suggestd
    com.apple.corespotlightd
    com.apple.photoanalysisd
    com.apple.mediaanalysisd
    com.apple.cloudd
    com.apple.bird
    com.apple.fitnessintelligenced
    com.apple.newsd
    com.apple.parsec-fbf
    com.apple.duetexpertd
    com.apple.triald
  )
  local disabled=0
  for svc in "${services[@]}"; do
    if xcrun simctl spawn "$udid" launchctl disable "system/$svc" >/dev/null 2>&1; then
      disabled=$((disabled + 1))
    fi
    xcrun simctl spawn "$udid" launchctl kill SIGTERM "system/$svc" >/dev/null 2>&1 || true
  done
  echo "SimSlim daemon trim applied to $udid ($disabled non-essential daemons disabled)."
}

ALL_UDIDS=("$SIM_UDID")
for extra in $EXTRA_SIM_UDIDS; do
  ALL_UDIDS+=("$extra")
done

boot_simulator() {
  local udid="$1"
  if [ "$(uname -m)" = "arm64" ]; then
    xcrun simctl boot "$udid" --arch=arm64 2>/dev/null || xcrun simctl boot "$udid" 2>/dev/null || true
  else
    xcrun simctl boot "$udid" 2>/dev/null || true
  fi
}

MARKER_FILE="$(mktemp)"
cleanup() {
  rm -f "$MARKER_FILE"
  # Persistent CI simulators stay booted for the next job; never shut them down.
  if [ "$SHUTDOWN_AFTER_TEST" = "1" ] && [ "$SIM_PERSISTENT" != "1" ]; then
    for udid in "${ALL_UDIDS[@]}"; do
      xcrun simctl shutdown "$udid" 2>/dev/null || true
    done
  fi
}
trap cleanup EXIT

XCODE_COMMON_ARGS=(
  -project "$PROJECT_PATH"
  -scheme "$SCHEME"
  -derivedDataPath "$DERIVED_DATA"
)
if [ -n "$CLONED_SOURCE_PACKAGES_DIR" ]; then
  XCODE_COMMON_ARGS+=(-clonedSourcePackagesDirPath "$CLONED_SOURCE_PACKAGES_DIR")
fi

if [ "$SKIP_BUILD" != "1" ]; then
  BUILD_ARGS=(
    -skipPackagePluginValidation
    -skipMacroValidation
    -enableCodeCoverage NO
  )
  # Only pin package versions when a resolved file exists; otherwise the first resolution must run.
  if [ -f "$PROJECT_PATH/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" ]; then
    BUILD_ARGS+=(-disableAutomaticPackageResolution)
  fi
  echo "=== Building for testing (once for all destinations) ==="
  # Ad-hoc signing stays on: the app and UI test runner need their entitlements applied in the simulator.
  xcodebuild build-for-testing \
    "${XCODE_COMMON_ARGS[@]}" \
    -destination "id=$SIM_UDID" \
    "${BUILD_ARGS[@]}" \
    -showBuildTimingSummary \
    CODE_SIGNING_ALLOWED=YES \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" \
    PROVISIONING_PROFILE_SPECIFIER="" \
    ONLY_ACTIVE_ARCH=YES \
    COMPILER_INDEX_STORE_ENABLE=NO \
    DEBUG_INFORMATION_FORMAT=dwarf
fi

# Simulators are booted after the build so compilation does not compete with a cold boot;
# persistent CI simulators are already booted (or were booting during the build).
for udid in "${ALL_UDIDS[@]}"; do
  echo "=== Preparing Simulator $udid ==="
  boot_simulator "$udid"
done
for udid in "${ALL_UDIDS[@]}"; do
  xcrun simctl bootstatus "$udid" -b
  if [ "$TRIM_SIM_DAEMONS" = "1" ]; then
    trim_simulator_background_daemons "$udid"
  fi
  if [ "$SIM_PERSISTENT" = "1" ]; then
    # Start from a clean app install instead of erasing the whole device.
    for bundle in "$APP_BUNDLE_ID" "$APP_BUNDLE_ID.tests" "$APP_BUNDLE_ID.uitests.xctrunner" "$APP_BUNDLE_ID.uitests"; do
      xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
      xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
    done
  fi
done

START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
touch "$MARKER_FILE"

DESTINATION_ARGS=()
for udid in "${ALL_UDIDS[@]}"; do
  DESTINATION_ARGS+=(-destination "id=$udid")
done

echo "=== Running tests (Unit + XCUITest) on ${ALL_UDIDS[*]} ==="
TEST_STATUS=0
xcodebuild test-without-building \
  "${XCODE_COMMON_ARGS[@]}" \
  "${DESTINATION_ARGS[@]}" \
  -enableCodeCoverage NO || TEST_STATUS=$?

FAIL=0
if [ "$TEST_STATUS" -ne 0 ]; then
  echo "::error::xcodebuild test-without-building failed with exit code $TEST_STATUS" >&2
  FAIL=1
fi

for udid in "${ALL_UDIDS[@]}"; do
echo "=== Auditing Simulator $udid logs since $START_ISO for layout loops, KVS faults, and crashes ==="
LOG_AUDIT="$(xcrun simctl spawn "$udid" log show --start "$START_ISO" \
  --predicate 'process == "HappyClaw" AND (eventMessage CONTAINS "UIObservationTrackingFeedbackLoopDetected" OR eventMessage CONTAINS "Observation tracking feedback loop" OR eventMessage CONTAINS "BUG IN CLIENT OF KVS" OR eventMessage CONTAINS "AttributeGraph: cycle")' \
  --style compact 2>/dev/null | grep -E "UIObservationTrackingFeedbackLoopDetected|Observation tracking feedback loop|BUG IN CLIENT OF KVS|AttributeGraph: cycle" || true)"

if [ -n "$LOG_AUDIT" ]; then
  COUNT="$(printf '%s\n' "$LOG_AUDIT" | wc -l | tr -d ' ')"
  echo "::error::Detected $COUNT fatal SwiftUI/UIKit runtime fault(s) in Simulator $udid logs!" >&2
  printf '%s\n' "$LOG_AUDIT" | head -n 15 >&2
  FAIL=1
else
  echo "Runtime log audit clean: 0 feedback loops, 0 KVS faults, 0 AttributeGraph cycles."
fi
done

CRASH_REPORTS="$(find "$HOME/Library/Logs/DiagnosticReports" -name "*HappyClaw*.ips" -newer "$MARKER_FILE" 2>/dev/null || true)"
if [ -n "$CRASH_REPORTS" ] && [ "$CRASH_REPORT_FILTER_UDID" = "1" ]; then
  OURS=""
  OTHER_REPORTS=""
  while IFS= read -r report; do
    [ -n "$report" ] || continue
    matched=0
    for udid in "${ALL_UDIDS[@]}"; do
      if grep -q "$udid" "$report"; then matched=1; break; fi
    done
    if [ "$matched" = "1" ]; then
      OURS="${OURS}${report}"$'\n'
    else
      OTHER_REPORTS="${OTHER_REPORTS}${report}"$'\n'
    fi
  done <<< "$CRASH_REPORTS"
  CRASH_REPORTS="${OURS%$'\n'}"
  if [ -n "$OTHER_REPORTS" ]; then
    echo "Ignoring $(printf '%s' "$OTHER_REPORTS" | grep -c .) crash report(s) from other simulators on this Mac."
  fi
fi
if [ -n "$CRASH_REPORTS" ]; then
  echo "::error::Detected HappyClaw crash report(s) during UI smoke tests:" >&2
  printf '%s\n' "$CRASH_REPORTS" >&2
  FAIL=1
else
  echo "Crash report audit clean: 0 new .ips crash reports."
fi

exit "$FAIL"
