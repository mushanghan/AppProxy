#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
SIGN_ID="${AP_CODE_SIGN_ID:--}"
APP_BASENAME="${AP_APP_BASENAME:-AppProxy.app}"
case "$APP_BASENAME" in
  */*|.*|*[!a-zA-Z0-9._-]*|*.app.app) echo "Use a plain .app basename inside dist." >&2; exit 1 ;;
  *.app) ;;
  *) echo "The package must have a .app suffix." >&2; exit 1 ;;
esac
APP_DIR="$PROJECT_DIR/dist/$APP_BASENAME"
python3 - "$APP_DIR" <<'PY'
import pathlib, subprocess, sys
app = pathlib.Path(sys.argv[1])
watched = {str(app / relative) for relative in [
    'Contents/MacOS/AppProxy', 'Contents/MacOS/AppProxySupervisor', 'Contents/Resources/Core/mihomo']}
commands = subprocess.check_output(['/bin/ps', '-axo', 'comm='], text=True).splitlines()
if any(command.strip() in watched for command in commands):
    raise SystemExit('Quit this AppProxy preview and let its core exit before packaging.')
PY
if [ "${AP_ENABLE_EXPERIMENTAL_TUN:-0}" = "1" ]; then
  echo "This package uses system proxy only; experimental TUN packaging is disabled." >&2
  exit 1
fi
python3 scripts/fetch-core.py
swift build -c release \
  -Xswiftc -file-prefix-map -Xswiftc "$PROJECT_DIR=/AppProxy" \
  -Xswiftc -debug-prefix-map -Xswiftc "$PROJECT_DIR=/AppProxy" \
  -Xcc "-ffile-prefix-map=$PROJECT_DIR=/AppProxy" \
  -Xcc "-fdebug-prefix-map=$PROJECT_DIR=/AppProxy"
BIN_DIR="$(swift build -c release --show-bin-path)"
ICON_DIR="$PROJECT_DIR/.build/icon-assets"
mkdir -p "$ICON_DIR"
xcrun actool Resources/AppIcon.icon --compile "$ICON_DIR" --app-icon AppIcon \
  --output-partial-info-plist "$ICON_DIR/IconInfo.plist" --platform macosx \
  --target-device mac --minimum-deployment-target 14.0
test -s "$ICON_DIR/Assets.car"
test -s "$ICON_DIR/AppIcon.icns"
if [ -e "$APP_DIR" ]; then
  mv "$APP_DIR" "$PROJECT_DIR/dist/${APP_BASENAME%.app}.previous.$(date +%s).app"
fi
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/Core" "$APP_DIR/Contents/Resources/Licenses" "$APP_DIR/Contents/Resources/Documentation"
cp "$BIN_DIR/AppProxy" "$BIN_DIR/AppProxySupervisor" "$BIN_DIR/appproxyctl" "$APP_DIR/Contents/MacOS/"
cp Research/bin/mihomo "$APP_DIR/Contents/Resources/Core/mihomo"
cp Resources/Info.plist "$APP_DIR/Contents/Info.plist"
cp "$ICON_DIR/Assets.car" "$ICON_DIR/AppIcon.icns" "$APP_DIR/Contents/Resources/"
cp LICENSE "$APP_DIR/Contents/Resources/Licenses/AppProxy-GPL-3.0.txt"
cp LICENSE "$APP_DIR/Contents/Resources/Licenses/Mihomo-GPL-3.0.txt"
cp Vendor/Yams/LICENSE "$APP_DIR/Contents/Resources/Licenses/Yams.txt"
cp Resources/LibYAML-LICENSE.txt "$APP_DIR/Contents/Resources/Licenses/LibYAML.txt"
cp THIRD_PARTY_NOTICES.md "$APP_DIR/Contents/Resources/Licenses/"
cp docs/distribution/使用说明.md "$APP_DIR/Contents/Resources/Documentation/"
# Development timelines and local network evidence are deliberately never shipped.
xcrun strip -S "$APP_DIR/Contents/MacOS/AppProxy" "$APP_DIR/Contents/MacOS/AppProxySupervisor" "$APP_DIR/Contents/MacOS/appproxyctl"
# Local development signature only. No signing/notarization or privileged service claims.
codesign --force --sign "$SIGN_ID" --options runtime --identifier local.AppProxy.Supervisor "$APP_DIR/Contents/MacOS/AppProxySupervisor"
codesign --force --sign "$SIGN_ID" --options runtime --identifier local.AppProxy.CLI "$APP_DIR/Contents/MacOS/appproxyctl"
codesign --force --sign "$SIGN_ID" --options runtime --identifier local.AppProxy "$APP_DIR"
codesign --verify --strict --verbose=2 "$APP_DIR"
"$APP_DIR/Contents/MacOS/appproxyctl" verify-core "$APP_DIR/Contents/Resources/Core/mihomo"
plutil -lint "$APP_DIR/Contents/Info.plist"
echo "Built $APP_DIR (dedicated application launch preview; local development signature)"
