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

# Delete every previously generated PNG first: if generation then
# fails, the build fails instead of actool silently reusing a stale
# cached icon from an earlier build.
rm -f "$SMALL1/layer.png" "$SMALL1/layer@2x.png" \
      "$SMALL2/layer.png" "$SMALL2/layer@2x.png" \
      "$LARGE1/layer.png" "$LARGE2/layer.png" \
      "$TOP/image.png" "$TOP/image@2x.png" \
      "$TOPWIDE/image.png" "$TOPWIDE/image@2x.png"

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
sips -s format png -z 240 400 "$TMP/icon-wide.jpg" --out "$SMALL1/layer.png" >/dev/null
sips -s format png -z 480 800 "$TMP/icon-wide.jpg" --out "$SMALL1/layer@2x.png" >/dev/null
cp "$SMALL1/layer.png" "$SMALL2/layer.png"
cp "$SMALL1/layer@2x.png" "$SMALL2/layer@2x.png"

# App Icon - Large (App Store): 1280x768 @1x only, both layers.
sips -s format png -z 768 1280 "$TMP/icon-wide.jpg" --out "$LARGE1/layer.png" >/dev/null
cp "$LARGE1/layer.png" "$LARGE2/layer.png"

# Top Shelf + Wide, @1x and @2x (center-cropped like the old workflow).
sips -s format png --resampleWidth 1920 "$TMP/icon-wide.jpg" --out "$TMP/top.png" >/dev/null
sips -c 720 1920 "$TMP/top.png" --out "$TOP/image.png" >/dev/null
sips -s format png --resampleWidth 3840 "$TMP/icon-wide.jpg" --out "$TMP/top2x.png" >/dev/null
sips -c 1440 3840 "$TMP/top2x.png" --out "$TOP/image@2x.png" >/dev/null
sips -s format png --resampleWidth 2320 "$TMP/icon-wide.jpg" --out "$TMP/wide.png" >/dev/null
sips -c 720 2320 "$TMP/wide.png" --out "$TOPWIDE/image.png" >/dev/null
sips -s format png --resampleWidth 4640 "$TMP/icon-wide.jpg" --out "$TMP/wide2x.png" >/dev/null
sips -c 1440 4640 "$TMP/wide2x.png" --out "$TOPWIDE/image@2x.png" >/dev/null

# Verify every declared file exists at its exact pixel size.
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
check "$SMALL1/layer.png" 400 240
check "$SMALL1/layer@2x.png" 800 480
check "$SMALL2/layer.png" 400 240
check "$SMALL2/layer@2x.png" 800 480
check "$LARGE1/layer.png" 1280 768
check "$LARGE2/layer.png" 1280 768
check "$TOP/image.png" 1920 720
check "$TOP/image@2x.png" 3840 1440
check "$TOPWIDE/image.png" 2320 720
check "$TOPWIDE/image@2x.png" 4640 1440
