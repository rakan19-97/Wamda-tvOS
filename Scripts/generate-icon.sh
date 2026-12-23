#!/bin/sh
# Generate the tvOS app-icon / Top Shelf PNGs into the asset catalog.
#
# Runs as the first build phase of the Wamda target (before actool),
# so the icon is built from the committed base64 masters on EVERY
# build -- it does not depend on any CI/workflow step generating the
# PNGs first. If anything is missing or the wrong size, the build
# fails here instead of silently shipping a white placeholder icon.
#
# Masters (text-only repo): Assets/icon-wide.jpg.b64 (1280x768).
# The wide master is the FULL arched بوابة الضوء doorway (arch and
# floor visible), recomposed 2026-12-22 from the agreed square master
# Assets/icon-square.jpg.b64 by fitting it to frame height and
# extending the stone walls sideways. The previous wide master was a
# zoomed centre crop (arch cut off) and, unchanged since 2026-12-20,
# is why the home-screen logo looked identical across updates while
# only the in-app lockup changed: generation was faithfully
# rebuilding the same old image every time, not a device cache.
# Catalog layout is the standard Xcode tvOS template:
#   AppIcon.brandassets/Contents.json        (no scale at top level)
#   App Icon.imagestack/Layer N.imagestacklayer/Content.imageset/
#       layer.png 400x240 (@1x), layer@2x.png 800x480 (@2x, 4K TV)
#   App Icon - Large.imagestack/.../Content.imageset/layer.png 1280x768
#   Top Shelf Image.imageset/      image.png 1920x720, image@2x.png 3840x1440
#   Top Shelf Image Wide.imageset/ image.png 2320x720, image@2x.png 4640x1440
#
# UPSCALE HONESTY: the master is only 1280x768, so every Top
# Shelf rendition (and nothing else) is an UPSCALE of it --
# 3840x1440 / 4640x1440 files contain no more detail than
# the 1280-wide master, however the pixel dimensions read.
# They exist because actool requires those exact sizes. A
# genuinely sharp Top Shelf needs a >=4640-wide master;
# until one is committed this script says so in the build
# log instead of implying true @2x artwork.
#
# SOURCE-TREE HYGIENE: renditions are generated into a temp
# dir and installed into the asset catalog ONLY when their
# bytes changed. The old script deleted and rewrote every
# PNG in the source tree on every build, dirtying the
# checkout (mtime churn, actool reruns) even when the master
# had not changed. A generation failure still fails the
# build (set -eu + size checks), so stale PNGs are never
# silently shipped.
set -eu

ROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
BRAND="$ROOT/Wamda/Assets.xcassets/AppIcon.brandassets"
MASTER_B64="$ROOT/Assets/icon-wide.jpg.b64"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ ! -s "$MASTER_B64" ]; then
  echo "error: icon master missing: $MASTER_B64" >&2
  exit 1
fi
base64 -D -i "$MASTER_B64" -o "$TMP/icon-wide.jpg"
# Build-log proof of WHICH logo master shipped (icon-cache
# complaints are undiagnosable without it).
MASTER_SHA="$(shasum -a 256 "$MASTER_B64" | awk '{print $1}')"
echo "icon master: $MASTER_SHA"
# Guard against silently reverting to the pre-2026-12-22 zoom-crop
# master (the "logo never changes" bug). A future intentional logo
# change updates this hash list in the same commit as the master.
if [ "$MASTER_SHA" = "bfa8af173f42230628950eecae1c8ef40baff6e0b5d2938a88ef62ea25081e14" ]; then
  echo "error: icon master is the OLD zoom-crop logo; refusing to ship it" >&2
  exit 1
fi
mw="$(sips -g pixelWidth "$TMP/icon-wide.jpg" | awk '/pixelWidth/ {print $2}')"
mh="$(sips -g pixelHeight "$TMP/icon-wide.jpg" | awk '/pixelHeight/ {print $2}')"
if [ "$mw" != "1280" ] || [ "$mh" != "768" ]; then
  echo "error: icon master is ${mw}x${mh}, expected 1280x768" >&2
  exit 1
fi

SMALL1="$BRAND/App Icon.imagestack/Layer 1.imagestacklayer/Content.imageset"
SMALL2="$BRAND/App Icon.imagestack/Layer 2.imagestacklayer/Content.imageset"
LARGE1="$BRAND/App Icon - Large.imagestack/Layer 1.imagestacklayer/Content.imageset"
LARGE2="$BRAND/App Icon - Large.imagestack/Layer 2.imagestacklayer/Content.imageset"
TOP="$BRAND/Top Shelf Image.imageset"
TOPWIDE="$BRAND/Top Shelf Image Wide.imageset"
mkdir -p "$SMALL1" "$SMALL2" "$LARGE1" "$LARGE2" "$TOP" "$TOPWIDE"

# install_if_changed <generated> <destination>: copy only
# when bytes differ, preserving the destination (and its
# mtime) on no-change builds.
install_if_changed() {
  if [ -f "$2" ] && cmp -s "$1" "$2"; then
    echo "icon unchanged: $2"
  else
    cp "$1" "$2"
    echo "icon updated: $2"
  fi
}

# Remove stray PNGs an older workflow may have written directly into
# the .imagestacklayer folders (actool only reads Content.imageset;
# loose files there are unassigned children).
rm -f "$BRAND/App Icon.imagestack/Layer 1.imagestacklayer/layer.png" \
      "$BRAND/App Icon.imagestack/Layer 1.imagestacklayer/layer@2x.png" \
      "$BRAND/App Icon.imagestack/Layer 2.imagestacklayer/layer.png" \
      "$BRAND/App Icon.imagestack/Layer 2.imagestacklayer/layer@2x.png" \
      "$BRAND/App Icon - Large.imagestack/Layer 1.imagestacklayer/layer.png" \
      "$BRAND/App Icon - Large.imagestack/Layer 2.imagestacklayer/layer.png"

# App Icon (home screen): 400x240 @1x + 800x480 @2x, both layers.
# (The doorway scene cannot be split into back/front art, so the two
# layers duplicate the same opaque image, as before.)
sips -s format png -z 240 400 "$TMP/icon-wide.jpg" --out "$TMP/small.png" >/dev/null
sips -s format png -z 480 800 "$TMP/icon-wide.jpg" --out "$TMP/small@2x.png" >/dev/null

# App Icon - Large (App Store): 1280x768 @1x only, both layers.
sips -s format png -z 768 1280 "$TMP/icon-wide.jpg" --out "$TMP/large.png" >/dev/null

# Top Shelf + Wide, @1x and @2x (center-cropped like the old
# workflow). UPSCALED from the 1280x768 master -- see header.
echo "warning: Top Shelf renditions are upscaled from the 1280x768 master; @2x files carry no extra detail" >&2
sips -s format png --resampleWidth 1920 "$TMP/icon-wide.jpg" --out "$TMP/top-raw.png" >/dev/null
sips -c 720 1920 "$TMP/top-raw.png" --out "$TMP/top.png" >/dev/null
sips -s format png --resampleWidth 3840 "$TMP/icon-wide.jpg" --out "$TMP/top2x-raw.png" >/dev/null
sips -c 1440 3840 "$TMP/top2x-raw.png" --out "$TMP/top@2x.png" >/dev/null
sips -s format png --resampleWidth 2320 "$TMP/icon-wide.jpg" --out "$TMP/wide-raw.png" >/dev/null
sips -c 720 2320 "$TMP/wide-raw.png" --out "$TMP/wide.png" >/dev/null
sips -s format png --resampleWidth 4640 "$TMP/icon-wide.jpg" --out "$TMP/wide2x-raw.png" >/dev/null
sips -c 1440 4640 "$TMP/wide2x-raw.png" --out "$TMP/wide@2x.png" >/dev/null

# Verify every generated file at its exact pixel size BEFORE
# touching the source tree.
check() {
  file="$1"; want_w="$2"; want_h="$3"
  if [ ! -s "$file" ]; then
    echo "error: missing icon file: $file" >&2; exit 1
  fi
  w="$(sips -g pixelWidth "$file" | awk '/pixelWidth/ {print $2}')"
  h="$(sips -g pixelHeight "$file" | awk '/pixelHeight/ {print $2}')"
  if [ "$w" != "$want_w" ] || [ "$h" != "$want_h" ]; then
    echo "error: $file is ${w}x${h}, expected ${want_w}x${want_h}" >&2; exit 1
  fi
  echo "icon OK: ${want_w}x${want_h} $file"
}
check "$TMP/small.png" 400 240
check "$TMP/small@2x.png" 800 480
check "$TMP/large.png" 1280 768
check "$TMP/top.png" 1920 720
check "$TMP/top@2x.png" 3840 1440
check "$TMP/wide.png" 2320 720
check "$TMP/wide@2x.png" 4640 1440

# Install into the catalog, only where bytes changed.
install_if_changed "$TMP/small.png" "$SMALL1/layer.png"
install_if_changed "$TMP/small@2x.png" "$SMALL1/layer@2x.png"
install_if_changed "$TMP/small.png" "$SMALL2/layer.png"
install_if_changed "$TMP/small@2x.png" "$SMALL2/layer@2x.png"
install_if_changed "$TMP/large.png" "$LARGE1/layer.png"
install_if_changed "$TMP/large.png" "$LARGE2/layer.png"
install_if_changed "$TMP/top.png" "$TOP/image.png"
install_if_changed "$TMP/top@2x.png" "$TOP/image@2x.png"
install_if_changed "$TMP/wide.png" "$TOPWIDE/image.png"
install_if_changed "$TMP/wide@2x.png" "$TOPWIDE/image@2x.png"
