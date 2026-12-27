#!/usr/bin/env bash
# 실험 앱을 빌드한다. 결과: out/hiddenlink-lab.apk. 도구를 찾는 방법과 SIGNING_KEY는 tablet/build.sh와 같다.
set -euo pipefail
cd "$(dirname "$0")"
bt="${ANDROID_HOME:-}/build-tools/36.0.0"
ANDROID_JAR="${ANDROID_JAR:-${ANDROID_HOME:-}/platforms/android-36/android.jar}"
AAPT="${AAPT:-$bt/aapt2}"; D8="${D8:-$bt/d8}"; ZIPALIGN="${ZIPALIGN:-$bt/zipalign}"; APKSIGNER="${APKSIGNER:-$bt/apksigner}"
rm -rf out && mkdir -p out/gen out/classes out/dex
"$AAPT" compile --dir res -o out/res.zip
"$AAPT" link -I "$ANDROID_JAR" --manifest AndroidManifest.xml --java out/gen -o out/unsigned.apk out/res.zip
find src out/gen -name '*.java' -print0 | xargs -0 javac --release 17 -encoding UTF-8 -Xlint:-options -cp "$ANDROID_JAR" -d out/classes
# shellcheck disable=SC2086
find out/classes -name '*.class' -print0 | xargs -0 $D8 --release --min-api 33 --lib "$ANDROID_JAR" --output out/dex
(cd out/dex && zip -q ../unsigned.apk classes.dex)
"$ZIPALIGN" -f 4 out/unsigned.apk out/aligned.apk
keytool -genkeypair -keystore out/local.p12 -storetype PKCS12 -storepass hiddenlink -alias hiddenlink -keyalg RSA -keysize 2048 -validity 10000 -dname CN=HiddenLinkLab 2>/dev/null
"$APKSIGNER" sign --ks out/local.p12 --ks-key-alias hiddenlink --ks-pass pass:hiddenlink --v4-signing-enabled false --out out/hiddenlink-lab.apk out/aligned.apk
ls -l out/hiddenlink-lab.apk
