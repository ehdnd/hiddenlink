# build-ipa.sh와 build-sim.sh가 불러다 쓰는 함수.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
build=$here/build

# build_app <SDK> <컴파일 대상> <플랫폼 이름> <폴더>: 폴더 안에 HiddenLink.app을 만든다.
build_app() {
  local sdk=$1 target=$2 platform=$3 app=$4/HiddenLink.app
  rm -rf "$4"
  mkdir -p "$app"

  xcrun --sdk "$sdk" swiftc -swift-version 5 -O -wmo -parse-as-library -module-name HiddenLink \
    -target "$target" "$here"/Core/*.swift "$here"/App/*.swift -o "$app/HiddenLink"

  local plist=$app/Info.plist version
  version=$(xcrun --sdk "$sdk" --show-sdk-version)
  cp "$here/App/Info.plist" "$plist"
  plutil -insert CFBundleSupportedPlatforms -json "[\"$platform\"]" "$plist"
  plutil -insert DTPlatformName -string "$sdk" "$plist"
  plutil -insert DTPlatformVersion -string "$version" "$plist"
  plutil -insert DTSDKName -string "$sdk$version" "$plist"
  plutil -lint "$plist"

  python3 "$here/make-icon.py" 120 "$app/AppIcon60x60@2x.png"
  python3 "$here/make-icon.py" 180 "$app/AppIcon60x60@3x.png"
}
