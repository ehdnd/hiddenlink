#!/usr/bin/env bash
# 히든링크 탭 앱을 빌드하고 서명한다. 결과: build/hiddenlink.apk
#
# 필요한 것: JDK 17 이상, Go, zip, curl, 그리고 ANDROID_HOME에 platforms;android-36과 build-tools;36.0.0
# NDK(ANDROID_NDK_LATEST_HOME)가 있으면 32비트 ARM과 x86_64용 엔진도 함께 넣는다.
#
# SDK가 없는 곳에서는 도구를 환경 변수로 직접 지정한다.
#   ANDROID_JAR, AAPT(aapt2), D8(명령줄 전체), ZIPALIGN, APKSIGNER, ZXING_JAR
#   ENGINE_LIBS: 미리 빌드한 엔진이 <abi>/libhlengine.so로 들어 있는 폴더. 주면 엔진을 새로 빌드하지 않는다.
#
# SIGNING_KEY: 서명 키(PKCS12, 별칭과 암호는 hiddenlink)를 base64로 바꾼 것. 같은 키로 서명해야 설치된 앱 위에
#   덮어 설치할 수 있다. 주지 않으면 이 폴더에서만 쓰는 키를 만든다.
set -euo pipefail
cd "$(dirname "$0")"

min_sdk=29
build_tools="${ANDROID_HOME:-}/build-tools/36.0.0"
ANDROID_JAR="${ANDROID_JAR:-${ANDROID_HOME:-}/platforms/android-36/android.jar}"
AAPT="${AAPT:-$build_tools/aapt2}"
D8="${D8:-$build_tools/d8}"
ZIPALIGN="${ZIPALIGN:-$build_tools/zipalign}"
APKSIGNER="${APKSIGNER:-$build_tools/apksigner}"

if [[ ! -f "$ANDROID_JAR" ]]; then
    echo "Android SDK를 찾지 못했습니다. ANDROID_HOME을 지정하세요: $ANDROID_JAR" >&2
    exit 1
fi

out="$PWD/build"
rm -rf "$out/gen" "$out/classes" "$out/apk"
mkdir -p "$out/gen" "$out/classes" "$out/apk/lib"

if [[ -z "${ZXING_JAR:-}" ]]; then
    ZXING_JAR="$out/lib/zxing-core-3.5.3.jar"
    ./fetch.sh https://repo1.maven.org/maven2/com/google/zxing/core/3.5.3/core-3.5.3.jar \
        8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82 "$ZXING_JAR"
fi

# 엔진. 라이브러리처럼 lib<이름>.so로 넣어야 설치할 때 실행할 수 있는 곳에 풀린다.
build_engine() {
    local abi=$1
    shift
    echo "엔진 빌드: $abi"
    (cd ../engine && env GOOS=android "$@" \
        go build -trimpath -ldflags "-s -w" -o "$out/apk/lib/$abi/libhlengine.so" .)
}

if [[ -n "${ENGINE_LIBS:-}" ]]; then
    cp -R "$ENGINE_LIBS/." "$out/apk/lib/"
else
    build_engine arm64-v8a GOARCH=arm64 CGO_ENABLED=0
    if [[ -n "${ANDROID_NDK_LATEST_HOME:-}" ]]; then
        clang=("$ANDROID_NDK_LATEST_HOME"/toolchains/llvm/prebuilt/*/bin)
        build_engine armeabi-v7a GOARCH=arm GOARM=7 CGO_ENABLED=1 \
            CC="${clang[0]}/armv7a-linux-androideabi$min_sdk-clang"
        build_engine x86_64 GOARCH=amd64 CGO_ENABLED=1 \
            CC="${clang[0]}/x86_64-linux-android$min_sdk-clang"
    fi
fi

echo "앱 빌드"
"$AAPT" compile --dir res -o "$out/res.zip"
"$AAPT" link -I "$ANDROID_JAR" --manifest AndroidManifest.xml --java "$out/gen" \
    -o "$out/unsigned.apk" "$out/res.zip"
find src "$out/gen" -name '*.java' -print0 | xargs -0 \
    javac --release 17 -encoding UTF-8 -cp "$ANDROID_JAR:$ZXING_JAR" -d "$out/classes"
# shellcheck disable=SC2086 # D8은 인자가 딸린 명령줄일 수 있다.
find "$out/classes" -name '*.class' -print0 | xargs -0 \
    $D8 --release --min-api "$min_sdk" --lib "$ANDROID_JAR" --output "$out/apk" "$ZXING_JAR"
(cd "$out/apk" && zip -q -r "$out/unsigned.apk" classes.dex lib)
"$ZIPALIGN" -f 4 "$out/unsigned.apk" "$out/aligned.apk"

if [[ -n "${SIGNING_KEY:-}" ]]; then
    key=$(mktemp)
    trap 'rm -f "$key"' EXIT
    base64 --decode <<<"$SIGNING_KEY" >"$key"
else
    key="$out/local.p12"
    [[ -f "$key" ]] || keytool -genkeypair -keystore "$key" -storetype PKCS12 -storepass hiddenlink \
        -alias hiddenlink -keyalg RSA -keysize 2048 -validity 10000 -dname CN=HiddenLink
fi
"$APKSIGNER" sign --ks "$key" --ks-key-alias hiddenlink --ks-pass pass:hiddenlink --v4-signing-enabled false \
    --out "$out/hiddenlink.apk" "$out/aligned.apk"
"$APKSIGNER" verify --print-certs "$out/hiddenlink.apk" | grep 'SHA-256 digest' | head -1
ls -l "$out/hiddenlink.apk"
