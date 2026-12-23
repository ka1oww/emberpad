#!/bin/zsh
# Measures whether saving ink during unbroken writing holds up the pen (EP239).
#
#   scripts/device-save-lag.sh <device-udid> <output-dir>
#
# Builds the app once, optimised as a Release build, then writes for 30 seconds without a pause on an A3 page of
# 1,600 strokes, six times: with the save on, off, on, off, on, off. Each run's saves, frames, pen to ink and memory
# are logged, and the six are set side by side in <output-dir>/report.md, which is also printed.
#
# It runs in the same separate app as scripts/device-stress-test.sh, "Ember Stress", in a temporary library; Ember
# Slate and its notebooks are never touched. On a physical iPad set DEVELOPMENT_TEAM, stand it in landscape, and keep
# it awake and unlocked. EMBERPAD_BUILD_LOCK=<file> runs each xcodebuild under that lock, for a Mac shared with other
# builds. Exit status: 0 when every run finished and the report passes, 1 when not, 2 for a usage or build problem.
set -u

if [[ $# -ne 2 ]]; then
  print -u2 "usage: $0 <device-udid> <output-dir>"
  exit 2
fi
UDID=$1
OUT=${2:A}
ROOT=${0:A:h:h}
STRESS_BUNDLE_ID=io.github.ka1oww.emberpad.stresstest
PRODUCT_BUNDLE_ID=$(sed -n 's/^EMBERPAD_BUNDLE_ID = //p' "$ROOT/Config/Shared.xcconfig")
DERIVED=${EMBERPAD_STRESS_DERIVED_DATA:-${TMPDIR:-/tmp}/emberpad-save-lag-dd}

if [[ -z $PRODUCT_BUNDLE_ID || $STRESS_BUNDLE_ID == "$PRODUCT_BUNDLE_ID" ]]; then
  print -u2 "refusing: the stress-test app must not share Ember Slate's bundle ID ($PRODUCT_BUNDLE_ID)"
  exit 2
fi
if [[ -n "$(ls -A "$OUT" 2>/dev/null)" ]]; then
  print -u2 "refusing: $OUT is not empty, and results of an earlier run could be read as this one's"
  exit 2
fi

if xcrun simctl list devices --json 2>/dev/null | grep -q "\"udid\" : \"$UDID\""; then
  KIND=simulator
  SIGNING=(CODE_SIGNING_ALLOWED=NO)
  xcrun simctl bootstatus "$UDID" -b >/dev/null || { print -u2 "could not boot simulator $UDID"; exit 2; }
else
  KIND=device
  SIGNING=(-allowProvisioningUpdates)
  if [[ -n ${DEVELOPMENT_TEAM:-} ]]; then
    SIGNING+=(DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM)
  else
    print -u2 "note: DEVELOPMENT_TEAM is not set; signing for a physical iPad usually needs it"
  fi
fi
LOCK=()
[[ -n ${EMBERPAD_BUILD_LOCK:-} ]] && LOCK=(/usr/bin/lockf -k "$EMBERPAD_BUILD_LOCK")

mkdir -p "$OUT"
print "Save lag check on $KIND $UDID; results in $OUT"
print "commit $(git -C "$ROOT" rev-parse HEAD 2>/dev/null)$( [[ -n $(git -C "$ROOT" status --porcelain 2>/dev/null) ]] && print ' (with uncommitted changes)')" \
  | tee "$OUT/commit.txt"

# Release's optimisation, with the tests able to reach the app's code and the harness's Debug-only helpers compiled in.
COMMON=(-project "$ROOT/EmberPad.xcodeproj" -scheme EmberPad -configuration Release
  -destination "id=$UDID" -destination-timeout 120 -derivedDataPath "$DERIVED"
  -only-testing:EmberPadTests/DeviceDrawingStressTests/test01_SamplerSelfCheck
  -only-testing:EmberPadTests/DeviceSaveLagTests)
SETTINGS=(EMBERPAD_BUNDLE_ID=$STRESS_BUNDLE_ID EMBERPAD_DISPLAY_NAME="Ember Stress" ONLY_ACTIVE_ARCH=YES
  ENABLE_TESTABILITY=YES 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG' "${SIGNING[@]}")

"${LOCK[@]}" xcodebuild "${COMMON[@]}" -jobs 6 "${SETTINGS[@]}" build-for-testing > "$OUT/build.log" 2>&1
if [[ $? -ne 0 ]]; then
  print -u2 "the build failed; see $OUT/build.log"
  grep -E "error: " "$OUT/build.log" | sort -u | head -20 >&2
  exit 2
fi

export TEST_RUNNER_EMBERPAD_STRESS=1
[[ -n ${EMBERPAD_STRESS_ORIENTATION:-} ]] && export TEST_RUNNER_EMBERPAD_STRESS_ORIENTATION=$EMBERPAD_STRESS_ORIENTATION
N=0
for SAVE in on off on off on off; do
  N=$((N + 1))
  RUN=$OUT/run-$N-$SAVE
  mkdir -p "$RUN"
  # A fresh app each time: PencilKit's record of past drawings outlives a run and slows the next.
  if [[ $KIND == simulator ]]; then
    xcrun simctl uninstall "$UDID" "$STRESS_BUNDLE_ID" >/dev/null 2>&1
  else
    xcrun devicectl device uninstall app --device "$UDID" "$STRESS_BUNDLE_ID" >/dev/null 2>&1
  fi
  TEST_RUNNER_EMBERPAD_STRESS_SAVE_WHILE_WRITING=$SAVE "${LOCK[@]}" xcodebuild "${COMMON[@]}" \
    -resultBundlePath "$RUN/run.xcresult" -collect-test-diagnostics never "${SETTINGS[@]}" test-without-building > "$RUN/xcodebuild.log" 2>&1
  print "run $N, save $SAVE: xcodebuild exit $?"
  xcrun xcresulttool export attachments --path "$RUN/run.xcresult" --output-path "$RUN/attachments" >/dev/null 2>&1
  python3 -I "$ROOT/scripts/stress_summary.py" "$RUN" >/dev/null
done

print
python3 -I "$ROOT/scripts/save_lag_report.py" "$OUT"
