#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Resize the checked-in macOS master; no image generation or new dependencies.
source="$ROOT/apple/Artwork/AppIcon-macOS.png"
catalog="$ROOT/apple/Apps/macOS/Assets.xcassets"
destination="$catalog/AppIcon.appiconset"
[[ -f "$source" ]] || { echo "Missing icon master: $source" >&2; exit 1; }
sizes=(16 32 64 128 256 512 1024)
mkdir -p "$destination"
cat > "$catalog/Contents.json" <<'JSON'
{
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
for pixels in "${sizes[@]}"; do
    /usr/bin/sips -s format png -z "$pixels" "$pixels" "$source" \
        --out "$destination/AppIcon-$pixels.png" > /dev/null
done

cat > "$destination/Contents.json" <<'JSON'
{
  "images" : [
    { "filename" : "AppIcon-16.png", "idiom" : "mac", "scale" : "1x", "size" : "16x16" },
    { "filename" : "AppIcon-32.png", "idiom" : "mac", "scale" : "2x", "size" : "16x16" },
    { "filename" : "AppIcon-32.png", "idiom" : "mac", "scale" : "1x", "size" : "32x32" },
    { "filename" : "AppIcon-64.png", "idiom" : "mac", "scale" : "2x", "size" : "32x32" },
    { "filename" : "AppIcon-128.png", "idiom" : "mac", "scale" : "1x", "size" : "128x128" },
    { "filename" : "AppIcon-256.png", "idiom" : "mac", "scale" : "2x", "size" : "128x128" },
    { "filename" : "AppIcon-256.png", "idiom" : "mac", "scale" : "1x", "size" : "256x256" },
    { "filename" : "AppIcon-512.png", "idiom" : "mac", "scale" : "2x", "size" : "256x256" },
    { "filename" : "AppIcon-512.png", "idiom" : "mac", "scale" : "1x", "size" : "512x512" },
    { "filename" : "AppIcon-1024.png", "idiom" : "mac", "scale" : "2x", "size" : "512x512" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
