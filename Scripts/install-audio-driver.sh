#!/bin/zsh
#
# install-audio-driver.sh
#
# Builds and installs the DualCast audio driver into /Library/Audio/Plug-Ins/HAL
# and restarts coreaudiod so the "DualCast Audio" device appears. Must be run
# as root (e.g. sudo ./scripts/install-audio-driver.sh).
#

set -e

SCRIPT_DIR="${0:A:h}"
PROJECT_ROOT="${SCRIPT_DIR:h}"
DERIVED_DATA="$(mktemp -d "${TMPDIR:-/tmp}/dualcast-driver.XXXXXX")"
BUILT_DRIVER="${DERIVED_DATA}/Build/Products/Debug/DualCastAudioDriver.driver"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"

if [[ $(id -u) -ne 0 ]]; then
    echo "This script must be run as root. Try: sudo $0"
    exit 1
fi

echo "Building DualCastAudioDriver..."
cd "$PROJECT_ROOT"
# CODE_SIGNING_ALLOWED=NO: under sudo the login keychain isn't reachable, so
# the normal "Apple Development" signing fails. Build unsigned and ad-hoc sign
# below (fine for a locally installed HAL plugin, esp. with developer mode on).
# coreaudiod runs as arm64e; build the HAL plug-in for that ABI.
xcodebuild -scheme DualCastAudioDriver -configuration Debug \
    -derivedDataPath "$DERIVED_DATA" -allowProvisioningUpdates \
    ARCHS=arm64e CODE_SIGNING_ALLOWED=NO build >/tmp/dualcast-audio-driver-build.log 2>&1

if [[ ! -d "$BUILT_DRIVER" ]]; then
    echo "Driver not found at $BUILT_DRIVER"
    echo "Build log: /tmp/dualcast-audio-driver-build.log"
    exit 1
fi

echo "Installing DualCastAudioDriver.driver to $HAL_DIR..."
ditto "$BUILT_DRIVER" "$HAL_DIR/DualCastAudioDriver.driver"
chown -R root:wheel "$HAL_DIR/DualCastAudioDriver.driver"
chmod -R 755 "$HAL_DIR/DualCastAudioDriver.driver"
codesign --force --sign - --options runtime \
    "$HAL_DIR/DualCastAudioDriver.driver" 2>/dev/null \
    || codesign --force --sign - "$HAL_DIR/DualCastAudioDriver.driver"

echo "Restarting coreaudiod..."
# With SIP enabled, launchctl kickstart -k on the system service is denied;
# SIGTERM lets launchd restart coreaudiod cleanly either way.
if ! launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null; then
    PID="$(pgrep -x coreaudiod || true)"
    if [[ -n "$PID" ]]; then kill -TERM $PID; fi
fi

echo "Done. DualCast Audio should appear in System Settings > Sound and in Meld/OBS."
