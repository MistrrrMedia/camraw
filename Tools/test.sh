#!/bin/sh
# Runs the unit tests on an iPhone simulator with the newest installed iOS.
# On a phone instead: xcodebuild test -scheme camraw -destination 'platform=iOS,name=<phone name>'
set -eu
cd "$(dirname "$0")/.."
id=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devices = json.load(sys.stdin)["devices"]
runtimes = sorted((tuple(map(int, m.groups())), name) for name in devices if (m := re.search(r"iOS-(\d+)-(\d+)$", name)))
ids = [d["udid"] for _, name in reversed(runtimes) for d in devices[name] if d["name"].startswith("iPhone")]
print(ids[0] if ids else "")')
[ -n "$id" ] || { echo "No iPhone simulator available" >&2; exit 1; }
xcodebuild test -scheme camraw -destination "platform=iOS Simulator,id=$id"
