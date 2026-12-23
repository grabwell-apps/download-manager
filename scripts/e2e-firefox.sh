#!/bin/zsh
# Runs the Firefox extension end to end in Firefox against a real, separately branded copy of the app
# ("<APP_NAME> Test"), like scripts/e2e-chrome.sh. Firefox only looks for helpers in
# ~/Library/Application Support/Mozilla/NativeMessagingHosts, so the test helper's file is put there for the run and
# removed afterwards (its own name; nothing else in that folder is touched). Firefox runs headless with a throwaway profile.
#
# Needs: Node, Firefox in /Applications, and the work folder with puppeteer-core (see e2e-chrome.sh).
# Usage: scripts/e2e-firefox.sh [work folder, default /tmp/cft-test]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK=${1:-/tmp/cft-test}
FIREFOX=${FIREFOX:-/Applications/Firefox.app/Contents/MacOS/firefox}
[ -x "$FIREFOX" ] || { echo "Firefox not found at $FIREFOX"; exit 1; }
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
# Test hooks, in the test copy's Firefox extension only: the test page reaches the right-click command and the
# popup's message through them (Firefox's automation can't click menus or open extension pages).
# (A copy outside the app, so the test app's signature stays intact.)
FFEXT="$RUN/firefox-ext"
cp -R "$APP/Contents/Resources/Extensions/firefox" "$FFEXT"
cp "$ROOT"/Extensions/tests/e2e/firefox-hooks/*.js "$FFEXT/"
/usr/bin/python3 -I -c '
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m["background"]["scripts"].append("e2e-background.js")
m["content_scripts"].append({"matches": ["http://127.0.0.1/*"], "js": ["e2e-content.js"], "run_at": "document_idle"})
json.dump(m, open(p, "w"), indent=2)' "$FFEXT/manifest.json"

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
MOZ_HOSTS="$HOME/Library/Application Support/Mozilla/NativeMessagingHosts"
MOZ_HOSTS_EXISTED=$([ -d "$MOZ_HOSTS" ] && echo 1 || echo 0)
cleanup() {
  rm -f "$MOZ_HOSTS/$TEST_HOST.json"
  [ "$MOZ_HOSTS_EXISTED" = 0 ] && rmdir "$MOZ_HOSTS" 2>/dev/null || true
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
mkdir -p "$MOZ_HOSTS"
GECKO_ID=$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["browser_specific_settings"]["gecko"]["id"])' \
  "$FFEXT/manifest.json")
printf '{"name":"%s","description":"test helper","path":"%s","type":"stdio","allowed_extensions":["%s"]}' \
  "$TEST_HOST" "$APP/Contents/MacOS/browser-host" "$GECKO_ID" > "$MOZ_HOSTS/$TEST_HOST.json"
cp "$ROOT/Extensions/tests/e2e/e2e-firefox.mjs" "$WORK/e2e-firefox.mjs"   # resolves puppeteer-core from $WORK
(cd "$WORK" && LIST_WINDOWS="$ROOT/scripts/dev/list-windows.swift" node e2e-firefox.mjs "$FIREFOX" "$FFEXT" "$APP/Contents/MacOS/browser-host" \
  "$RUN/site" "$RUN/dl" "$RUN/out" "$TEST_HOST" "$HOME/Library/Application Support/$TEST_NAME/downloads.json")
echo "Screenshots: $RUN/out"
