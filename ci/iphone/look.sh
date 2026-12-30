#!/usr/bin/env bash
# 시뮬레이터에서 사람처럼 눌러 본다. 사용법: look.sh
set -uo pipefail
cd "$(dirname "$0")/../.."; HERE=$PWD; mkdir -p /tmp/look; : >/tmp/look/notes.txt
APP=$(iphone/app/build-sim.sh | tail -1); PHONE=app.hiddenlink.phone
[ -d "$APP" ] || exit 1
DEVICE=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
found = [d for r, ds in json.load(sys.stdin)["devices"].items() if "iOS" in r for d in ds if d["name"].startswith("iPhone")]
print(found[-1]["udid"]); print(found[-1]["name"], file=sys.stderr)')
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" "$APP" || exit 1
RESULT=0; ls -d /Applications/Xcode*; xcodebuild -version; xcrun simctl list runtimes
paired_tablet() {
  xcrun simctl terminate "$DEVICE" $PHONE; sleep 2
  plutil -extract pairedTablet raw -o - "$(xcrun simctl get_app_container "$DEVICE" $PHONE data)/Library/Preferences/$PHONE.plist" 2>&1 | cut -c1-60
}
fresh() { xcrun simctl uninstall "$DEVICE" $PHONE; xcrun simctl install "$DEVICE" "$APP"; }
for picture in tab-small.png tab-big.png tab-sent.jpg plain.png; do
  xcrun simctl launch "$DEVICE" $PHONE -photo "$HERE/ci/iphone/look/$picture" >/dev/null; sleep 6
  echo "@@NOTE $picture: $(paired_tablet)"; fresh
done
xcrun simctl addmedia "$DEVICE" ci/iphone/look/plain.png; sleep 3; xcrun simctl addmedia "$DEVICE" ci/iphone/look/tab-big.png
for other in com.apple.mobilesafari com.apple.mobileslideshow; do xcrun simctl launch "$DEVICE" $other; sleep 25; done
xcrun simctl launch "$DEVICE" $PHONE; sleep 3; xcrun simctl terminate "$DEVICE" $PHONE
HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen >/dev/null 2>&1; (cd ci/iphone/look && xcodegen generate)
xcodebuild test -project ci/iphone/look/Look.xcodeproj -scheme Look -destination "id=$DEVICE" -derivedDataPath /tmp/derived 2>&1 \
  | grep -E 'Test Case|error:|failed|passed|\*\*' | cut -c1-300 | tail -60
[ "${PIPESTATUS[0]}" = 0 ] || RESULT=1
cat /tmp/look/notes.txt; echo "@@NOTE 마지막에 저장된 짝: $(paired_tablet)"
for f in /tmp/look/*.txt; do echo "--- $f"; grep -E 'Button|Alert|Sheet|TextField|Menu|Link' "$f" | sed 's/^ *//' | cut -c1-200 | head -50; done
for f in /tmp/look/*.png; do sips -Z 1000 "$f" >/dev/null; echo "@@SHOT $(basename "$f")"; base64 -b 1000 -i "$f"; echo '@@END'; done
exit $RESULT
