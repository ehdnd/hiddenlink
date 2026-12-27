#!/usr/bin/env bash
# Android가 필요 없는 부분을 JDK만으로 시험한다. 라이브러리는 Maven Central에서 받는다.
set -euo pipefail
cd "$(dirname "$0")"

central=https://repo1.maven.org/maven2
lib=build/lib
./fetch.sh "$central/junit/junit/4.13.2/junit-4.13.2.jar" \
    8e495b634469d64fb8acfa3495a065cbacc8a0fff55ce1e31007be4c16dc57d3 "$lib/junit-4.13.2.jar"
./fetch.sh "$central/org/hamcrest/hamcrest-core/1.3/hamcrest-core-1.3.jar" \
    66fdef91e9739348df7a096aa384a5685f4e875584cce89386a7a47251c4d8e9 "$lib/hamcrest-core-1.3.jar"
./fetch.sh "$central/org/json/json/20250517/json-20250517.jar" \
    3ea61b2a06e31edf1c91134fe9106b0ebb16628be169f3db75bc7a2b06b45796 "$lib/json-20250517.jar"
jars="$lib/junit-4.13.2.jar:$lib/hamcrest-core-1.3.jar:$lib/json-20250517.jar"

rm -rf build/test
mkdir -p build/test
find test -name '*.java' -print0 | xargs -0 \
    javac --release 17 -encoding UTF-8 -cp "$jars" -sourcepath src -d build/test
find test -name '*Test.java' | sed 's|^test/||; s|\.java$||; s|/|.|g' | xargs \
    java -cp "build/test:$jars" org.junit.runner.JUnitCore
