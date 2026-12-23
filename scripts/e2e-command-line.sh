#!/bin/zsh
# Tests the command-line tool end to end on a separately named debug copy of the app ("<APP_NAME> CLI Test", its own
# bundle id, settings, download folder and command name), with a local file server. Never touches your own copy,
# your download list or ~/Downloads. Builds with the shared debug cache (BUILD_JOBS compilers, low priority).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/branding.env"
RUN=$(mktemp -d /tmp/e2e-cli.XXXX)
NAME="$APP_NAME CLI Test"; ID="$BUNDLE_ID.clitest"; CMD="${COMMAND_NAME:-cli}-test"
cat > "$RUN/branding.env" <<BRAND
APP_NAME="$NAME"
BUNDLE_ID="$ID"
NATIVE_HOST_NAME="${NATIVE_HOST_NAME}_clitest"
FIREFOX_EXTENSION_ID="clitest-$FIREFOX_EXTENSION_ID"
VERSION="$VERSION"
COMMAND_NAME="$CMD"
BRAND
mkdir -p "$RUN/www" "$RUN/dl"
for f in a:3000000 b:2000000 c:1000000; do head -c ${f#*:} /dev/urandom > "$RUN/www/${f%%:*}.bin"; done
(cd "$ROOT" && BRANDING_FILE="$RUN/branding.env" BUNDLE_TOOLS=0 taskpolicy -b nice -n 15 ./scripts/build-app.sh debug >"$RUN/build.log" 2>&1) \
  || { echo "build failed: $RUN/build.log"; exit 1; }
APP="$ROOT/build/$NAME.app"
T="$APP/Contents/Helpers/$CMD"; SUPPORT="$HOME/Library/Application Support/$NAME"
B=http://127.0.0.1:8790
D="$RUN/dl"
cleanup() {
  pkill -f "$APP/Contents/MacOS/" 2>/dev/null; kill $SERVER ${SLOW:-} 2>/dev/null
  pluginkit -r "$APP/Contents/PlugIns/$NAME Safari Extension.appex" >/dev/null 2>&1
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" >/dev/null 2>&1
  defaults delete $ID >/dev/null 2>&1; rm -rf "$SUPPORT" "$APP" "$RUN"
  rm -f "$HOME/Library/Preferences/$ID.plist"   # the empty file macOS leaves behind
  # The extensions were built under the test name: rebuild them under the real one.
  (cd "$ROOT" && /usr/bin/python3 -I scripts/build-extensions.py >/dev/null)
}
trap cleanup EXIT
/usr/bin/python3 -I -m http.server 8790 --bind 127.0.0.1 --directory "$RUN/www" >"$RUN/server.log" 2>&1 &
SERVER=$!
defaults write $ID downloadFolder "$D"
defaults write $ID notify -bool false
pass=0; fail=0
check() { if eval "$2"; then echo "PASS $1"; pass=$((pass+1)); else echo "FAIL $1"; fail=$((fail+1)); fi; }
waitfor() { for i in $(seq 1 ${2:-60}); do eval "$1" && return 0; /bin/sleep 0.5; done; return 1; }
running() { pgrep -f "$APP/Contents/MacOS/$NAME" >/dev/null; }
/bin/sleep 1
check "--help names the command" '"$T" --help | grep -q "$CMD \[options\] <address>"'
"$T" --bogus >/dev/null 2>&1; code=$?
check "unknown option exits 64 with a message" '[ $code = 64 ] && "$T" --bogus 2>&1 | grep -q "Unknown option --bogus"'
check "app not running yet" '! running'
"$T" -y $B/a.bin
check "--now starts the app and downloads" 'waitfor "[ -f $D/a.bin ]" 60 && cmp -s $D/a.bin $RUN/www/a.bin'
"$T" -y -d $RUN/other -n renamed.bin $B/b.bin
check "--folder and --name" 'waitfor "[ -f $RUN/other/renamed.bin ]" 60 && cmp -s $RUN/other/renamed.bin $RUN/www/b.bin'
"$T" -l $B/c.bin
/bin/sleep 3
check "--later adds it paused, nothing downloaded" '[ ! -f $D/c.bin ] && "$T" --list | grep -E "^Paused +.* c.bin" >/dev/null'
"$T" --list
"$T" --resume-all
check "--resume-all resumes what --later added" 'waitfor "[ -f $D/c.bin ]" 60'
"$T" -l "$B/c.bin?again"; /bin/sleep 2
check "--later again: nothing new downloaded" '[ ! -f "$D/c (2).bin" ]'
"$T" --start-queue
check "--start-queue starts the main queue" 'waitfor "[ -f \"$D/c (2).bin\" ]" 60'
"$T" -y -q "No Such Queue" "$B/a.bin?unknown-queue"
check "an unknown queue falls back to the main one" 'waitfor "[ -f \"$D/a (2).bin\" ]" 40'
ls $D
"$T" "$B/b.bin?ask"
/bin/sleep 4
check "without --now: the start window's download waits, out of the list" '! "$T" --list | grep -q "b.bin?ask\|b (" && ls "$SUPPORT/Starting" | grep -q .'
pkill -f "$APP/Contents/MacOS/$NAME"; waitfor "! running" 20
"$T" -y --quit-when-done "$B/c.bin?quit"
check "--quit-when-done: app started and downloading" 'waitfor running 20'
check "--quit-when-done: app quits after the countdown" 'waitfor "! running" 100'
# Keeping the Mac awake while a (slow) download runs, and letting it sleep again after.
head -c 3000000 /dev/urandom > "$RUN/www/slow.bin"
/usr/bin/python3 -I "$ROOT/scripts/dev/slow-server.py" "$RUN/www" 8791 50000 >/dev/null 2>&1 &
SLOW=$!
/bin/sleep 1
"$T" -y "http://127.0.0.1:8791/slow.bin" >/dev/null
awake() { pmset -g assertions | grep -i "PreventUserIdleSystemSleep" | grep -q "$NAME"; }
check "the Mac is kept awake while downloading" 'waitfor awake 20'
check "and may sleep again once it finished" 'waitfor "[ -f $D/slow.bin ] && ! awake" 60'
kill $SLOW 2>/dev/null

# Links from outside: the app's link scheme, a link file opened with the app (as from the Dock), the Services menu.
starting() { ls "$SUPPORT/Starting" 2>/dev/null | wc -l | tr -d ' '; }
SCHEME=$(/usr/libexec/PlistBuddy -c "Print :DMURLScheme" "$APP/Contents/Info.plist")
n=$(starting)
open "$SCHEME://download?url=$(/usr/bin/python3 -I -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$B/a.bin?scheme")"
check "the link scheme opens the start window" 'waitfor "[ \$(starting) -gt $n ]" 40'
n=$(starting)
/usr/bin/plutil -create xml1 "$RUN/link.webloc" && /usr/bin/plutil -insert URL -string "$B/b.bin?webloc" "$RUN/link.webloc"
open -a "$APP" "$RUN/link.webloc"
check "a .webloc opened with the app opens the start window" 'waitfor "[ \$(starting) -gt $n ]" 40'
n=$(starting)
cat > "$RUN/service.swift" <<'SWIFT'
import AppKit
let board = NSPasteboard(name: NSPasteboard.Name("e2e-service-\(getpid())"))
board.declareTypes([.string], owner: nil)
board.setString(CommandLine.arguments[2], forType: .string)
exit(NSPerformService(CommandLine.arguments[1], board) ? 0 : 1)
SWIFT
/System/Library/CoreServices/pbs -update >/dev/null 2>&1
swift "$RUN/service.swift" "Download with $NAME" "Have a look at $B/c.bin?service please" 2>/dev/null
check "the Services menu item opens the start window" 'waitfor "[ \$(starting) -gt $n ]" 40'
check "the build carries Shortcuts actions" '/usr/bin/python3 -I -c "import json,sys; a=json.load(open(sys.argv[1]))[\"actions\"]; sys.exit(0 if {\"DownloadFileIntent\",\"StartQueueIntent\",\"PauseAllIntent\",\"ResumeAllIntent\"} <= set(a) else 1)" "$APP/Contents/Resources/Metadata.appintents/extract.actionsdata"'
echo "$pass passed, $fail failed"
[ $fail = 0 ]
