#!/usr/bin/env bash
# Builds CloudScale Easy FTP.app, signs it, and installs it to ~/Applications.
#
#   bash scripts/build-app.sh             # test (unit tests only), build, bundle, sign, install, launch
#   bash scripts/build-app.sh --no-open   # same, without launching
#   SKIP_TESTS=1 bash scripts/build-app.sh
#
# Signed with the house self-signed publisher (same as System Sentinel) so updates verify;
# Developer ID + notarisation are needed before giving it to other Macs.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -f Vendor/libssh2/lib/libssh2.a ]] || bash scripts/vendor-deps.sh

VERSION="$(cat VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 0).$(date +%y%m%d%H%M)"

if [[ "${SKIP_TESTS:-0}" != 1 ]]; then
    echo "== unit tests"
    swift test --filter UnitTests 2>&1 | grep -E "Executed|error:" | grep -v "ld: warning" | tail -3
    swift test --filter UnitTests >/dev/null 2>&1 || { echo "!! unit tests failed, not building"; exit 1; }
fi

echo "== build $VERSION ($BUILD)"
swift build -c release --arch arm64 2>&1 | grep -E "error|warning: unre|Compiling|Build" | grep -v "ld: warning" || true
BIN="$(swift build -c release --arch arm64 --show-bin-path)/EasyFTP"
[[ -x "$BIN" ]] || { echo "!! build failed"; exit 1; }

APP="build/CloudScale Easy FTP.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses"
cp "$BIN" "$APP/Contents/MacOS/EasyFTP"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Vendor/libssh2/LICENSE-*.txt "$APP/Contents/Resources/Licenses/" 2>/dev/null || true

SIGN_ID="${SIGN_IDENTITY:-8D7FBBB7FA351E97AEBEA46F65D73E69C1ADAB89}"
security find-identity -p codesigning 2>/dev/null | grep -q "$SIGN_ID" || SIGN_ID="-"
echo "== sign: $SIGN_ID"
codesign --force --options runtime --timestamp=none --entitlements Resources/EasyFTP.entitlements --sign "$SIGN_ID" "$APP"
codesign --verify --strict "$APP"

# No Homebrew libraries may leak into the binary: it must run on Macs without them.
if otool -L "$APP/Contents/MacOS/EasyFTP" | grep -q /opt/homebrew; then
    echo "!! binary links Homebrew libraries:"; otool -L "$APP/Contents/MacOS/EasyFTP" | grep /opt/homebrew; exit 1
fi

if [[ "${1:-}" == "--zip" ]]; then
    mkdir -p dist
    ditto -c -k --keepParent "$APP" "dist/CloudScale-Easy-FTP-$VERSION.zip"
    echo "== dist/CloudScale-Easy-FTP-$VERSION.zip"
    # Feed for organisations that host updates themselves (S3, MinIO, any web server):
    # upload latest.json and the zip to the same folder. GitHub Releases ignore this file.
    NOTES="${RELEASE_NOTES:-CloudScale Easy FTP $VERSION}"
    python3 -c 'import json,sys; print(json.dumps({"version":sys.argv[1],"zip":sys.argv[2],"notes":sys.argv[3],"published":sys.argv[4]}, indent=2))' \
        "$VERSION" "CloudScale-Easy-FTP-$VERSION.zip" "$NOTES" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > dist/latest.json
    echo "== dist/latest.json"
    exit 0
fi

DEST="$HOME/Applications/CloudScale Easy FTP.app"
mkdir -p "$HOME/Applications"
if pgrep -x EasyFTP >/dev/null; then
    osascript -e 'tell application id "consulting.cloudscale.easyftp" to quit' 2>/dev/null || true
    for _ in $(seq 1 40); do pgrep -x EasyFTP >/dev/null || break; sleep 0.25; done
    pkill -x EasyFTP 2>/dev/null || true
fi
rm -rf "$DEST"
ditto "$APP" "$DEST"
# Re-register the fresh bundle so Launchpad / Apps and Spotlight find it straight away,
# and only this copy: the one in build/ is an intermediate, not an app to launch.
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREG" -u "$APP" 2>/dev/null || true
"$LSREG" -f "$DEST" 2>/dev/null || true
mdimport "$DEST" 2>/dev/null || true
echo "== installed: $DEST"
[[ "${1:-}" == "--no-open" ]] || open "$DEST"
