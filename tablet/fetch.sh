#!/usr/bin/env bash
# 사용법: fetch.sh URL SHA256 파일
# 파일이 없거나 내용이 다르면 내려받는다. 저장소가 이따금 거절하므로(429, 가짜 404) 몇 번 더 해 본다.
set -euo pipefail

url=$1 sha256=$2 file=$3

matches() {
    [[ -f "$file" ]] && echo "$sha256  $file" | sha256sum --check --status
}

mkdir -p "$(dirname "$file")"
for pause in 0 2 5 10 20; do
    if matches; then
        exit
    fi
    sleep "$pause"
    curl --fail --silent --show-error --location --max-time 60 --output "$file" "$url" || true
done
if ! matches; then
    echo "내려받지 못했거나 SHA-256이 다릅니다: $url" >&2
    exit 1
fi
