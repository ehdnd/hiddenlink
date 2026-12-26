#!/bin/bash
# 앱과 같은 서버를 macOS 명령줄 프로그램 build/hiddenlink-cli로 만든다. 시험용이다.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

mkdir -p "$here/build"
xcrun --sdk macosx swiftc -swift-version 5 -O -wmo -module-name HiddenLinkCli \
  -target "$(uname -m)-apple-macos13.0" \
  "$here"/Core/*.swift "$here/Cli/main.swift" -o "$here/build/hiddenlink-cli"
echo "$here/build/hiddenlink-cli"
