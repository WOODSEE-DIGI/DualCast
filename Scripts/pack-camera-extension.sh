#!/bin/zsh
#
# pack-camera-extension.sh  (DualCastSwitcher post-build phase)
#
# The camera extension must ALSO ship as a legacy *system extension* bundle at
#   Contents/Library/SystemExtensions/<extension-id>.systemextension
# (CFBundlePackageType SYSX + com.apple.system-extension.cmio point) so that
# OSSystemExtensionRequest / sysextd can find it — sysextd never looks at the
# ExtensionKit locations (PlugIns/Extensions). Structure mirrors Meld Studio's
# working virtualcamera.systemextension.
#
# Runs after the Embed phases but BEFORE Xcode's CodeSign steps, so it must be
# additive: the embedded appex stays in place (Xcode's signing manifest still
# resolves), and Xcode's own CodeSign re-seals the app bundle around the new
# systemextension afterwards.
#

set -euo pipefail

APP="${BUILT_PRODUCTS_DIR}/${WRAPPER_NAME}"
APPEX="${APP}/Contents/PlugIns/DualCastCameraExtension.appex"
if [[ ! -d "$APPEX" ]]; then
    # Xcodegen's extensionkit-extension embeds here on newer Xcode versions.
    APPEX="${APP}/Contents/Extensions/DualCastCameraExtension.appex"
fi
SYSX_DIR="${APP}/Contents/Library/SystemExtensions"
EXT_ID="com.woodseedigi.DualCastSwitcher.CameraExtension"
SYSX="${SYSX_DIR}/${EXT_ID}.systemextension"
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:-Apple Development}}"
TEAM="${DEVELOPMENT_TEAM:?DEVELOPMENT_TEAM not set}"

if [[ ! -d "$APPEX" ]]; then
    echo "pack-camera-extension: WARNING: $APPEX not found; nothing to pack." >&2
    exit 0
fi

echo "pack-camera-extension: packing systemextension from appex"
rm -rf "$SYSX"
mkdir -p "$SYSX_DIR"
ditto "$APPEX" "$SYSX"

PB="${SYSX}/Contents/Info.plist"
PBUDY="/usr/libexec/PlistBuddy -c"

# System-extension packaging metadata.
$PBUDY "Delete :CFBundlePackageType" "$PB" 2>/dev/null || true
$PBUDY "Add :CFBundlePackageType string SYSX" "$PB"
$PBUDY "Delete :NSExtension:NSExtensionPrincipalClass" "$PB" 2>/dev/null || true
$PBUDY "Delete :NSExtension:NSExtensionPointIdentifier" "$PB" 2>/dev/null || true
$PBUDY "Add :NSExtension:NSExtensionPointIdentifier string com.apple.system-extension.cmio" "$PB"
$PBUDY "Delete :CMIOExtension" "$PB" 2>/dev/null || true
$PBUDY "Add :CMIOExtension dict" "$PB"
$PBUDY "Add :CMIOExtension:CMIOExtensionMachServiceName string ${TEAM}.${EXT_ID}" "$PB"
$PBUDY "Delete :NSSystemExtensionUsageDescription" "$PB" 2>/dev/null || true
$PBUDY "Add :NSSystemExtensionUsageDescription string DualCast publishes its NDI displays and cameras as virtual cameras for other apps." "$PB"

# Sign the new bundle with the same identity/entitlements as the appex it
# came from. Xcode's CodeSign step then seals the containing app, which
# includes this path.
codesign --force --sign "$IDENTITY" \
    --preserve-metadata=entitlements,requirements,flags,runtime \
    "$SYSX"

echo "pack-camera-extension: packed and signed $SYSX"
