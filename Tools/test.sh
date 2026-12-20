#!/bin/sh
# Runs the unit tests on the first available iPhone simulator.
# On a phone instead: xcodebuild test -scheme someCamera -destination 'platform=iOS,name=<phone name>'
set -eu
cd "$(dirname "$0")/.."
id=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
ids = [d["udid"] for runtime, ds in devices.items() if "iOS" in runtime for d in ds if d["name"].startswith("iPhone")]
print(ids[0] if ids else "")')
[ -n "$id" ] || { echo "No iPhone simulator available" >&2; exit 1; }
xcodebuild test -scheme someCamera -destination "platform=iOS Simulator,id=$id" -quiet
