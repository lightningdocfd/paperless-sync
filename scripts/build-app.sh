#!/usr/bin/env bash
set -euo pipefail

# Build the Paperless Sync SPM executable and wrap it in a proper .app bundle.
# This is required because MenuBarExtra and UNUserNotificationCenter need
# a valid bundle identifier, which bare SPM executables lack.
#
# SIGNING
# -------
# By default this produces an ad-hoc signed bundle, which runs only on the machine that
# built it. Gatekeeper rejects ad-hoc bundles everywhere else ("Apple cannot check it for
# malicious software"), so ad-hoc is for local development only.
#
# To produce a distributable build you need a paid Apple Developer account:
#
#   SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/build-app.sh
#
# List available identities with:
#   security find-identity -v -p codesigning
#
# NOTARIZATION
# ------------
# Distribution also requires notarization, which requires the hardened runtime (this script
# enables it automatically whenever a real Developer ID identity is used).
#
# Store your credentials ONCE in the keychain — do not put them in this script or in CI env
# vars in plaintext. This command prompts for an app-specific password:
#
#   xcrun notarytool store-credentials "paperlesssync-notary" \
#       --apple-id "you@example.com" --team-id "TEAMID"
#
# Then build and notarize with:
#   SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE="paperlesssync-notary" ./scripts/build-app.sh
#
# Verify the result on a machine that never built it:
#   spctl -a -vvv -t exec "build/Paperless Sync.app"    # expect: accepted, source=Notarized Developer ID

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "${SCRIPT_DIR}")"
APP_NAME="Paperless Sync"
EXECUTABLE_NAME="PaperlessSync"
APP_BUNDLE="${PROJECT_DIR}/build/${APP_NAME}.app"

# Ad-hoc ("-") unless the caller supplies a real identity.
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [[ "${SIGNING_IDENTITY}" == "-" ]]; then
    IS_ADHOC=1
else
    IS_ADHOC=0
fi

if [[ "${IS_ADHOC}" -eq 1 && -n "${NOTARY_PROFILE}" ]]; then
    echo "✗ NOTARY_PROFILE is set but SIGNING_IDENTITY is ad-hoc." >&2
    echo "  Notarization requires a Developer ID Application certificate." >&2
    exit 1
fi

echo "▸ Building ${APP_NAME} (release)..."
cd "${PROJECT_DIR}"
# OPTIMIZE_FOR_SIZE=1 builds with -Osize (smaller binary); default is the standard -O.
EXTRA_SWIFT_FLAGS=()
if [[ "${OPTIMIZE_FOR_SIZE:-0}" == "1" ]]; then
    EXTRA_SWIFT_FLAGS=(-Xswiftc -Osize)
fi
swift build -c release ${EXTRA_SWIFT_FLAGS[@]+"${EXTRA_SWIFT_FLAGS[@]}"} 2>&1

BINARY="$(swift build -c release ${EXTRA_SWIFT_FLAGS[@]+"${EXTRA_SWIFT_FLAGS[@]}"} --show-bin-path)/${EXECUTABLE_NAME}"
if [[ ! -f "${BINARY}" ]]; then
    echo "✗ Binary not found at ${BINARY}" >&2
    exit 1
fi

echo "▸ Creating app bundle at ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${BINARY}" "${APP_BUNDLE}/Contents/MacOS/${EXECUTABLE_NAME}"

# Symbols go to build/PaperlessSync.dSYM (from the unstripped binary) so crash reports stay
# readable; the shipped executable is stripped of local symbols.
echo "▸ Generating dSYM and stripping the executable..."
rm -rf "${PROJECT_DIR}/build/${EXECUTABLE_NAME}.dSYM"
dsymutil "${BINARY}" -o "${PROJECT_DIR}/build/${EXECUTABLE_NAME}.dSYM" || { echo "✗ dsymutil failed" >&2; exit 1; }
strip -x "${APP_BUNDLE}/Contents/MacOS/${EXECUTABLE_NAME}"
cp "${PROJECT_DIR}/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp "${PROJECT_DIR}/Sources/PaperlessSyncCore/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
# GPL-3.0 section 4: every copy of the program carries the license. About > View License reads this file.
cp "${PROJECT_DIR}/LICENSE" "${APP_BUNDLE}/Contents/Resources/LICENSE"
echo -n "APPL????" > "${APP_BUNDLE}/Contents/PkgInfo"

echo "▸ Stripping quarantine attributes..."
xattr -rc "${APP_BUNDLE}"

# The hardened runtime is applied to ad-hoc builds too, not just notarized ones. It is what
# makes a local install cost an attacker something: library validation rejects
# DYLD_INSERT_LIBRARIES and any unsigned dylib, and the absence of `get-task-allow` stops
# another process running as the user from attaching a debugger and reading the Keychain vault
# out of this process's memory. That is the exact "already inside the trust domain" path that
# otherwise makes the app's other credential protections moot, and it needs no Developer ID.
#
# This script previously enabled it only for real identities, citing "Killed: 9" launch
# failures for ad-hoc + hardened runtime. That is stale: verified on macOS 15 that an ad-hoc
# bundle signed with --options runtime reports flags=0x10002(adhoc,runtime) and launches
# normally. If it ever regresses, the symptom is an immediate SIGKILL on launch.
if [[ "${IS_ADHOC}" -eq 1 ]]; then
    echo "▸ Signing ad-hoc + hardened runtime (local only — Gatekeeper will reject this elsewhere)..."
    # --timestamp requires a signing identity; ad-hoc has none.
    CODESIGN_ARGS=(--force --deep --options runtime)
else
    echo "▸ Signing with '${SIGNING_IDENTITY}' + hardened runtime..."
    CODESIGN_ARGS=(--force --deep --timestamp --options runtime)
fi

codesign "${CODESIGN_ARGS[@]}" \
    --sign "${SIGNING_IDENTITY}" \
    --entitlements "${PROJECT_DIR}/Entitlements.plist" \
    "${APP_BUNDLE}"

codesign --verify --strict --verbose=2 "${APP_BUNDLE}"

# Fail the build rather than shipping a bundle that silently lost the hardened runtime: the
# flag is the only thing standing between a local process and this app's Keychain vault, and
# its absence is invisible at runtime.
# Captured rather than piped: `grep -q` exits on the first match, codesign takes SIGPIPE, and
# under `pipefail` the pipeline reports failure even when the flag is present.
SIGNATURE_INFO="$(codesign -d --verbose=2 "${APP_BUNDLE}" 2>&1)"
if [[ "${SIGNATURE_INFO}" != *"flags="*"runtime"* ]]; then
    echo "✗ Hardened runtime missing from the signature — refusing to ship this bundle." >&2
    exit 1
fi

if [[ -n "${NOTARY_PROFILE}" ]]; then
    ZIP_PATH="${PROJECT_DIR}/build/${APP_NAME}.zip"
    echo "▸ Submitting to Apple for notarization (this can take several minutes)..."
    ditto -c -k --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

    # --wait blocks until Apple returns a verdict; non-zero exit on rejection.
    xcrun notarytool submit "${ZIP_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait

    echo "▸ Stapling the notarization ticket..."
    xcrun stapler staple "${APP_BUNDLE}"
    rm -f "${ZIP_PATH}"

    echo "▸ Gatekeeper assessment:"
    spctl -a -vvv -t exec "${APP_BUNDLE}"
fi

echo "✓ Built ${APP_BUNDLE}"
echo ""
if [[ "${IS_ADHOC}" -eq 1 ]]; then
    echo "⚠ Ad-hoc signed: runs on this Mac only. Other Macs will refuse to open it."
    echo "  See the SIGNING section at the top of this script for distributable builds."
elif [[ -z "${NOTARY_PROFILE}" ]]; then
    echo "⚠ Signed with a Developer ID but NOT notarized."
    echo "  Set NOTARY_PROFILE to notarize — Gatekeeper still warns on un-notarized builds."
fi
echo "To run:      open ${APP_BUNDLE}"
echo "To install:  ./scripts/install-app.sh   # /Applications, owned root:wheel"
