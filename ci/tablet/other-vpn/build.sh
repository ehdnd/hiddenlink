#!/usr/bin/env bash
# 시험에만 쓰는 다른 VPN 앱을 빌드한다. 결과: build/other-vpn.apk. 필요한 것은 tablet/build.sh와 같다.
set -euo pipefail
cd "$(dirname "$0")"
tools="${ANDROID_HOME:-}/build-tools/36.0.0"
ANDROID_JAR="${ANDROID_JAR:-${ANDROID_HOME:-}/platforms/android-36/android.jar}"

rm -rf build
mkdir -p build/classes
"${AAPT:-$tools/aapt2}" link -I "$ANDROID_JAR" --manifest AndroidManifest.xml -o build/unsigned.apk
find src -name '*.java' -print0 | xargs -0 \
    javac --release 17 -encoding UTF-8 -cp "$ANDROID_JAR" -d build/classes
# shellcheck disable=SC2086 # D8은 인자가 딸린 명령줄일 수 있다.
find build/classes -name '*.class' -print0 | xargs -0 \
    ${D8:-$tools/d8} --release --min-api 29 --lib "$ANDROID_JAR" --output build
(cd build && zip -q unsigned.apk classes.dex)
"${ZIPALIGN:-$tools/zipalign}" 4 build/unsigned.apk build/aligned.apk
keytool -genkeypair -keystore build/key.p12 -storetype PKCS12 -storepass othervpn \
    -alias othervpn -keyalg RSA -keysize 2048 -validity 10000 -dname CN=OtherVpn
"${APKSIGNER:-$tools/apksigner}" sign --ks build/key.p12 --ks-pass pass:othervpn \
    --out build/other-vpn.apk build/aligned.apk
