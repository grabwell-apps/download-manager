#!/bin/zsh
# Builds the small ffmpeg the app ships for joining video and audio (WebM/VP9/Opus into MKV, TS into MP4). It only
# repackages streams: no encoders, no decoders, no network, LGPL only (no --enable-gpl), linked statically against
# macOS's own libraries. The source is FFmpeg's release tarball, checked against the checksum pinned below (taken
# after verifying FFmpeg's release signature on 15 Dec 2026) and, when gpg is installed, against that signature
# again. The result is cached in build/tools-cache, so this runs once per version and architecture.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=9.1
SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
# FFmpeg release signing key <ffmpeg-devel@ffmpeg.org>
KEY=FCF986EA15E6E293A5644F10B4322F04D67658D8
CACHE=$PWD/build/tools-cache
OUT=$PWD/build/tools
ARCH=$(uname -m)
BIN=$CACHE/ffmpeg-$VERSION-$ARCH
mkdir -p "$CACHE" "$OUT"

if [ ! -x "$BIN" ]; then
  TARBALL=$CACHE/ffmpeg-$VERSION.tar.xz
  if [ ! -f "$TARBALL" ]; then
    curl -fsSL --max-time 600 -o "$TARBALL.download" "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
    mv "$TARBALL.download" "$TARBALL"
  fi
  [ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" = "$SHA256" ] || { rm -f "$TARBALL"; echo "ffmpeg $VERSION: checksum mismatch" >&2; exit 1; }
  GPG=$(command -v gpg || true)
  if [ -n "$GPG" ]; then
    KEYS=$(mktemp -d /tmp/ffmpeg-keys.XXXXXX)
    if curl -fsSL --max-time 60 -o "$KEYS/key.asc" https://ffmpeg.org/ffmpeg-devel.asc &&
       curl -fsSL --max-time 60 -o "$KEYS/sig.asc" "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz.asc"; then
      "$GPG" --batch --no-autostart --homedir "$KEYS" --quiet --import "$KEYS/key.asc" 2>/dev/null
      "$GPG" --batch --no-autostart --homedir "$KEYS" --status-fd 1 --verify "$KEYS/sig.asc" "$TARBALL" 2>/dev/null | grep -q "VALIDSIG $KEY" ||
        { rm -rf "$KEYS"; echo "ffmpeg $VERSION: the release signature doesn't check out" >&2; exit 1; }
    else
      echo "ffmpeg: offline, relying on the pinned checksum" >&2
    fi
    rm -rf "$KEYS"
  fi

  WORK=$(mktemp -d /tmp/ffmpeg-build.XXXXXX)
  trap 'rm -rf "$WORK"' EXIT
  tar -xf "$TARBALL" -C "$WORK"
  cd "$WORK/ffmpeg-$VERSION"
  echo "Building ffmpeg $VERSION (repackaging only; a few minutes, once)…" >&2
  ./configure \
    --disable-everything --disable-autodetect --disable-network --disable-doc --disable-debug \
    --disable-programs --enable-ffmpeg --enable-static --disable-shared \
    --enable-zlib \
    --enable-protocol=file,pipe \
    --enable-demuxer=matroska,mov,mpegts,aac,mp3,ogg,flac,wav,webvtt,srt,ass \
    --enable-muxer=matroska,webm,mp4,mov,ipod,mpegts,mp3,ogg,opus,adts,flac,webvtt,srt,ass \
    --enable-parser=h264,hevc,av1,vp8,vp9,aac,aac_latm,opus,vorbis,mpegaudio,ac3,flac \
    --enable-bsf=aac_adtstoasc,h264_mp4toannexb,hevc_mp4toannexb,vp9_superframe,vp9_superframe_split,extract_extradata,av1_frame_split,null \
    --enable-decoder=webvtt,subrip,ass,ssa,mov_text --enable-encoder=webvtt,subrip,ass,ssa,mov_text \
    --extra-cflags="-mmacosx-version-min=14.0" --extra-ldflags="-mmacosx-version-min=14.0" >/dev/null
  make -j2 ffmpeg >/dev/null
  strip ffmpeg
  cp ffmpeg "$BIN.tmp" && mv "$BIN.tmp" "$BIN"
  cp COPYING.LGPLv2.1 "$CACHE/ffmpeg-COPYING.LGPLv2.1"
  cd - >/dev/null
fi

cp "$BIN" "$OUT/ffmpeg"; chmod 755 "$OUT/ffmpeg"
cp "$CACHE/ffmpeg-COPYING.LGPLv2.1" "$OUT/ffmpeg-COPYING.LGPLv2.1"
echo "ffmpeg $VERSION ($ARCH): $("$OUT/ffmpeg" -hide_banner -version | head -1)"
