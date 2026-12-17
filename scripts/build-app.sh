#!/usr/bin/env bash
# Builds a release "Veery Mail.app" into ./build. Requires Swift 5.10+ (Xcode 15.3+ or the
# Command Line Tools) on macOS 14+.
#
# With the full Xcode app installed, the app is universal: one copy runs on Apple silicon and
# Intel Macs. With only the Command Line Tools it is built for this Mac's chip.
# Override with VEERY_ARCH=universal or VEERY_ARCH=native.
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${VEERY_ARCH:-auto}"
# xcodebuild only works when the full Xcode app is selected; multi-architecture builds need it.
has_xcode() { xcodebuild -version >/dev/null 2>&1; }

build_universal() {
    swift build -c release --arch arm64 --arch x86_64 &&
    BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/VeeryMail" &&
    KIND="universal: Apple silicon and Intel"
}
build_native() {
    swift build -c release
    BIN="$(swift build -c release --show-bin-path)/VeeryMail"
    KIND="this Mac's chip only ($(uname -m)); install Xcode for a universal build"
}

case "$MODE" in
    universal) build_universal ;;
    native) build_native ;;
    *)
        if has_xcode && build_universal; then :
        else
            has_xcode && echo "Universal build failed; building for this Mac only." >&2
            build_native
        fi ;;
esac

APP="build/Veery Mail.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VeeryMail"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sparkle (software updates) ships as a framework next to the binary; bundle it and let the
# app find it in Contents/Frameworks.
FRAMEWORK="$(dirname "$BIN")/Sparkle.framework"
if [ -d "$FRAMEWORK" ]; then
    mkdir -p "$APP/Contents/Frameworks"
    ditto "$FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/VeeryMail" 2>/dev/null || true
fi

# Only release builds (scripts/release.sh) set the update-signing public key, so copies built
# from source never update themselves.
if [ -n "${VEERY_UPDATE_PUBLIC_KEY:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $VEERY_UPDATE_PUBLIC_KEY" "$APP/Contents/Info.plist"
fi
if [ -n "${VEERY_UPDATE_FEED:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :SUFeedURL $VEERY_UPDATE_FEED" "$APP/Contents/Info.plist"
fi

# Ad-hoc signature so Keychain and notifications work locally.
codesign --force --deep --sign - "$APP"

echo "Built $APP ($(du -sh "$APP" | cut -f1)), $KIND [$(lipo -archs "$APP/Contents/MacOS/VeeryMail")]"
echo "Run:      open \"$APP\""
echo "Install:  cp -R \"$APP\" /Applications/"
