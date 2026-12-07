#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  select-xcode)
    sudo xcode-select --switch /Applications/Xcode_26.2.app/Contents/Developer
    xcodebuild -version
    ;;
  start|select)
    sudo xcode-select --switch /Applications/Xcode_26.2.app/Contents/Developer
    xcodebuild -version
    simulator_name="${SIMULATOR_NAME:-iPhone 17}"
    case "$simulator_name" in
      "iPhone 17") ;;
      *) echo "Unsupported simulator: $simulator_name" >&2; exit 2 ;;
    esac
    device_id=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-26-2"]; m=[x for x in d if x["name"] == sys.argv[1]]; len(m) == 1 or sys.exit(f"Expected one {sys.argv[1]} simulator in iOS 26.2, found {len(m)}"); print(m[0]["udid"])' "$simulator_name")
    echo "SIMULATOR_ID=$device_id" >> "$GITHUB_ENV"
    echo "DESTINATION=platform=iOS Simulator,id=$device_id" >> "$GITHUB_ENV"
    [[ "$1" == select ]] && exit 0
    # Detach all descriptors so the Actions step can finish while boot continues.
    # The boot's exit status goes to a marker file so that `wait` can let this boot
    # finish before it calls `bootstatus -b`. Two boot requests at once on one device
    # fail with SimError 405 (Device boot failed), so there must only ever be one.
    boot_log="$RUNNER_TEMP/simulator-boot.log"
    boot_exit="$RUNNER_TEMP/simulator-boot.exit"
    rm -f "$boot_exit"
    : > "$boot_log" # Created here, not in the background job, so `wait` can rely on it.
    nohup bash -c 'xcrun simctl boot "$1" > "$2" 2>&1; echo "$?" > "$3.tmp"; mv "$3.tmp" "$3"' \
      _ "$device_id" "$boot_log" "$boot_exit" > /dev/null 2>&1 < /dev/null &
    ;;
  wait)
    boot_log="${RUNNER_TEMP:-/nonexistent}/simulator-boot.log"
    boot_exit="${RUNNER_TEMP:-/nonexistent}/simulator-boot.exit"
    # Without the log, `start` was not run in this job: boot through bootstatus -b as before.
    if [[ -e "$boot_log" ]]; then
      waited=0
      until [[ -e "$boot_exit" ]]; do
        if (( waited >= ${SIMULATOR_BOOT_TIMEOUT:-600} )); then
          echo "::error::simctl boot did not finish within ${SIMULATOR_BOOT_TIMEOUT:-600} seconds" >&2
          cat "$boot_log" >&2 || true
          exit 1
        fi
        sleep 1
        waited=$((waited + 1))
      done
      boot_status=$(<"$boot_exit")
      if [[ "$boot_status" != 0 ]]; then
        # Only a device that really is booted may continue; any other failure stays a failure.
        echo "simctl boot exited with $boot_status:" >&2
        cat "$boot_log" >&2 || true
        state=$(xcrun simctl list devices -j | python3 -c 'import json,sys; print(next((x["state"] for r in json.load(sys.stdin)["devices"].values() for x in r if x["udid"] == sys.argv[1]), "Missing"))' "$SIMULATOR_ID")
        if [[ "$state" != Booted ]]; then
          echo "::error::simulator $SIMULATOR_ID is $state after the failed boot" >&2
          exit "$boot_status"
        fi
        echo "Simulator $SIMULATOR_ID is already Booted; continuing."
      fi
    fi
    xcrun simctl bootstatus "$SIMULATOR_ID" -b
    xcrun simctl status_bar "$SIMULATOR_ID" override --time '9:41' --dataNetwork wifi --wifiMode active --wifiBars 3 --batteryState charged --batteryLevel 100
    xcrun simctl ui "$SIMULATOR_ID" appearance light
    ;;
  *) echo 'Usage: ci-simulator.sh select-xcode|select|start|wait' >&2; exit 2 ;;
esac
