#!/bin/bash
# 네트워크 없이 확인할 수 있는 부분을 시험한다. macOS와 Linux에서 돌아간다. 컴파일러는 SWIFTC로 바꿀 수 있다.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)

# Foundation만 쓰는 파일만 고른다.
portable=()
for file in "$here"/Core/*.swift "$here"/App/*.swift; do
  if [ "$(grep '^import' "$file")" = "import Foundation" ]; then portable+=("$file"); fi
done
# 인터페이스를 다루는 것은 macOS에서만 시험한다.
if [ "$(uname)" = Darwin ]; then portable+=("$here"/Core/{InterfaceAddress,LinkAddress}.swift); fi

mkdir -p "$here/build"
"${SWIFTC:-swiftc}" -swift-version 5 -module-name CoreTests "${portable[@]}" "$here/Tests/main.swift" \
  -o "$here/build/core-tests"
"$here/build/core-tests"
