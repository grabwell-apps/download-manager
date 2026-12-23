#!/bin/zsh
# Builds the app, its browser helper and the browser extensions, and wraps them in a .app in ./build.
# Every name and identifier comes from branding.env.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${1:-release}
# If Xcode is installed but not set up yet (e.g. licence not accepted), fall back to the Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && ! swift --version >/dev/null 2>&1 && [ -d /Library/Developer/CommandLineTools ]; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi
# BRANDING_FILE=path builds a separately named copy (e.g. for testing) from the same sources and build cache.
source "${BRANDING_FILE:-./branding.env}"
COMMAND_NAME="${COMMAND_NAME:-$(print -r -- "$APP_NAME" | tr -cd '[:alnum:]_-' | tr '[:upper:]' '[:lower:]')}"
[[ "$COMMAND_NAME" =~ '^[A-Za-z0-9_-]+$' ]] || { echo "COMMAND_NAME may only use letters, digits, - and _" >&2; exit 1; }
URL_SCHEME="${URL_SCHEME:-$(print -r -- "$COMMAND_NAME" | tr '[:upper:]_' '[:lower:]-')}"
[[ "$URL_SCHEME" =~ '^[a-z][a-z0-9.+-]*$' ]] || { echo "URL_SCHEME must start with a letter and use a-z, 0-9, . + -" >&2; exit 1; }

# Browser extensions (also yields the Chromium extension ID).
/usr/bin/python3 -I scripts/build-extensions.py
source build/extensions/ids.env

# Video tools shipped inside the app (BUNDLE_TOOLS=0 leaves them out, e.g. for quick test builds).
BUNDLE_TOOLS=${BUNDLE_TOOLS:-1}
[ "$BUNDLE_TOOLS" = 1 ] && ./scripts/fetch-tools.sh
# ffmpeg for joining WebM/VP9/Opus and TS streams, built once from source (BUNDLE_FFMPEG=0 leaves it out).
BUNDLE_FFMPEG=${BUNDLE_FFMPEG:-$BUNDLE_TOOLS}
[ "$BUNDLE_FFMPEG" = 1 ] && ./scripts/build-ffmpeg.sh

# At most BUILD_JOBS compilers at once (default 2), so the build doesn't take over the Mac.
JOBS="${BUILD_JOBS:-2}"
swift build -c "$CONFIG" -j "$JOBS"
BIN_DIR="$(swift build -c "$CONFIG" -j "$JOBS" --show-bin-path)"
APP="build/$APP_NAME.app"
HOST_EXE="browser-host"
# Mac volumes usually ignore case, so "grabwell" would overwrite "Grabwell". The tool lives in
# Contents/Helpers; refuse any name that clashes there or with the bundled tools.
lower() { print -r -- "$1" | tr '[:upper:]' '[:lower:]'; }
[ "$(lower "$APP_NAME")" != "$(lower "$HOST_EXE")" ] || { echo "APP_NAME clashes with $HOST_EXE" >&2; exit 1; }
case "$(lower "$COMMAND_NAME")" in yt-dlp|deno|ffmpeg) echo "COMMAND_NAME clashes with a bundled tool" >&2; exit 1;; esac
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources/Extensions"
cp "$BIN_DIR/MacApp" "$APP/Contents/MacOS/$APP_NAME"
cp "$BIN_DIR/NativeHost" "$APP/Contents/MacOS/$HOST_EXE"
cp "$BIN_DIR/CommandTool" "$APP/Contents/Helpers/$COMMAND_NAME"
if [ "$BUNDLE_TOOLS" = 1 ]; then
  # Kept with their makers' own signatures (Deno's is a Developer ID); the app updates them from there.
  cp build/tools/yt-dlp build/tools/deno "$APP/Contents/Helpers/"
  cp build/tools/bundled-tools.json "$APP/Contents/Resources/"
fi
if [ "$BUNDLE_FFMPEG" = 1 ]; then
  # LGPL: its licence and where its source comes from travel with it.
  cp build/tools/ffmpeg "$APP/Contents/Helpers/"
  mkdir -p "$APP/Contents/Resources/Licenses"
  cp build/tools/ffmpeg-COPYING.LGPLv2.1 "$APP/Contents/Resources/Licenses/ffmpeg-LGPL-2.1.txt"
  cp Packaging/ffmpeg-NOTICE.txt "$APP/Contents/Resources/Licenses/"
fi
cp -R build/extensions/chromium build/extensions/firefox "$APP/Contents/Resources/Extensions/"
[ -f Packaging/AppIcon.icns ] || { swift scripts/make-icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o Packaging/AppIcon.icns; }
cp Packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Translations (Localization/<lang>.lproj, checked with scripts/localization.py); {APP_NAME} becomes the app's name.
LANGS=()
for dir in Localization/*.lproj(N); do
  LANGS+=("${${dir:t}%.lproj}")
  mkdir -p "$APP/Contents/Resources/${dir:t}"
  for file in "$dir"/*(N.); do
    APP_NAME="$APP_NAME" perl -pe 's/\{APP_NAME\}/$ENV{APP_NAME}/g' "$file" > "$APP/Contents/Resources/${dir:t}/${file:t}"
  done
done
LOCALIZATIONS=$(for l in $LANGS; do print -rn -- "<string>$l</string>"; done)

xml() { print -r -- "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleDisplayName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID")</string>
  <key>CFBundleExecutable</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>$LOCALIZATIONS</array>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSHumanReadableCopyright</key><string>$(xml "${COPYRIGHT:-}")</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppleEventsUsageDescription</key><string>$(xml "$APP_NAME") asks System Events to shut down your Mac when you choose “Shut down the Mac” for when downloads finish.</string>
  <key>DMNativeHostName</key><string>$(xml "$NATIVE_HOST_NAME")</string>
  <key>DMNativeHostExecutable</key><string>$HOST_EXE</string>
  <key>DMCommandName</key><string>$COMMAND_NAME</string>
  <key>DMURLScheme</key><string>$URL_SCHEME</string>
  <key>DMUpdateFeed</key><string>$(xml "${UPDATE_FEED_URL:-}")</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>$(xml "$BUNDLE_ID")</string>
    <key>CFBundleURLSchemes</key><array><string>$URL_SCHEME</string></array>
  </dict></array>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>Web Link</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>com.apple.web-internet-location</string><string>com.microsoft.internet-shortcut</string></array>
  </dict></array>
  <key>NSServices</key>
  <array><dict>
    <key>NSMenuItem</key><dict><key>default</key><string>Download with $(xml "$APP_NAME")</string></dict>
    <key>NSMessage</key><string>downloadLinks</string>
    <key>NSPortName</key><string>$(xml "$APP_NAME")</string>
    <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>public.url</string><string>public.file-url</string></array>
    <key>NSRequiredContext</key><dict/>
  </dict></array>
  <key>DMChromeExtensionID</key><string>$CHROMIUM_EXTENSION_ID</string>
  <key>DMFirefoxExtensionID</key><string>$(xml "$FIREFOX_EXTENSION_ID")</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Shortcuts actions (Sources/MacApp/App/Intents.swift): Shortcuts reads them from metadata that Xcode's
# appintentsmetadataprocessor extracts from what the compiler recorded (-emit-const-values in Package.swift).
# Without Xcode the app still works; it just has no Shortcuts actions.
XCODE_DEV="${XCODE_DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null)}"
[ -x "$XCODE_DEV/usr/bin/xcodebuild" ] || XCODE_DEV=/Applications/Xcode.app/Contents/Developer
INTENTS_TOOL=$(DEVELOPER_DIR="$XCODE_DEV" xcrun --find appintentsmetadataprocessor 2>/dev/null || true)
CONFIG_DIR=$([ "$CONFIG" = release ] && echo Release || echo Debug)
CONSTS=$(find .build -path "*/$CONFIG_DIR/MacApp*.build/*" -name "*.swiftconstvalues" 2>/dev/null | sort)
if [ -n "$INTENTS_TOOL" ] && [ -n "$CONSTS" ]; then
  META="build/appintents-$CONFIG"; rm -rf "$META"; mkdir -p "$META"
  print -r -- "$CONSTS" > "$META/consts.txt"
  find "$PWD/Sources/MacApp" -name "*.swift" | sort > "$META/sources.txt"
  TOOLCHAIN="$XCODE_DEV/Toolchains/XcodeDefault.xctoolchain"
  "$INTENTS_TOOL" --output "$APP/Contents/Resources" --toolchain-dir "$TOOLCHAIN" --module-name MacApp \
    --sdk-root "$(DEVELOPER_DIR="$XCODE_DEV" xcrun --sdk macosx --show-sdk-path)" \
    --xcode-version "$(DEVELOPER_DIR="$XCODE_DEV" xcodebuild -version | awk '/Build version/ {print $3}')" \
    --platform-family macOS --deployment-target 14.0 --target-triple "$(uname -m)-apple-macos14.0" \
    --source-file-list "$META/sources.txt" --swift-const-vals-list "$META/consts.txt" \
    --binary-file "$APP/Contents/MacOS/$APP_NAME" --force >"$META/log.txt" 2>&1 \
    || echo "warning: no Shortcuts actions (appintentsmetadataprocessor failed; see $META/log.txt)" >&2
else
  echo "note: no Shortcuts actions in this build (needs Xcode's appintentsmetadataprocessor)" >&2
fi

# Safari: the extension lives in an app extension inside the app. Safari starts it for the extension's
# sendNativeMessage; it passes requests to the app like browser-host does (HelperService). Sandboxed, with exceptions
# for exactly the spool folder (write) and the app's settings (read: sites left to the browser).
APPEX="$APP/Contents/PlugIns/$APP_NAME Safari Extension.appex"
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp "$BIN_DIR/SafariExtension" "$APPEX/Contents/MacOS/SafariExtension"
cp -R build/extensions/safari/ "$APPEX/Contents/Resources/"
cat > "$APPEX/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$APP_NAME") Safari Extension</string>
  <key>CFBundleDisplayName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID").safari-extension</string>
  <key>CFBundleExecutable</key><string>SafariExtension</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHumanReadableDescription</key><string>Send links and videos from Safari to $(xml "$APP_NAME").</string>
  <key>DMAppName</key><string>$(xml "$APP_NAME")</string>
  <key>DMAppBundleID</key><string>$(xml "$BUNDLE_ID")</string>
  <key>DMAppVersion</key><string>$(xml "$VERSION")</string>
  <key>DMNativeHostName</key><string>$(xml "$NATIVE_HOST_NAME")</string>
  <key>NSExtension</key>
  <dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.Safari.web-extension</string>
    <key>NSExtensionPrincipalClass</key><string>SafariWebExtensionHandler</string>
  </dict>
</dict>
</plist>
PLIST
plutil -lint "$APPEX/Contents/Info.plist" >/dev/null
cat > build/safari-extension.entitlements <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.temporary-exception.files.home-relative-path.read-write</key>
  <array><string>/Library/Application Support/$(xml "$APP_NAME")/Incoming/</string></array>
  <key>com.apple.security.temporary-exception.shared-preference.read-only</key>
  <array><string>$(xml "$BUNDLE_ID")</string></array>
</dict>
</plist>
PLIST

# Debug symbols and local symbol names out of our own executables (they would otherwise carry this Mac's build paths
# into the release). yt-dlp and Deno keep their makers' own builds and signatures.
for exe in "$APP/Contents/MacOS/$APP_NAME" "$APP/Contents/MacOS/$HOST_EXE" "$APP/Contents/Helpers/$COMMAND_NAME" \
           "$APPEX/Contents/MacOS/SafariExtension" "$APP/Contents/Helpers/ffmpeg"; do
  if [ -f "$exe" ]; then strip -S -x "$exe"; fi
done

# Sign the insides first, then the bundle.
# Signing: our self-signed "Grabwell Utilities" certificate when this Mac has it (the app keeps its macOS permissions
# and Keychain access across updates), otherwise ad hoc. Setup and backup: ~/.grabwell-signing/README.txt.
SIGN_DIR="${GRABWELL_SIGNING_DIR:-$HOME/.grabwell-signing}"
SIGN_KC="$HOME/Library/Keychains/grabwell-signing.keychain-db"
if [ -f "$SIGN_DIR/keychain-password.txt" ] && [ -f "$SIGN_KC" ]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password.txt")" "$SIGN_KC"
  SIGN_ARGS=(--keychain "$SIGN_KC" --sign "Grabwell Utilities")
else
  SIGN_ARGS=(--sign -)
fi
codesign --force "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/$HOST_EXE" >/dev/null
codesign --force "${SIGN_ARGS[@]}" "$APP/Contents/Helpers/$COMMAND_NAME" >/dev/null
[ -f "$APP/Contents/Helpers/ffmpeg" ] && codesign --force "${SIGN_ARGS[@]}" "$APP/Contents/Helpers/ffmpeg" >/dev/null
codesign --force "${SIGN_ARGS[@]}" --entitlements build/safari-extension.entitlements "$APPEX" >/dev/null
codesign --force "${SIGN_ARGS[@]}" "$APP" >/dev/null
echo "Built $APP"
