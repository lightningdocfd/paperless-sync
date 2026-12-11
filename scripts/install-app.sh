#!/usr/bin/env bash
set -euo pipefail

# Install build/Paperless Sync.app to /Applications, owned by root.
#
# WHY ROOT
# --------
# A bundle in /Applications is created owned by the installing user (you:admin, mode 755).
# That means any process running as you can overwrite the executable, re-sign it ad-hoc — no
# Developer ID needed, since the local machine accepts its own ad-hoc signatures — and be
# running arbitrary code inside an app that holds your Paperless credentials, with no prompt
# of any kind. Every other credential protection in this app is downstream of that.
#
# Owning it root:wheel means replacing the binary requires an authenticated escalation. It
# does not stop someone who already has root, and it is not a substitute for the hardened
# runtime (which build-app.sh applies) — it closes the cheaper of the two paths.
#
# The app runs as you and only ever reads its own bundle, so root ownership costs nothing at
# runtime. Settings, the queue database, and the LaunchAgent all live under ~/Library.
#
# Re-run this after every build — a plain `cp` would restore your own ownership.
#
# Usage:
#   ./scripts/install-app.sh            # prompts for your password via sudo
#   DEST=/some/other/dir ./scripts/install-app.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "${SCRIPT_DIR}")"
APP_NAME="Paperless Sync"
EXECUTABLE_NAME="PaperlessSync"
APP_BUNDLE="${PROJECT_DIR}/build/${APP_NAME}.app"
DEST="${DEST:-/Applications}"
INSTALLED="${DEST}/${APP_NAME}.app"

if [[ ! -d "${APP_BUNDLE}" ]]; then
    echo "✗ No bundle at ${APP_BUNDLE} — run ./scripts/build-app.sh first." >&2
    exit 1
fi

# Refuse to install something that failed its own signing checks. Both are cheap and the
# failure mode of skipping them is a broken or unprotected install.
codesign --verify --deep --strict "${APP_BUNDLE}"
# Captured rather than piped: `grep -q` exits on the first match, codesign takes SIGPIPE, and
# under `pipefail` the pipeline reports failure even when the flag is present.
SIGNATURE_INFO="$(codesign -d --verbose=2 "${APP_BUNDLE}" 2>&1)"
if [[ "${SIGNATURE_INFO}" != *"flags="*"runtime"* ]]; then
    echo "✗ ${APP_BUNDLE} lacks the hardened runtime — rebuild with ./scripts/build-app.sh." >&2
    exit 1
fi

if pgrep -x "${EXECUTABLE_NAME}" > /dev/null 2>&1; then
    echo "▸ Quitting the running ${APP_NAME}..."
    osascript -e "tell application \"${APP_NAME}\" to quit" > /dev/null 2>&1 || true
    # Give it a moment to close the SQLite queue cleanly before falling back to a signal.
    for _ in {1..10}; do
        pgrep -x "${EXECUTABLE_NAME}" > /dev/null 2>&1 || break
        sleep 1
    done
    pkill -x "${EXECUTABLE_NAME}" > /dev/null 2>&1 || true
    sleep 1
fi

echo "▸ Installing to ${INSTALLED} (sudo required to set root ownership)..."
sudo rm -rf "${INSTALLED}"
sudo cp -R "${APP_BUNDLE}" "${INSTALLED}"
sudo chown -R root:wheel "${INSTALLED}"
# 755: world-readable and executable, writable only by root.
sudo chmod -R go-w "${INSTALLED}"

codesign --verify --deep --strict "${INSTALLED}"

echo "✓ Installed ${INSTALLED}"
echo "  owner: $(stat -f '%Su:%Sg %Sp' "${INSTALLED}")"
echo "To run:  open ${INSTALLED}"
