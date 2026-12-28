#!/usr/bin/env bash
cd "$(dirname "$0")" || exit 1
xcrun --sdk macosx swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" main.swift -o probe || exit 1
echo "=== as root"; sudo python3 probe.py ./probe
echo "=== as the user"; python3 probe.py ./probe
echo "=== in the simulator"
xcrun --sdk iphonesimulator swiftc -swift-version 5 -target arm64-apple-ios16.0-simulator main.swift -o probe-sim || exit 1
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
print([d for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")][-1]["udid"])')
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
python3 probe.py xcrun simctl spawn "$DEVICE" "$PWD/probe-sim"
true
