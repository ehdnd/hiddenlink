#!/bin/bash
# 서명하지 않은 설치 파일 build/HiddenLink.ipa를 만든다. 서명은 Sideloadly나 AltStore가 설치하면서 한다.
set -euo pipefail
source "$(dirname "$0")/build-common.sh"

rm -f "$build/HiddenLink.ipa"
build_app iphoneos arm64-apple-ios16.0 iPhoneOS "$build/ipa/Payload"
(cd "$build/ipa" && zip -qr "$build/HiddenLink.ipa" Payload)
echo "$build/HiddenLink.ipa"
