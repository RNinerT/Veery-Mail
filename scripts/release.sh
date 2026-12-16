#!/usr/bin/env bash
# Builds the downloadable "Veery-Mail-<version>.dmg": a universal (Apple silicon + Intel) app,
# signed with your Developer ID, notarized by Apple and stapled, in a disk image with an
# Applications shortcut so people drag the app across to install it.
#
# Requires a Mac with Xcode (for the universal build) and, for a signed release:
#   DEVELOPER_ID   your "Developer ID Application: Your Name (TEAMID)" identity (in your login keychain)
#   NOTARY_PROFILE a notarytool keychain profile, created once with:
#                  xcrun notarytool store-credentials veery-notary --apple-id <APPLE_ID> --team-id <TEAM_ID>
#                  (it asks for an app-specific password; nothing secret is stored in this repo)
#
# Signed release:   DEVELOPER_ID="Developer ID Application: … (TEAMID)" NOTARY_PROFILE=veery-notary ./scripts/release.sh
# Test run (no Apple account, ad-hoc signed, not notarized):   ./scripts/release.sh --unsigned
set -euo pipefail
cd "$(dirname "$0")/.."

UNSIGNED=false
[[ "${1:-}" == "--unsigned" ]] && UNSIGNED=true
if ! $UNSIGNED; then
    : "${DEVELOPER_ID:?Set DEVELOPER_ID to your Developer ID Application identity (or pass --unsigned for a test build)}"
    : "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile (or pass --unsigned for a test build)}"
fi

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)"
APP="build/Veery Mail.app"
DMG="build/Veery-Mail-$VERSION.dmg"
STAGING="build/dmg"

echo "==> Building universal app"
VEERY_ARCH=universal ./scripts/build-app.sh
ARCHS="$(lipo -archs "$APP/Contents/MacOS/VeeryMail")"
[[ "$ARCHS" == *arm64* && "$ARCHS" == *x86_64* ]] || { echo "Expected a universal app, got: $ARCHS" >&2; exit 1; }

if ! $UNSIGNED; then
    echo "==> Signing the app (hardened runtime, secure timestamp)"
    codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Making the disk image"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "Veery Mail $VERSION" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGING"

if $UNSIGNED; then
    echo "Test disk image (not signed or notarized; macOS will warn when it's opened): $DMG"
    hdiutil verify "$DMG" >/dev/null && echo "Disk image verifies."
    shasum -a 256 "$DMG"
    exit 0
fi

echo "==> Signing the disk image"
codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG"

echo "==> Notarizing (Apple usually answers within a few minutes)"
# NOTARY_KEYCHAIN (optional) points at a keychain holding the profile, as in the release workflow.
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" ${NOTARY_KEYCHAIN:+--keychain "$NOTARY_KEYCHAIN"} --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

echo "==> Checking it the way a downloaded copy is checked"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
MOUNT="$(mktemp -d)"
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MOUNT" >/dev/null
spctl --assess --type execute --verbose=2 "$MOUNT/Veery Mail.app"
hdiutil detach "$MOUNT" >/dev/null

shasum -a 256 "$DMG"
echo "Ready to share: $DMG"
