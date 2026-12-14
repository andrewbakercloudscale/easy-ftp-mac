#!/usr/bin/env bash
# Builds CloudScale Easy FTP.app, signs it, and installs it to ~/Applications.
#
#   bash scripts/build-app.sh             # test (unit tests only), build, bundle, sign, install, launch
#   bash scripts/build-app.sh --no-open   # same, without launching
#   SKIP_TESTS=1 bash scripts/build-app.sh
#
#   bash scripts/build-app.sh --zip       # release: notarise, staple, zip and feed in dist/
#
# Signed with the publisher's Apple Developer ID (team 6FFVAKTKNB, same as System Sentinel) since
# 2.6.0. Installed copies only accept updates from that team, so a release never uses another
# signer. An organisation shipping its own build sets SIGN_IDENTITY to its own certificate, and
# NOTARY_PROFILE too if that is a Developer ID it wants notarised.
# Notarising uses the keychain profile NOTARY_PROFILE (default: system-sentinel), made once with
#   xcrun notarytool store-credentials system-sentinel --apple-id you@example.com --team-id 6FFVAKTKNB
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -f Vendor/libssh2/lib/libssh2.a ]] || bash scripts/vendor-deps.sh

PUBLISHER_TEAM="6FFVAKTKNB"
[[ -n "${SIGN_IDENTITY:-}" ]] || NOTARY_PROFILE="${NOTARY_PROFILE:-system-sentinel}"
SIGN_ID="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -v t="($PUBLISHER_TEAM)" '/"Developer ID Application: / && index($0, t) {print $2; exit}')}"
if [[ "${1:-}" == "--zip" ]]; then
    [[ -n "$SIGN_ID" ]] || { echo "!! a release must be signed with team $PUBLISHER_TEAM's Developer ID Application certificate"; exit 1; }
    [[ -z "${NOTARY_PROFILE:-}" ]] || xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || { echo "!! notarisation profile '$NOTARY_PROFILE' does not work, not releasing"; exit 1; }
fi
SIGN_ID="${SIGN_ID:--}"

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

echo "== sign: $SIGN_ID"
# Apple notarises only what carries its secure timestamp; local builds do without the network.
TS="--timestamp=none"; [[ "${1:-}" == "--zip" && -n "${NOTARY_PROFILE:-}" ]] && TS="--timestamp"
codesign --force --options runtime "$TS" --entitlements Resources/EasyFTP.entitlements --sign "$SIGN_ID" "$APP"
codesign --verify --strict "$APP"

# No Homebrew libraries may leak into the binary: it must run on Macs without them.
if otool -L "$APP/Contents/MacOS/EasyFTP" | grep -q /opt/homebrew; then
    echo "!! binary links Homebrew libraries:"; otool -L "$APP/Contents/MacOS/EasyFTP" | grep /opt/homebrew; exit 1
fi

if [[ "${1:-}" == "--zip" ]]; then
    mkdir -p dist
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        echo "== notarise"
        ditto -c -k --keepParent "$APP" build/notarise.zip
        ID="$(xcrun notarytool submit build/notarise.zip --keychain-profile "$NOTARY_PROFILE" --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
        rm -f build/notarise.zip
        echo "   submission $ID"
        # Asked again until Apple answers: a dropped connection or a slow review never strands a
        # release. NOTARY_WAIT_HOURS (default 48) is the most it waits.
        STATUS=""
        END=$(( $(date +%s) + ${NOTARY_WAIT_HOURS:-48} * 3600 ))
        while (( $(date +%s) < END )); do
            STATUS="$(xcrun notarytool info "$ID" --keychain-profile "$NOTARY_PROFILE" --output-format json 2>/dev/null \
                | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' 2>/dev/null || true)"
            [[ "$STATUS" == "In Progress" || -z "$STATUS" ]] || break
            sleep 60
        done
        echo "   Apple: ${STATUS:-no answer}"
        if [[ "$STATUS" != "Accepted" ]]; then
            xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE" 2>/dev/null | head -40 || true
            echo "!! not notarised ($ID: ${STATUS:-no answer}), not releasing"; exit 1
        fi
        # The ticket goes inside the app, so it opens without asking Apple. Fails if it was refused.
        xcrun stapler staple "$APP"
        spctl --assess --type execute --verbose "$APP"
    fi
    ditto -c -k --keepParent "$APP" "dist/CloudScale-Easy-FTP-$VERSION.zip"
    echo "== dist/CloudScale-Easy-FTP-$VERSION.zip"
    # The same zip under a name that never changes, uploaded to every release beside the versioned
    # one: the Download buttons link to releases/latest/download/CloudScale-Easy-FTP.zip.
    cp "dist/CloudScale-Easy-FTP-$VERSION.zip" dist/CloudScale-Easy-FTP.zip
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
