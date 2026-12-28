#!/usr/bin/env bash
set -euo pipefail

# Prints the body of the "## X.Y.Z - date" section of CHANGELOG.md, for the release notes.
# Fails when there is no such section or it has no text.
#
# Usage: ./scripts/changelog-section.sh X.Y.Z [changelog]

VERSION="${1:?usage: changelog-section.sh X.Y.Z [changelog]}"
CHANGELOG="${2:-$(dirname "${BASH_SOURCE[0]}")/../CHANGELOG.md}"

# The version is compared as a whole field, so 1.1.0 never matches 1.1.01 or 11.1.0.
SECTION="$(awk -v version="${VERSION}" '
    /^## / { wanted = ($2 == version && $3 == "-"); next }
    wanted && (NF || started) { started = 1; print }
' "${CHANGELOG}")"

if [[ -z "${SECTION}" ]]; then
    echo "✗ ${CHANGELOG} has no text under a \"## ${VERSION} - date\" heading." >&2
    exit 1
fi
printf '%s\n' "${SECTION}"
