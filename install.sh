#!/bin/bash
# CloudScale Easy FTP installer. Run it as one line pasted into Terminal:
#
#   curl -fsSL https://raw.githubusercontent.com/andrewbakercloudscale/easy-ftp-mac/main/install.sh | bash
#
# Installs (or updates to) the latest release from GitHub. An existing copy is updated where it
# is; otherwise it goes to /Applications, or ~/Applications on an account that cannot write
# there. Needs nothing beyond macOS itself: curl, ditto and codesign are built in.
set -euo pipefail
REPO="andrewbakercloudscale/easy-ftp-mac"
NAME="CloudScale Easy FTP"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CURL=(curl -fsSL --proto '=https' --proto-redir '=https')

stop() { echo; echo "Stopped: $1"; echo; exit 1; }

echo "== Checking this Mac"
OS="$(sw_vers -productVersion)"
if [ "${OS%%.*}" -lt 14 ]; then
  stop "This Mac runs macOS $OS. $NAME needs macOS 14 (Sonoma) or later.
   Update it in System Settings, General, Software Update, then run this again."
fi
if [ "$(uname -m)" != "arm64" ]; then
  stop "$NAME is built for Apple silicon (M1 and later). This Mac has an Intel chip."
fi
if [ -n "${EASY_FTP_APP:-}" ]; then
  APP="$EASY_FTP_APP"
elif [ -d "$HOME/Applications/$NAME.app" ]; then
  APP="$HOME/Applications/$NAME.app"
elif [ -w /Applications ]; then
  APP="/Applications/$NAME.app"
else
  mkdir -p "$HOME/Applications"
  APP="$HOME/Applications/$NAME.app"
fi
echo "   macOS $OS, installing to $APP"

echo "== Downloading the latest release"
URL="$("${CURL[@]}" "https://api.github.com/repos/$REPO/releases/latest" \
  | grep -o '"browser_download_url": *"[^"]*\.zip"' | head -1 | cut -d'"' -f4 || true)"
[ -n "$URL" ] || stop "Could not reach GitHub. Check the internet connection and run this again."
curl -fL --proto '=https' --proto-redir '=https' --progress-bar -o "$TMP/easy-ftp.zip" "$URL"
ditto -x -k "$TMP/easy-ftp.zip" "$TMP/unzipped"
NEW="$(ls -d "$TMP"/unzipped/*.app | head -1)"
[ -d "$NEW" ] || stop "The download holds no app. Nothing was installed."

# Only an app from the publisher: its Apple Developer ID (2.6.0 on), or the self-signed
# certificate releases up to 2.5.1 carry. That one goes once 2.6.0 is the latest release.
PUBLISHER='identifier "consulting.cloudscale.easyftp" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "6FFVAKTKNB"'
OLD_PUBLISHER='identifier "consulting.cloudscale.easyftp" and certificate leaf = H"8d7fbbb7fa351e97aebea46f65d73e69c1adab89"'
codesign --verify --strict --deep -R="$PUBLISHER" "$NEW" 2>/dev/null \
  || codesign --verify --strict --deep -R="$OLD_PUBLISHER" "$NEW" 2>/dev/null \
  || stop "The download is not signed by the expected publisher. Nothing was installed."

echo "== Installing"
if pgrep -x EasyFTP >/dev/null; then
  osascript -e 'tell application id "consulting.cloudscale.easyftp" to quit' 2>/dev/null || true
  for _ in $(seq 1 40); do pgrep -x EasyFTP >/dev/null || break; sleep 0.25; done
  pkill -x EasyFTP 2>/dev/null || true
fi
rm -rf "$APP"
ditto "$NEW" "$APP"

if [ -z "${EASY_FTP_NO_OPEN:-}" ]; then
  echo "== Launching"
  open "$APP"
fi
echo "Done: $NAME $(defaults read "$APP/Contents/Info" CFBundleShortVersionString). Run this again any time to update."
