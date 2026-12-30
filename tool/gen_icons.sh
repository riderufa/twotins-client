#!/bin/sh
# Renders the app icon PNGs from the SVG sources in assets/icon/.
# Runs in Docker, nothing is installed on the host. From the repository root:
#
#   docker run --rm -v "$PWD":/c -w /c alpine:3.25 sh tool/gen_icons.sh
#
# Writes:
#   - ios/Runner/Assets.xcassets/AppIcon.appiconset/*.png: every file listed in
#     Contents.json, opaque RGB (no alpha channel, no rounded corners: iOS masks it)
#   - ios/Runner/Assets.xcassets/LaunchImage.imageset/LaunchImage*.png: 1x/2x/3x
#     launch icon (120 pt, rounded square with transparent corners)
#   - android/app/src/main/res/mipmap-*dpi/ic_launcher.png: legacy icon for
#     launchers without adaptive icons (rounded square, transparent corners)
# The adaptive Android icon (mipmap-anydpi-v26/ic_launcher.xml) uses vector
# drawables that mirror app_icon_foreground.svg and app_icon_monochrome.svg;
# edit them together.
#
# Optional: PREVIEW_DIR=/some/mounted/dir also writes 512 px previews there
# (full icon, Android adaptive icon in a circle mask, monochrome layer).
set -eu

apk add --no-cache rsvg-convert imagemagick >/dev/null

SRC=assets/icon
IOS=ios/Runner/Assets.xcassets/AppIcon.appiconset
IOS_LAUNCH=ios/Runner/Assets.xcassets/LaunchImage.imageset
RES=android/app/src/main/res
CREAM='#EFE8D8'
# The container runs as root; give written files the owner of the sources.
OWNER=$(stat -c %u:%g "$SRC/app_icon.svg")
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Opaque RGB PNG without metadata chunks, so reruns give identical files.
png_rgb() { # <in.png> <out.png>
  magick "$1" -background "$CREAM" -alpha remove -alpha off -strip \
    -define png:exclude-chunks=date,time PNG24:"$2"
  chown "$OWNER" "$2"
}
png_rgba() { # <in.png> <out.png>
  magick "$1" -strip -define png:exclude-chunks=date,time PNG32:"$2"
  chown "$OWNER" "$2"
}

# iOS: sizes come from the file names in Contents.json (Icon-App-<pt>x<pt>@<n>x.png).
grep -o '"Icon-App-[^"]*\.png"' "$IOS/Contents.json" | tr -d '"' | sort -u | while read -r name; do
  px=$(echo "$name" | sed -E 's/^Icon-App-([0-9.]+)x[0-9.]+@([0-9]+)x\.png$/\1 \2/' |
    awk '{ printf "%d", $1 * $2 + 0.5 }')
  rsvg-convert -w "$px" -h "$px" "$SRC/app_icon.svg" -o "$TMP/ios.png"
  png_rgb "$TMP/ios.png" "$IOS/$name"
  echo "ios  $name ${px}px"
done

# iOS launch screen: 120 pt icon with rounded corners (rx 22 of 100) and transparent outside.
sed 's|<rect width="100" height="100" fill|<rect width="100" height="100" rx="22" fill|' \
  "$SRC/app_icon.svg" > "$TMP/launch.svg"
for pair in LaunchImage.png:120 LaunchImage@2x.png:240 LaunchImage@3x.png:360; do
  name=${pair%%:*}; px=${pair#*:}
  rsvg-convert -w "$px" -h "$px" "$TMP/launch.svg" -o "$TMP/launch.png"
  png_rgba "$TMP/launch.png" "$IOS_LAUNCH/$name"
  echo "ios  $name ${px}px"
done

# Legacy Android: the full icon with rounded corners (background rx 12 of 100).
sed 's|<rect width="100" height="100" fill|<rect width="100" height="100" rx="12" fill|' \
  "$SRC/app_icon.svg" > "$TMP/legacy.svg"
for pair in mdpi:48 hdpi:72 xhdpi:96 xxhdpi:144 xxxhdpi:192; do
  dpi=${pair%%:*}; px=${pair#*:}
  rsvg-convert -w "$px" -h "$px" "$TMP/legacy.svg" -o "$TMP/legacy.png"
  png_rgba "$TMP/legacy.png" "$RES/mipmap-$dpi/ic_launcher.png"
  echo "android mipmap-$dpi/ic_launcher.png ${px}px"
done

if [ -n "${PREVIEW_DIR:-}" ]; then
  mkdir -p "$PREVIEW_DIR"
  rsvg-convert -w 512 -h 512 "$SRC/app_icon.svg" -o "$TMP/full.png"
  png_rgb "$TMP/full.png" "$PREVIEW_DIR/icon-full-512.png"
  # Adaptive icon: cream background + foreground, circle mask of 72/108 of the layer
  # (the visible area), with the 66 dp safe zone drawn as a thin guide in a second file.
  rsvg-convert -w 768 -h 768 "$SRC/app_icon_foreground.svg" -o "$TMP/fg.png"
  magick -size 768x768 xc:"$CREAM" "$TMP/fg.png" -composite "$TMP/layer.png"
  magick "$TMP/layer.png" -gravity center -crop 512x512+0+0 +repage "$TMP/visible.png"
  magick -size 512x512 xc:none -fill white -draw 'circle 256,256 256,0' "$TMP/mask.png"
  magick "$TMP/visible.png" "$TMP/mask.png" -alpha off -compose CopyOpacity -composite \
    "$PREVIEW_DIR/icon-android-circle-512.png"
  magick "$TMP/layer.png" -fill none -stroke '#C03030' -strokewidth 2 \
    -draw 'circle 384,384 384,149' -draw 'circle 384,384 384,128' \
    "$PREVIEW_DIR/icon-android-layer-safezone-768.png"
  rsvg-convert -w 768 -h 768 "$SRC/app_icon_monochrome.svg" -o "$TMP/mono.png"
  magick -size 768x768 xc:'#D8E2F0' "$TMP/mono.png" -composite \
    -gravity center -crop 512x512+0+0 +repage "$TMP/monovis.png"
  magick "$TMP/monovis.png" "$TMP/mask.png" -alpha off -compose CopyOpacity -composite \
    "$PREVIEW_DIR/icon-android-monochrome-512.png"
  chown -R "$(stat -c %u:%g "$PREVIEW_DIR")" "$PREVIEW_DIR"
  echo "previews in $PREVIEW_DIR"
fi
