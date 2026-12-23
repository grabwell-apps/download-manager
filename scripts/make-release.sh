#!/bin/zsh
# Packages a built app for installing without the source: build/release/<APP_NAME>-<VERSION>.dmg (the app, with the
# Safari extension inside it, and a link to Applications), the Chromium extension (.zip, for Load Unpacked), the
# Firefox add-on (.xpi), the Safari web extension's files (.zip, for reference: Safari installs it from the app),
# INSTALL.txt and SHA256SUMS.txt.
# Run ./scripts/build-app.sh first (it builds build/<APP_NAME>.app and build/extensions).
set -euo pipefail
cd "$(dirname "$0")/.."
source "${BRANDING_FILE:-./branding.env}"
APP="build/$APP_NAME.app"
[ -d "$APP" ] || { echo "No $APP: run ./scripts/build-app.sh first" >&2; exit 1; }
for b in chromium firefox safari; do
  [ -f "build/extensions/$b/manifest.json" ] || { echo "No build/extensions/$b: run ./scripts/build-app.sh first" >&2; exit 1; }
done
BUILT=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
[ "$BUILT" = "$VERSION" ] || { echo "$APP is version $BUILT, branding.env says $VERSION: rebuild first" >&2; exit 1; }
codesign --verify --deep "$APP"

OUT=build/release
NAME="$APP_NAME-$VERSION"
rm -rf "$OUT"; mkdir -p "$OUT"

# Install notes, shipped in the disk image and next to it.
cat > "$OUT/INSTALL.txt" <<NOTES
$APP_NAME $VERSION: installing

1. Open $NAME.dmg and drag $APP_NAME to Applications.
2. The app isn't signed with an Apple Developer ID, so the first time macOS refuses to open it. Either:
   - open it once, then System Settings › Privacy & Security › "Open Anyway"; or
   - in Terminal: xattr -dr com.apple.quarantine "/Applications/$APP_NAME.app"
3. Browsers: in $APP_NAME, Settings › Browsers › Connect, then add the extension to each browser.
   - Chrome, Edge, Brave, Vivaldi: unzip $NAME-chrome.zip into a folder you keep, then the browser's Extensions page ›
     Developer mode › Load Unpacked › that folder. (The same folder is inside the app:
     $APP_NAME.app/Contents/Resources/Extensions/chromium.)
   - Firefox: about:debugging › This Firefox › Load Temporary Add-on › $NAME-firefox.xpi. It lasts until Firefox
     quits; a permanent install needs the add-on signed by Mozilla (or Firefox Developer Edition with
     xpinstall.signatures.required set to false).
   - Safari: the extension is inside the app. Safari › Settings › Advanced › "Show features for web developers",
     then allow unsigned extensions (Safari › Settings › Developer, or the Develop menu, depending on the Safari
     version; Safari asks again after it restarts), then Safari › Settings › Extensions › turn on $APP_NAME.
     $NAME-safari-web-extension.zip holds the same files, for reference only.
Requires macOS 14 or later, Apple silicon or Intel matching the Mac it was built on ($(uname -m)).
NOTES

# Disk image: the app (copied with ditto so signatures and attributes stay intact), Applications, the notes.
STAGE=$(mktemp -d "/tmp/$APP_NAME-dmg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
cp "$OUT/INSTALL.txt" "$STAGE/INSTALL.txt"
hdiutil create -quiet -volname "$APP_NAME $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 \
  "$OUT/$NAME.dmg"
hdiutil verify -quiet "$OUT/$NAME.dmg"

# Extensions: files at the top of each archive, as the browsers expect.
(cd build/extensions/chromium && zip -qrX "$OLDPWD/$OUT/$NAME-chrome.zip" .)
(cd build/extensions/firefox && zip -qrX "$OLDPWD/$OUT/$NAME-firefox.xpi" .)
(cd build/extensions/safari && zip -qrX "$OLDPWD/$OUT/$NAME-safari-web-extension.zip" .)

(cd "$OUT" && shasum -a 256 "$NAME.dmg" "$NAME-chrome.zip" "$NAME-firefox.xpi" "$NAME-safari-web-extension.zip" INSTALL.txt > SHA256SUMS.txt)
ls -l "$OUT"
