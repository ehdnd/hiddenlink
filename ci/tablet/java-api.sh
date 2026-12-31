#!/usr/bin/env bash
# 설치 파일이 부르는 자바 메서드가 지원하는 가장 낮은 Android에 있는지 본다. javac는 자바 클래스를 PC의 JDK에서 찾으므로,
# Android에 없는 메서드를 불러도 빌드는 되고 기기에서 멈춘다.
# 사용법: ANDROID_HOME=... ci/tablet/java-api.sh <apk>
set -euo pipefail

tools=$(find "$ANDROID_HOME/build-tools" -path '*/lib/d8.jar' | sort -V | tail -1)
found=$(java -cp "$tools" com.android.tools.r8.tracereferences.TraceReferences --check \
    --lib "$ANDROID_HOME/platforms/android-29/android.jar" --source "$1" 2>&1 || true)
if ! grep -q 'Missing class android\.' <<<"$found"; then # 새 Android에서만 부르는 android.* 는 늘 나온다.
    echo "실패: 확인하지 못함"; head -20 <<<"$found"; exit 1
fi
# InputStream.readAllBytes()는 Android 16 이상에서만 부른다.
missing=$(grep -E 'Missing (class|method \S+|field \S+) javax?\.' <<<"$found" | grep -v 'java\.io\.InputStream\.readAllBytes()' || true)
if [ "$missing" ]; then
    echo "실패: Android 10에 없는 자바를 부름"; echo "$missing"; exit 1
fi
echo "통과: 부르는 자바가 모두 Android 10에 있음"
