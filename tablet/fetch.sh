#!/usr/bin/env bash
# 사용법: fetch.sh URL SHA256 파일
# 파일이 없거나 내용이 다르면 내려받고, SHA-256이 맞지 않으면 실패한다.
set -euo pipefail

url=$1 sha256=$2 file=$3

matches() {
    [[ -f "$file" ]] && echo "$sha256  $file" | sha256sum --check --status
}

if ! matches; then
    mkdir -p "$(dirname "$file")"
    curl --fail --silent --show-error --location --retry 5 --output "$file" "$url"
    if ! matches; then
        echo "SHA-256이 다릅니다: $url" >&2
        exit 1
    fi
fi
