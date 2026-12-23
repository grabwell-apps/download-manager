#!/bin/zsh
# Builds a separately named "<APP_NAME> Preview" copy (own bundle id, settings and data), sends it one link from a
# slow local server, opens a window, and screenshots only that copy's windows. Never touches your own copy.
# Usage: scripts/dev/preview-windows.sh <window: start|links|progress|properties|settings-<tab>|grabber|…> [seconds to wait] [defaults key=value …]
# Environment: PREVIEW_LANG=ar (the app's language), PREVIEW_SIZE=min or 640x300 (each window sized so, as far as it
# allows), PREVIEW_BUILD=<folder> (build the copy there once and reuse it on later runs; delete the folder when done).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WINDOW=${1:-start}; WAIT=${2:-5}; shift $(( $# > 2 ? 2 : $# ))
RUN=$(mktemp -d /tmp/preview.XXXX)
source "$ROOT/branding.env"
NAME="$APP_NAME Preview"; ID="$BUNDLE_ID.preview"
APPDIR="$RUN/app"
if [ -n "${PREVIEW_BUILD:-}" ]; then APPDIR="$PREVIEW_BUILD"; fi
if [ ! -d "$APPDIR/build/$NAME.app" ]; then
  rsync -a --exclude .build --exclude build "$ROOT/" "$APPDIR/"
  sed -i '' -e "s/^APP_NAME=.*/APP_NAME=\"$NAME\"/" -e "s/^BUNDLE_ID=.*/BUNDLE_ID=\"$ID\"/" \
    -e "s/^NATIVE_HOST_NAME=.*/NATIVE_HOST_NAME=\"${NATIVE_HOST_NAME}_preview\"/" "$APPDIR/branding.env"
  (cd "$APPDIR" && BUNDLE_TOOLS=0 nice -n 15 ./scripts/build-app.sh >/dev/null 2>&1)
fi
mkdir -p "$RUN/www" "$RUN/dl" "$RUN/shots"
FILE=sample-disc.iso
head -c 40000000 /dev/urandom > "$RUN/www/$FILE"
if [ "$WINDOW" = zip-contents ]; then
  # A zip whose list of files the start window reads before downloading.
  FILE=sample-photos.zip
  mkdir -p "$RUN/zip/Holiday 2026/raw"
  for n in 01 02 03 04 05; do head -c $((n * 300000)) /dev/urandom > "$RUN/zip/Holiday 2026/IMG_00$n.jpg"; done
  mv "$RUN/www/sample-disc.iso" "$RUN/zip/Holiday 2026/raw/video.mov"
  print "Trip notes" > "$RUN/zip/Holiday 2026/notes.txt"
  (cd "$RUN/zip" && /usr/bin/zip -q -0 -r "$RUN/www/$FILE" "Holiday 2026")
fi
if [[ "$WINDOW" = grabber* ]]; then
  # A small site for the grabber to explore.
  mkdir -p "$RUN/www/docs" "$RUN/www/img"
  for n in 1 2 3; do head -c $((n * 90000)) /dev/urandom > "$RUN/www/img/photo-$n.jpg"; done
  head -c 300000 /dev/urandom > "$RUN/www/docs/manual.pdf"
  print '<html><head><title>Docs</title></head><body><a href="manual.pdf">Manual</a> <img src="../img/photo-3.jpg"></body></html>' > "$RUN/www/docs/index.html"
  print '<html><head><title>Sample site</title></head><body><h1>Sample</h1><a href="docs/index.html">Docs</a>
<img src="img/photo-1.jpg"> <img src="img/photo-2.jpg"> <a href="sample-disc.iso">Disc image</a></body></html>' > "$RUN/www/index.html"
fi
/usr/bin/python3 -I "$ROOT/scripts/dev/slow-server.py" "$RUN/www" 8766 400000 >/dev/null 2>&1 &
SERVER=$!
SUPPORT="$HOME/Library/Application Support/$NAME"
cleanup() {
  [ -n "${PREVIEW_KEEP:-}" ] && { echo "Kept running: $RUN (server pid $SERVER)"; return; }
  pkill -f "$APPDIR/build/$NAME.app/Contents/MacOS/" 2>/dev/null || true
  pluginkit -r "$APPDIR/build/$NAME.app/Contents/PlugIns/$NAME Safari Extension.appex" >/dev/null 2>&1 || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APPDIR/build/$NAME.app" >/dev/null 2>&1 || true
  kill $SERVER 2>/dev/null || true
  defaults delete "$ID" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$ID.plist"   # the empty file macOS leaves behind
  rm -rf "$SUPPORT" "$RUN/app" "$RUN/www" "$RUN/dl" "$RUN/zip"
}
trap cleanup EXIT
defaults write "$ID" downloadFolder "$RUN/dl"
defaults write "$ID" connections -int 4
if [ -n "${PREVIEW_LANG:-}" ]; then defaults write "$ID" AppleLanguages -array "$PREVIEW_LANG"; fi
for kv in "$@"; do
  key=${kv%%=*}; value=${kv#*=}
  case "$value" in
    true|false) defaults write "$ID" "$key" -bool "$value" ;;
    <->) defaults write "$ID" "$key" -int "$value" ;;
    *) defaults write "$ID" "$key" "$value" ;;
  esac
done
open -n --env "APP_PREVIEW_WINDOW=$WINDOW" --env "APP_PREVIEW_SIZE=${PREVIEW_SIZE:-}" "$APPDIR/build/$NAME.app"
sleep 3
mkdir -p "$SUPPORT/Incoming"
if [ "$WINDOW" = links ]; then
  # "Download All Links": a list to pick from.
  L='{"url":"http://127.0.0.1:8766/'"$FILE"'","text":"Disc image"},{"url":"http://127.0.0.1:8766/docs/manual-2026-final-version.pdf","text":"Manual"},{"url":"http://127.0.0.1:8766/img/photo-1.jpg","text":"Photo","image":true},{"url":"http://127.0.0.1:8766/music/track.mp3","text":"Track"}'
  printf '%s' '{"type":"download","kind":"links","items":['"$L"'],"pageURL":"http://127.0.0.1:8766/","pageTitle":"Sample page","browser":"chrome"}' > "$SUPPORT/Incoming/p.tmp"
else
  printf '%s' '{"type":"download","kind":"capture","items":[{"url":"http://127.0.0.1:8766/'"$FILE"'","referrer":"http://127.0.0.1:8766/"}],"browser":"chrome"}' > "$SUPPORT/Incoming/p.tmp"
fi
mv "$SUPPORT/Incoming/p.tmp" "$SUPPORT/Incoming/p.json"
sleep "$WAIT"
pgrep -fl "$NAME.app" || echo "app not running"
swift "$ROOT/scripts/dev/shoot-windows.swift" "$NAME" "$RUN/shots" "$WINDOW${PREVIEW_LANG:+-$PREVIEW_LANG}${PREVIEW_SIZE:+-$PREVIEW_SIZE}"
if [ -z "$(ls "$RUN/shots")" ]; then
  echo "No windows on screen to capture (is the screen locked, or the app on another Space?)"
else
  echo "Screenshots in $RUN/shots"
fi
