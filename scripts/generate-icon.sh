#!/usr/bin/env bash
set -euo pipefail

# Regenerates Sources/PaperlessSyncCore/Resources/AppIcon.icns from the committed 1024x1024 PNG
# (Sources/PaperlessSyncCore/Resources/icon.png) using sips and iconutil.

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_ICON="${PROJECT_DIR}/Sources/PaperlessSyncCore/Resources/icon.png"
OUTPUT_ICNS="${PROJECT_DIR}/Sources/PaperlessSyncCore/Resources/AppIcon.icns"
ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"

if [[ ! -f "${SOURCE_ICON}" ]]; then
    echo "✗ Source icon not found at ${SOURCE_ICON}" >&2
    exit 1
fi

mkdir -p "${ICONSET_DIR}"

# name:pixels pairs for every size iconutil expects.
for spec in 16x16:16 16x16@2x:32 32x32:32 32x32@2x:64 128x128:128 128x128@2x:256 \
            256x256:256 256x256@2x:512 512x512:512 512x512@2x:1024; do
    name="${spec%%:*}"
    px="${spec##*:}"
    sips -z "${px}" "${px}" "${SOURCE_ICON}" --out "${ICONSET_DIR}/icon_${name}.png" > /dev/null
done

iconutil -c icns "${ICONSET_DIR}" -o "${OUTPUT_ICNS}"
rm -rf "$(dirname "${ICONSET_DIR}")"

echo "✓ Generated ${OUTPUT_ICNS}"
