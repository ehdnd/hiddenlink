#!/usr/bin/env bash
# 점검 앱을 만들어 build/ap-probe.apk 로 둔다. ANDROID_HOME 필요.
set -euo pipefail
cd "$(dirname "$0")"
BT="$ANDROID_HOME/build-tools/36.0.0"; JAR="$ANDROID_HOME/platforms/android-36/android.jar"
rm -rf build && mkdir -p build/classes
javac -nowarn --release 17 -cp "$JAR" -d build/classes $(find src -name '*.java')
"$BT/d8" --release --min-api 33 --lib "$JAR" --output build $(find build/classes -name '*.class')
"$BT/aapt2" link -o build/base.apk -I "$JAR" --manifest AndroidManifest.xml
(cd build && zip -q base.apk classes.dex)
"$BT/zipalign" -f 4 build/base.apk build/ap-probe.apk
keytool -genkeypair -keystore build/debug.jks -storepass android -alias debug -keyalg RSA -validity 10000 -dname CN=debug >/dev/null 2>&1
"$BT/apksigner" sign --ks build/debug.jks --ks-pass pass:android build/ap-probe.apk
