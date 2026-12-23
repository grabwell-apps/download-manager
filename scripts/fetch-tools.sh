#!/bin/zsh
# Fetches the video helper tools the app ships with: yt-dlp (stable) and Deno, the newest releases at build time.
# Each download is checked against the checksum its project publishes. Results go to build/tools
# (yt-dlp, deno, bundled-tools.json); downloads are cached in build/tools-cache so rebuilds don't fetch again.
# The app updates them itself afterwards (Settings › Video), so a build only sets the starting versions.
# Offline, the newest cached versions are used.
set -euo pipefail
cd "$(dirname "$0")/.."
CACHE=build/tools-cache
OUT=build/tools
mkdir -p "$CACHE" "$OUT"
case "$(uname -m)" in
  arm64) DENO_ASSET=deno-aarch64-apple-darwin.zip ;;
  *) DENO_ASSET=deno-x86_64-apple-darwin.zip ;;
esac

# Prints "<tag> <asset url> <checksum-file url>" for a repository's latest release.
release() {
  curl -fsSL --max-time 30 -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$1/releases/latest" |
    /usr/bin/python3 -I -c '
import json, sys
release = json.load(sys.stdin)
assets = {a["name"]: a["browser_download_url"] for a in release.get("assets", [])}
name, sums = sys.argv[1], sys.argv[2]
if name not in assets or sums not in assets: sys.exit("release has no " + name)
print(release["tag_name"], assets[name], assets[sums])' "$2" "$3"
}

# The checksum for a file name in a checksum file ("<hash>  <name>" lines, or a bare hash).
expected_hash() {
  curl -fsSL --max-time 30 "$1" | /usr/bin/python3 -I -c '
import sys
name = sys.argv[1]
for line in sys.stdin.read().splitlines():
    parts = line.split()
    if len(parts) == 1 and len(parts[0]) == 64: print(parts[0]); break
    if len(parts) >= 2 and parts[-1].lstrip("*") == name: print(parts[0]); break
else: sys.exit("no checksum for " + name)' "$2"
}

# fetch <repository> <asset> <checksum asset> <cache name>: sets TAG and FILE.
fetch() {
  local info tag url sums want file
  if info=$(release "$1" "$2" "$3" 2>/dev/null); then
    tag=${info%% *}; url=$(echo "$info" | cut -d' ' -f2); sums=$(echo "$info" | cut -d' ' -f3)
    file="$CACHE/$4-$tag"
    if [ ! -f "$file" ]; then
      want=$(expected_hash "$sums" "$2")
      curl -fsSL --max-time 600 -o "$file.download" "$url"
      [ "$(shasum -a 256 "$file.download" | cut -d' ' -f1)" = "$want" ] || { rm -f "$file.download"; echo "Checksum mismatch for $2 $tag" >&2; exit 1; }
      mv "$file.download" "$file"
    fi
  else
    file=$(ls -t "$CACHE/$4-"* 2>/dev/null | grep -v '\.download$' | head -1 || true)
    [ -n "$file" ] || { echo "Can't reach GitHub and nothing is cached for $4" >&2; exit 1; }
    tag=${file#"$CACHE/$4-"}
    echo "Offline: using cached $4 $tag" >&2
  fi
  TAG=$tag; FILE=$file
}

fetch yt-dlp/yt-dlp yt-dlp_macos SHA2-256SUMS yt-dlp
YT_TAG=$TAG
cp "$FILE" "$OUT/yt-dlp"; chmod 755 "$OUT/yt-dlp"

fetch denoland/deno "$DENO_ASSET" "$DENO_ASSET.sha256sum" "$DENO_ASSET"
DENO_TAG=$TAG
rm -rf "$OUT/deno-unpack"; mkdir "$OUT/deno-unpack"
ditto -x -k "$FILE" "$OUT/deno-unpack"
mv -f "$OUT/deno-unpack/deno" "$OUT/deno"; rm -rf "$OUT/deno-unpack"; chmod 755 "$OUT/deno"

printf '{"ytDLPVersion":"%s","denoVersion":"%s"}\n' "$YT_TAG" "$DENO_TAG" > "$OUT/bundled-tools.json"
echo "Video tools: yt-dlp $YT_TAG, Deno $DENO_TAG"
