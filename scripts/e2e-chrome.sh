#!/bin/zsh
# Runs the extension end to end in Chrome for Testing against a real, separately branded copy of the app
# ("<APP_NAME> Test", its own bundle id and helper name), so a copy of the app you have open is never involved.
#
# Needs: Node, and a work folder holding puppeteer-core and Chrome for Testing:
#   mkdir -p $WORK && cd $WORK && npm i puppeteer-core@24 @puppeteer/browsers@2
#   npx browsers install chrome@stable --path $WORK/browsers   (if the unpacked app is incomplete, re-extract the zip with ditto -x -k)
# Usage: scripts/e2e-chrome.sh [work folder, default /tmp/cft-test]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK=${1:-/tmp/cft-test}
CHROME=$(find "$WORK/browsers" -path '*Contents/MacOS/Google Chrome for Testing' -type f | head -1)
[ -x "$CHROME" ] || { echo "Chrome for Testing not found under $WORK/browsers"; exit 1; }
RUN=$(mktemp -d /tmp/e2e-run.XXXX)

# A test-branded copy of the app: the rename mechanism doubles as test isolation.
rsync -a --exclude .build --exclude build "$ROOT/" "$RUN/app/"
source "$ROOT/branding.env"
TEST_NAME="$APP_NAME Test"; TEST_ID="$BUNDLE_ID.e2e-test"; TEST_HOST="${NATIVE_HOST_NAME}_e2e_test"
sed -i '' -e "s/^APP_NAME=.*/APP_NAME=\"$TEST_NAME\"/" -e "s/^BUNDLE_ID=.*/BUNDLE_ID=\"$TEST_ID\"/" \
  -e "s/^NATIVE_HOST_NAME=.*/NATIVE_HOST_NAME=\"$TEST_HOST\"/" "$RUN/app/branding.env"
# Without the bundled video tools: faster, and it checks what the app says when they're missing.
(cd "$RUN/app" && BUNDLE_TOOLS=0 ./scripts/build-app.sh >/dev/null)
APP="$RUN/app/build/$TEST_NAME.app"

# Test site: pages from the repo, generated media and files.
mkdir -p "$RUN/site/media" "$RUN/site/files" "$RUN/dl" "$RUN/out"
cp "$ROOT"/Extensions/tests/e2e/site/*.html "$RUN/site/"
swiftc -O "$ROOT/Extensions/tests/e2e/make-video.swift" -o "$RUN/make-video" 2>/dev/null
"$RUN/make-video" "$RUN/site/media/sample-clip.mp4" >/dev/null
head -c 6000000 /dev/urandom > "$RUN/site/files/sample-archive.zip"
head -c 2500000 /dev/urandom > "$RUN/site/files/notes.pdf"
head -c 300000 /dev/urandom > "$RUN/site/files/readme.txt"   # a type the extension doesn't take over
head -c 6600 /dev/urandom > "$RUN/site/media/ui-sound.mp3"
# An HLS stream: a master playlist, one quality, three pieces.
mkdir -p "$RUN/site/hls/v"
for i in 0 1 2; do head -c 400000 /dev/urandom > "$RUN/site/hls/v/seg$i.ts"; done
printf '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"\nv/index.m3u8\n' > "$RUN/site/hls/master.m3u8"
printf '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:4,\nseg0.ts\n#EXTINF:4,\nseg1.ts\n#EXTINF:4,\nseg2.ts\n#EXT-X-ENDLIST\n' > "$RUN/site/hls/v/index.m3u8"

defaults write "$TEST_ID" downloadFolder "$RUN/dl"
defaults write "$TEST_ID" videoQuality best   # videos from the browser start at once (no quality sheet)
defaults write "$TEST_ID" showStartWindow -bool false   # links start at once (a start window keeps them until answered)
defaults write "$TEST_ID" testExploreGrabsAtOnce -bool true   # "Explore this site" explores at once (no one to click Explore)
cleanup() {
  pkill -f "$APP/Contents/MacOS/" 2>/dev/null || true
  # Forget the test copy (and its Safari extension), so Safari never lists it.
  pluginkit -r "$APP/Contents/PlugIns/$TEST_NAME Safari Extension.appex" >/dev/null 2>&1 || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" >/dev/null 2>&1 || true
  defaults delete "$TEST_ID" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$TEST_ID.plist"   # the empty file macOS leaves behind
  rm -rf "$HOME/Library/Application Support/$TEST_NAME"
  rm -rf "$RUN/app"   # the app copy built for the test (hundreds of MB); screenshots stay in $RUN/out
}
trap cleanup EXIT
cp "$ROOT/Extensions/tests/e2e/e2e-chrome.mjs" "$WORK/e2e-chrome.mjs"   # resolves puppeteer-core from $WORK
(cd "$WORK" && SHOOT_WINDOWS="$ROOT/scripts/dev/shoot-windows.swift" LIST_WINDOWS="$ROOT/scripts/dev/list-windows.swift" node e2e-chrome.mjs "$CHROME" "$APP/Contents/Resources/Extensions/chromium" "$APP/Contents/MacOS/browser-host" \
  "$RUN/site" "$RUN/dl" "$RUN/out" "$TEST_HOST" "$HOME/Library/Application Support/$TEST_NAME/downloads.json")
echo "Screenshots: $RUN/out"
