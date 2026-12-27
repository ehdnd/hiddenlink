#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"; bt="${ANDROID_HOME:-}/build-tools/36.0.0"
ANDROID_JAR="${ANDROID_JAR:-$ANDROID_HOME/platforms/android-36/android.jar}" AAPT="${AAPT:-$bt/aapt2}" D8="${D8:-$bt/d8}" ZIPALIGN="${ZIPALIGN:-$bt/zipalign}" APKSIGNER="${APKSIGNER:-$bt/apksigner}"
rm -rf out; mkdir -p out/classes out/dex
"$AAPT" link -I "$ANDROID_JAR" --manifest AndroidManifest.xml -o out/u.apk
find src -name '*.java' -print0 | xargs -0 javac --release 17 -encoding UTF-8 -cp "$ANDROID_JAR" -d out/classes
find out/classes -name '*.class' -print0 | xargs -0 $D8 --release --min-api 31 --lib "$ANDROID_JAR" --output out/dex
(cd out/dex && zip -q ../u.apk classes.dex)
"$ZIPALIGN" -f 4 out/u.apk out/a.apk
keytool -genkeypair -keystore out/k.p12 -storetype PKCS12 -storepass probe123 -alias p -keyalg RSA -keysize 2048 -validity 3650 -dname CN=probe 2>/dev/null
"$APKSIGNER" sign --ks out/k.p12 --ks-pass pass:probe123 --out out/probe.apk out/a.apk
ls -l out/probe.apk
