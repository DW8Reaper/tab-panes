#!/bin/bash
#
# Packages an app bundle as the standard drag-to-install disk image: a Finder
# window with the app on the left, an Applications link on the right, and a drawn
# background with an arrow between them.
#
#   ./scripts/make-dmg.sh <app-bundle> <output.dmg>
#
# Normally reached through `./scripts/build-app.sh --dmg`, which builds the release
# app first. Run on its own it packages whatever bundle it is given — including a
# debug build, which is exactly what --dmg exists to rule out.
#
# The window layout is written by Finder itself, over AppleScript: icon positions,
# background and view options live in the volume's .DS_Store, and Finder is the
# only supported writer of that file. The first run therefore asks for permission
# for the terminal to control Finder (System Settings › Privacy & Security ›
# Automation); without it the image would open as a bare file listing.
#
# SIGN_IDENTITY (default "-", ad-hoc) signs the finished image when it names a real
# certificate. A disk image cannot carry an ad-hoc signature usefully, so then it is
# left unsigned. Notarizing comes after that signature and lives in build-app.sh
# (--notarize), which also staples the ticket to the app.
#
set -euo pipefail

cd "$(dirname "$0")/.."

if [ "$#" -ne 2 ]; then
    echo "usage: $0 <app-bundle> <output.dmg>" >&2
    exit 1
fi
APP="${1%/}"
OUTPUT="$2"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

VOLUME_NAME="TabPanes"
APP_FILE="$(basename "${APP}")"
ICON="Resources/AppIcon.icns"

# Window geometry. The content size and both icon centres are shared with
# make-dmg-background.swift, which draws the arrow between those two points.
WINDOW_WIDTH=640
WINDOW_HEIGHT=400
ICON_SIZE=128
APP_X=160
APPLICATIONS_X=480
ICONS_Y=180

if [ ! -d "${APP}" ]; then
    echo "no app bundle at ${APP}" >&2
    exit 1
fi

# A volume already mounted under this name makes the new one mount as
# "TabPanes 1", and Finder would then lay out the wrong window.
# Refuse rather than guess: the usual cause is the previous image still open.
if [ -e "/Volumes/${VOLUME_NAME}" ]; then
    echo "\"/Volumes/${VOLUME_NAME}\" is already mounted — eject it first" >&2
    exit 1
fi

# `diskutil image` and `diskutil eject` replace `hdiutil attach`/`detach` on recent
# macOS, which warns that those are deprecated; older systems have only hdiutil.
# Both attach commands print the device first and the mount point last.
if diskutil image > /dev/null 2>&1; then
    attach() { diskutil image attach "$1"; }
    detach() { diskutil eject "$1" > /dev/null; }
else
    attach() { hdiutil attach -readwrite -noverify -noautoopen "$1"; }
    detach() { hdiutil detach "$1" -quiet; }
fi

WORK="$(mktemp -d)"
DEVICE=""
cleanup() {
    if [ -n "${DEVICE}" ]; then
        hdiutil detach "${DEVICE}" -quiet -force 2>/dev/null || true
    fi
    rm -rf "${WORK}"
}
trap cleanup EXIT

echo "==> drawing the installer background"
swift scripts/make-dmg-background.swift "${WORK}/art" > /dev/null
# One TIFF holding both resolutions; Finder picks the one the display needs.
tiffutil -cathidpicheck "${WORK}/art/background.png" "${WORK}/art/background@2x.png" \
    -out "${WORK}/art/background.tiff" 2> /dev/null

echo "==> staging"
STAGING="${WORK}/staging"
mkdir -p "${STAGING}/.background"
# `ditto`, for the same reason as --install: it keeps the code signature intact.
ditto "${APP}" "${STAGING}/${APP_FILE}"
ln -s /Applications "${STAGING}/Applications"
cp "${WORK}/art/background.tiff" "${STAGING}/.background/background.tiff"

# Writable first, so Finder can write the layout into it; compressed at the end.
# Sized with headroom, since .DS_Store is written after the copy.
SIZE_MB=$(( $(du -sm "${STAGING}" | cut -f1) + 20 ))
hdiutil create -quiet -srcfolder "${STAGING}" -volname "${VOLUME_NAME}" \
    -fs HFS+ -format UDRW -size "${SIZE_MB}m" "${WORK}/rw.dmg"

echo "==> laying out the window"
# Mounted browsable (no -nobrowse): Finder has to see the volume to lay it out.
ATTACH="$(attach "${WORK}/rw.dmg")"
DEVICE="$(echo "${ATTACH}" | grep -E '^/dev/' | head -1 | awk '{print $1}')"
MOUNT_POINT="$(echo "${ATTACH}" | grep -o '/Volumes/.*$' | head -1)"
DISK_NAME="$(basename "${MOUNT_POINT}")"

# Finder's window bounds include its title bar, so the content comes out a little
# shorter than WINDOW_HEIGHT; the background keeps its bottom edge plain for that.
osascript > /dev/null <<APPLESCRIPT
tell application "Finder"
    tell disk "${DISK_NAME}"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, $((200 + WINDOW_WIDTH)), $((120 + WINDOW_HEIGHT))}
        set options to the icon view options of container window
        set arrangement of options to not arranged
        set icon size of options to ${ICON_SIZE}
        set text size of options to 13
        set background picture of options to file ".background:background.tiff"
        set position of item "${APP_FILE}" of container window to {${APP_X}, ${ICONS_Y}}
        set position of item "Applications" of container window to {${APPLICATIONS_X}, ${ICONS_Y}}
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT

# Finder writes .DS_Store on its own schedule after the window closes. Detaching
# before it lands ships an image that opens as a plain list, so wait for it.
for _ in $(seq 1 50); do
    [ -f "${MOUNT_POINT}/.DS_Store" ] && break
    sleep 0.2
done
if [ ! -f "${MOUNT_POINT}/.DS_Store" ]; then
    echo "Finder did not write the window layout — is the terminal allowed to control Finder?" >&2
    exit 1
fi

# The volume shows the app's icon in Finder's sidebar and on the desktop. Set only
# now, after Finder is done: opening the volume, Finder *deletes* .VolumeIcon.icns
# and clears the custom-icon flag (measured, macOS 27), and `hdiutil create
# -srcfolder` drops the file too, so it cannot be staged either. SetFile ships with
# the Command Line Tools; without it the volume keeps the generic disk icon.
cp "${ICON}" "${MOUNT_POINT}/.VolumeIcon.icns"
if command -v SetFile > /dev/null; then
    SetFile -a C "${MOUNT_POINT}"
fi

# The volume's event log is bookkeeping for this mount, not content to ship.
rm -rf "${MOUNT_POINT}/.fseventsd"
sync
detach "${DEVICE}"
DEVICE=""

echo "==> compressing ${OUTPUT}"
rm -f "${OUTPUT}"
# LZFSE (macOS 10.11+): smaller and faster to open than zlib, and the app needs 14.
hdiutil convert -quiet "${WORK}/rw.dmg" -format ULFO -o "${OUTPUT}"

if [ "${SIGN_IDENTITY}" != "-" ]; then
    echo "==> signing the image (${SIGN_IDENTITY})"
    # A secure timestamp: notarization rejects a signature without one.
    codesign --force --sign "${SIGN_IDENTITY}" --timestamp "${OUTPUT}"
fi

echo "==> built ${OUTPUT}"
