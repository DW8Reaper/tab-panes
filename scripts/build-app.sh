#!/bin/bash
#
# Assembles TabPanes.app.
#
# SwiftPM produces a bare executable, but macOS only grants Accessibility
# permission to a real bundle — and LSUIElement (no Dock icon) has to come from
# an Info.plist. So we build with SwiftPM and wrap the result by hand.
#
#   ./scripts/build-app.sh              release build into ./dist
#   ./scripts/build-app.sh --debug      debug build (faster, for iteration)
#   ./scripts/build-app.sh --release    explicitly select release build
#   ./scripts/build-app.sh --run        build, then relaunch the app
#   ./scripts/build-app.sh --icon       re-render the icon first
#   ./scripts/build-app.sh --install    release build, then into /Applications
#   ./scripts/build-app.sh --dmg        release build, then the drag-to-install
#                                       disk image dist/TabPanes-<version>.dmg
#   ./scripts/build-app.sh --notarize   --dmg, then notarize and staple the image
#
# SIGN_IDENTITY names the code-signing certificate. Unset, the first "Developer ID
# Application" identity in the keychain is used, and ad-hoc ("-") only when there is
# none; SIGN_IDENTITY=- forces ad-hoc. A real identity signs with the hardened
# runtime, which notarization requires, and keeps one designated requirement (team
# id + bundle id) across rebuilds — so the Accessibility grant survives them.
#
# NOTARY_PROFILE names the notarytool keychain profile --notarize submits with
# (default passwords-notary). Create it once with
#   xcrun notarytool store-credentials passwords-notary \
#       --apple-id <you@example.com> --team-id <TEAMID>
# which prompts for an app-specific password from account.apple.com.
#
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIGURATION="release"
CONFIGURATION_FLAG=""
RUN_AFTER=0
REBUILD_ICON=0
INSTALL_AFTER=0
MAKE_DMG=0
NOTARIZE=0
for argument in "$@"; do
    case "$argument" in
        --debug) CONFIGURATION="debug"; CONFIGURATION_FLAG="--debug" ;;
        --release) CONFIGURATION="release"; CONFIGURATION_FLAG="--release" ;;
        --run) RUN_AFTER=1 ;;
        --icon) REBUILD_ICON=1 ;;
        --install) INSTALL_AFTER=1 ;;
        --dmg) MAKE_DMG=1 ;;
        --notarize) MAKE_DMG=1; NOTARIZE=1 ;;
        *) echo "unknown option: $argument" >&2; exit 1 ;;
    esac
done

APP_NAME="TabPanes"
BUNDLE_ID="com.mangledbits.tabpanes"
# The version lives in VERSION at the repository root, where it can be found and
# bumped without reading this script. One line, whitespace trimmed.
VERSION="$(tr -d '[:space:]' < VERSION)"
if ! [[ "${VERSION}" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "VERSION must hold a version like 1.2.3, found \"${VERSION}\"" >&2
    exit 1
fi
DESTINATION="dist/${APP_NAME}.app"
INSTALLED="/Applications/${APP_NAME}.app"
ICON="Resources/AppIcon.icns"
DMG="dist/${APP_NAME}-${VERSION}.dmg"
NOTARY_PROFILE="${NOTARY_PROFILE:-passwords-notary}"

# By SHA-1 rather than by name: a renewed certificate keeps the old one's name until
# the expired copy is deleted, and codesign refuses a name that matches two.
if [ -z "${SIGN_IDENTITY:-}" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk '/"Developer ID Application: / { print $2; exit }')"
    SIGN_IDENTITY="${SIGN_IDENTITY:--}"
fi

# Installing is release-only, and a debug build is **refused** rather than quietly
# accepted: what lands in /Applications is the copy the user grants Accessibility to
# and launches at login, and a debug build there is a slower app that looks exactly
# like the real one. Release is the default, so plain --install is the ordinary
# spelling; the flag is named back so the message says which one to drop.
if [ "${INSTALL_AFTER}" -eq 1 ] && [ "${CONFIGURATION}" != "release" ]; then
    echo "--install builds for release; drop ${CONFIGURATION_FLAG} or /Applications gets a debug build" >&2
    exit 1
fi
# The disk image is how the app reaches /Applications on someone else's machine, so
# the same rule applies, for the same reason.
if [ "${MAKE_DMG}" -eq 1 ] && [ "${CONFIGURATION}" != "release" ]; then
    echo "--dmg builds for release; drop ${CONFIGURATION_FLAG} or the image ships a debug build" >&2
    exit 1
fi
# Checked before building, not after: notarization takes minutes, and the build ahead
# of it is not worth doing with no certificate or no credentials to finish with.
if [ "${NOTARIZE}" -eq 1 ]; then
    if [ "${SIGN_IDENTITY}" = "-" ]; then
        echo "--notarize needs a Developer ID certificate; none in the keychain and SIGN_IDENTITY not set" >&2
        exit 1
    fi
    if ! xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" > /dev/null 2>&1; then
        echo "no notarytool credentials under the profile \"${NOTARY_PROFILE}\" — create them with" >&2
        echo "  xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id <apple-id> --team-id <team-id>" >&2
        exit 1
    fi
fi

# The .icns is committed, so a normal build does not need Swift to draw it. Pass
# --icon after editing scripts/make-icon.swift.
if [ "${REBUILD_ICON}" -eq 1 ] || [ ! -f "${ICON}" ]; then
    echo "==> rendering the icon"
    swift scripts/make-icon.swift Resources/AppIcon.iconset > /dev/null
    iconutil -c icns Resources/AppIcon.iconset -o "${ICON}"
fi

echo "==> building (${CONFIGURATION})"
swift build -c "${CONFIGURATION}" --product "${APP_NAME}"
BINARY="$(swift build -c "${CONFIGURATION}" --product "${APP_NAME}" --show-bin-path)/${APP_NAME}"

echo "==> assembling ${DESTINATION}"
rm -rf "${DESTINATION}"
mkdir -p "${DESTINATION}/Contents/MacOS" "${DESTINATION}/Contents/Resources"
cp "${BINARY}" "${DESTINATION}/Contents/MacOS/${APP_NAME}"
cp "${ICON}" "${DESTINATION}/Contents/Resources/AppIcon.icns"

# The GPL travels with every copy of the binary.
cp LICENSE "${DESTINATION}/Contents/Resources/LICENSE"

cat > "${DESTINATION}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>TabPanes</string>
    <key>CFBundleDisplayName</key>
    <string>TabPanes</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <!-- No Dock icon (LSUIElement), but this is what Finder, the About box and
         System Settings › Privacy & Security › Accessibility show. -->
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>NSHumanReadableCopyright</key>
    <string>Free software under the GNU GPL v3</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <!-- Menu-bar agent: no Dock icon, no main window. -->
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
PLIST

# Accessibility permission is keyed to the code signature, so an unsigned bundle is
# re-prompted constantly. Ad-hoc changes identity on every rebuild; a certificate
# does not.
#
# With a certificate: the hardened runtime (`--options runtime`) and a secure
# timestamp are what notarization checks for. The app needs no entitlements under
# the runtime — the private symbols are dlsym'd out of system frameworks already
# loaded, which library validation does not touch, and AX, the event tap and
# synthetic events are governed by the Accessibility grant, not by entitlements.
# The timestamp is a round trip to Apple, so a debug build goes without one.
if [ "${SIGN_IDENTITY}" = "-" ]; then
    echo "==> signing (ad-hoc)"
    codesign --force --sign - --identifier "${BUNDLE_ID}" "${DESTINATION}"
else
    echo "==> signing ($(security find-identity -v -p codesigning \
        | awk -v id="${SIGN_IDENTITY}" '$2 == id { sub(/^[^"]*"/, ""); sub(/"$/, ""); print; exit }' \
        | grep . || echo "${SIGN_IDENTITY}"))"
    TIMESTAMP="--timestamp"
    [ "${CONFIGURATION}" = "release" ] || TIMESTAMP="--timestamp=none"
    codesign --force --sign "${SIGN_IDENTITY}" --identifier "${BUNDLE_ID}" \
        --options runtime "${TIMESTAMP}" "${DESTINATION}"
fi
codesign --verify --strict "${DESTINATION}"

echo "==> built ${DESTINATION}"

if [ "${MAKE_DMG}" -eq 1 ]; then
    SIGN_IDENTITY="${SIGN_IDENTITY}" ./scripts/make-dmg.sh "${DESTINATION}" "${DMG}"
fi

# The image is what is submitted: notarizing it covers the app inside, and one
# submission is a few minutes rather than two. The ticket is then stapled to the
# image (so its first open needs no network) and to dist/'s app, which the same
# submission registered by cdhash — that is the copy --install puts in /Applications.
if [ "${NOTARIZE}" -eq 1 ]; then
    echo "==> notarizing ${DMG} (usually a few minutes)"
    xcrun notarytool submit "${DMG}" --keychain-profile "${NOTARY_PROFILE}" --wait \
        --output-format plist > "${DMG}.notary.plist" || true
    STATUS="$(/usr/libexec/PlistBuddy -c 'Print :status' "${DMG}.notary.plist" 2>/dev/null || echo unknown)"
    SUBMISSION="$(/usr/libexec/PlistBuddy -c 'Print :id' "${DMG}.notary.plist" 2>/dev/null || true)"
    rm -f "${DMG}.notary.plist"
    if [ "${STATUS}" != "Accepted" ]; then
        echo "notarization ${STATUS}" >&2
        # The log is the only place Apple says *what* it rejected.
        [ -n "${SUBMISSION}" ] && xcrun notarytool log "${SUBMISSION}" --keychain-profile "${NOTARY_PROFILE}" >&2
        exit 1
    fi
    echo "==> stapling"
    xcrun stapler staple -q "${DMG}"
    xcrun stapler staple -q "${DESTINATION}"
    spctl --assess --type open --context context:primary-signature "${DMG}"
    spctl --assess --type execute "${DESTINATION}"
    echo "==> notarized ${DMG}"
fi

quit_running() {
    pkill -x "${APP_NAME}" 2>/dev/null || true
}

# What --run and --install open. Installing makes /Applications the copy that
# matters, and launching the one in dist/ alongside it would leave two bundles with
# the same bundle id competing for the same hotkeys and the same config file.
LAUNCH="${DESTINATION}"

if [ "${INSTALL_AFTER}" -eq 1 ]; then
    # The running app must go first: replacing the bundle underneath a live process
    # leaves it running from files that no longer exist. Both copies are killed,
    # because the one in dist/ has the same bundle id and would keep its hotkeys
    # registered against the installed one.
    echo "==> installing ${INSTALLED}"
    quit_running
    sleep 0.5
    rm -rf "${INSTALLED}"
    # `ditto`, not `cp -R`: it is the copy that keeps a bundle's extended attributes
    # and its code signature intact, which is what Accessibility is keyed to.
    ditto "${DESTINATION}" "${INSTALLED}"
    LAUNCH="${INSTALLED}"
    # Ad-hoc signatures change identity on every build, so the installed copy is a
    # *new* app to macOS each time and its Accessibility grant does not carry over.
    # A certificate keeps the grant, so the reminder is only for ad-hoc.
    if [ "${SIGN_IDENTITY}" = "-" ]; then
        echo "    grant Accessibility to this copy in System Settings › Privacy & Security"
    fi
    # A macOS update can strand even a certificate-signed grant: listed, switched on, and
    # not honoured (seen going to 27.3). Only removing the entry and adding it back clears it.
    echo "    if access is on but setup still says it is required: remove TabPanes from the list with −, add it again with +"
fi

if [ "${RUN_AFTER}" -eq 1 ]; then
    echo "==> relaunching"
    quit_running
    sleep 0.5
    open "${LAUNCH}"
fi
