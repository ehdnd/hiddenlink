#!/bin/bash
# 시뮬레이터용 앱 build/sim/HiddenLink.app을 만든다. 실행 예:
#   xcrun simctl install booted build/sim/HiddenLink.app
#   xcrun simctl launch booted app.hiddenlink.phone -autostart -egress any -port 7890 -code 123456
set -euo pipefail
source "$(dirname "$0")/build-common.sh"

build_app iphonesimulator arm64-apple-ios16.0-simulator iPhoneSimulator "$build/sim"
codesign --force --sign - "$build/sim/HiddenLink.app"
echo "$build/sim/HiddenLink.app"
