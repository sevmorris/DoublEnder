#!/usr/bin/env zsh
# make-clean-installer.sh — Wrap a released DoublEnder in an installer that
# runs when it's opened, and clears out every older copy on the Mac it runs on.
#
# Usage:
#   tools/clean-install/make-clean-installer.sh [--no-notarize] <app.dmg | App.app>
#
#   e.g. tools/clean-install/make-clean-installer.sh DoublEnder-Cloud.dmg
#
# Writes the same installer, "Install <App>", two ways, in build/clean-install:
#   Install <App>.zip  the one to send. Safari unpacks a zip by itself as it
#                      downloads, so there is nothing to open but the installer.
#   Install <App>.dmg  a disk image, over art that says to double-click it. No
#                      browser opens one by itself: that's a step more.
# The installer holds the released app, zipped, exactly as it was notarized.
# What it does on the other Mac is described at the top of Installer.swift and
# in README.md here.
#
# For someone whose copy is too old, or too scattered, to update itself. It is
# not a release channel: release.sh's disk images stay as they are, since the
# in-app updater takes a disk image only with one app at its top level, the
# app itself.
#
# The input must be a notarized release (stapled): the installer removes the
# download mark from the copy it installs, as MoveToApplications does, so
# nothing else would check it. --no-notarize signs the installer without
# notarizing it, for a test on this Mac only; another Mac refuses to open it.
#
# Requires: swiftc, codesign, ditto, hdiutil, xcrun (notarytool, stapler),
#   python3 with dmgbuild and Pillow, and the Developer ID identity below.

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h:h}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Seven Morris (T9RLNAXPWU)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-notarytool}"
OUT_DIR="$PROJECT_DIR/build/clean-install"
INSTALLER_ID="io.github.sevmorris.DoublEnderInstaller"
INSTALLER_MIN_MACOS="12.0"

step() { print -P "\n%F{blue}▸%f $1"; }
ok()   { print -P "  %F{green}✓%f $1"; }
fail() { print -P "  %F{red}✗%f $1" >&2; exit 1; }

NOTARIZE=1
INPUT=""
for arg in "$@"; do
    case "$arg" in
        --no-notarize) NOTARIZE=0 ;;
        -h|--help) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) fail "Unknown option: $arg" ;;
        *) [[ -z "$INPUT" ]] || fail "One input only"; INPUT="$arg" ;;
    esac
done
[[ -n "$INPUT" ]] || fail "Usage: $0 [--no-notarize] <app.dmg | App.app>"
[[ -e "$INPUT" ]] || fail "No such file: $INPUT"
INPUT="${INPUT:A}"

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
WORK=$(mktemp -d "${TMPDIR:-/tmp}/clean-installer.XXXXXX")
MOUNT=""
# Launch Services registers the copies made here as they appear, and would
# keep a record of each after the folder goes: unregistered first, so this
# Mac's DoublEnder is never looked for in a deleted temporary folder.
cleanup() {
    [[ -n "$MOUNT" ]] && hdiutil detach "$MOUNT" -quiet 2>/dev/null || true
    find "$WORK" -name '*.app' -type d -prune 2>/dev/null | while IFS= read -r app; do
        "$LSREGISTER" -u "$app" 2>/dev/null || true
    done
    rm -rf -- "$WORK"
}
trap 'exit 130' INT
trap 'exit 143' TERM
setopt POSIX_TRAPS
trap cleanup EXIT

# ── Preflight ─────────────────────────────────────────────────────────────────
step "Preflight"
for cmd in swiftc lipo codesign ditto hdiutil xcrun plutil python3; do
    command -v "$cmd" >/dev/null || fail "Missing $cmd"
done
PY_BIN=$(command -v python3)
"$PY_BIN" -c "import dmgbuild, PIL" 2>/dev/null \
    || fail "python3 needs dmgbuild and Pillow — run: python3 -m pip install dmgbuild Pillow"
"$PY_BIN" -c "import subprocess; subprocess.run(['/usr/bin/true'], check=True)" 2>/dev/null \
    || fail "$PY_BIN cannot start a subprocess, so dmgbuild would crash"
security find-identity -v -p codesigning | grep -qF "$SIGN_IDENTITY" \
    || fail "Signing identity not in the keychain: $SIGN_IDENTITY"
if (( NOTARIZE )); then
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || fail "No notarytool keychain profile '$NOTARY_PROFILE'"
fi
ok "Tools, identity$( (( NOTARIZE )) && print -n ' and notary profile')"

# ── The app it installs ───────────────────────────────────────────────────────
step "Reading the app to install"
PAYLOAD_DIR="$WORK/payload"
mkdir -p "$PAYLOAD_DIR"
if [[ "$INPUT" == *.dmg ]]; then
    MOUNT="$WORK/mount"
    mkdir -p "$MOUNT"
    hdiutil attach "$INPUT" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" -quiet \
        || fail "Could not mount $INPUT"
    apps=( "$MOUNT"/*.app(N) )
    (( ${#apps} == 1 )) || fail "Expected one app at the top of the disk image, found ${#apps}"
    ditto "${apps[1]}" "$PAYLOAD_DIR/${apps[1]:t}"
    hdiutil detach "$MOUNT" -quiet
    MOUNT=""
elif [[ "$INPUT" == *.app ]]; then
    ditto "$INPUT" "$PAYLOAD_DIR/${INPUT:t}"
else
    fail "Give a .dmg or a .app"
fi
APP=( "$PAYLOAD_DIR"/*.app )
APP="${APP[1]}"
APP_NAME="${APP:t:r}"
plist="$APP/Contents/Info.plist"
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
BUNDLE_ID=$(read_key CFBundleIdentifier)
VERSION=$(read_key CFBundleShortVersionString)
MIN_MACOS=$(read_key LSMinimumSystemVersion)
ICON_FILE=$(read_key CFBundleIconFile)
[[ -n "$BUNDLE_ID" && -n "$VERSION" && -n "$MIN_MACOS" ]] || fail "Could not read the app's Info.plist"
ok "$APP_NAME $VERSION ($BUNDLE_ID), needs macOS $MIN_MACOS"

codesign --verify --deep --strict "$APP" 2>/dev/null || fail "$APP_NAME's signature does not verify"
TEAM_ID=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ -n "$TEAM_ID" && "$TEAM_ID" != "not set" ]] || fail "$APP_NAME is not signed by a team"
[[ "$SIGN_IDENTITY" == *"($TEAM_ID)" ]] || fail "$APP_NAME is signed by team $TEAM_ID, not the installer's identity"
if xcrun stapler validate "$APP" >/dev/null 2>&1; then
    ok "Signed by $TEAM_ID and notarized"
elif (( NOTARIZE )); then
    fail "$APP_NAME carries no notarization ticket — give a released build"
else
    ok "Signed by $TEAM_ID (not notarized: accepted for a --no-notarize test build only)"
fi

# What each app's installer removes besides the app itself. Earlier names are
# the targets an app was built as before it took its current one; the words
# pick out its disk images by name. The test app is test-installer.sh's.
typeset -a LEGACY_IDS LEGACY_NAMES IMAGE_WORDS IMAGE_EXCLUDED
DEFAULTS_JSON='{}'
case "$BUNDLE_ID" in
    io.github.sevmorris.DoublEnderCloud)
        # Cloud's target was DoublEnderClient for its first day (2026-05-19).
        LEGACY_IDS=(io.github.sevmorris.DoublEnderClient)
        LEGACY_NAMES=("DoublEnder Client")
        # A copy left in Guest mode never installs an update by itself, and the
        # first launch's question defaults to Guest; this installer is for hosts.
        DEFAULTS_JSON='{"cloudSessionMode":"host"}'
        IMAGE_WORDS=(doublender cloud)
        IMAGE_EXCLUDED=()
        ;;
    io.github.sevmorris.DoublEnder)
        # DoublEnder Lite shipped beside the recorder until mid-2026.
        LEGACY_IDS=(io.github.sevmorris.DoublEnderLite)
        LEGACY_NAMES=("DoublEnder Lite")
        IMAGE_WORDS=(doublender)
        IMAGE_EXCLUDED=(cloud)
        ;;
    io.github.sevmorris.DECleanInstallTest)
        LEGACY_IDS=(io.github.sevmorris.DECleanInstallTestOld)
        LEGACY_NAMES=("DE Clean Install Test Old")
        DEFAULTS_JSON='{"cloudSessionMode":"host"}'
        IMAGE_WORDS=(decleaninstalltest)
        IMAGE_EXCLUDED=()
        ;;
    *)
        fail "No installer settings for $BUNDLE_ID"
        ;;
esac
json_array() {
    "$PY_BIN" -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@"
}

# ── The installer ─────────────────────────────────────────────────────────────
INSTALLER_NAME="Install $APP_NAME"
BUNDLE="$WORK/$INSTALLER_NAME.app"
step "Building $INSTALLER_NAME.app"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
for arch in arm64 x86_64; do
    swiftc -parse-as-library -swift-version 5 -O \
        -target "$arch-apple-macos$INSTALLER_MIN_MACOS" \
        -o "$WORK/Installer-$arch" \
        "$SCRIPT_DIR/InstallPlan.swift" "$SCRIPT_DIR/Installer.swift" \
        || fail "swiftc failed for $arch"
done
lipo -create -output "$BUNDLE/Contents/MacOS/Installer" "$WORK/Installer-arm64" "$WORK/Installer-x86_64"
ok "Compiled $(lipo -archs "$BUNDLE/Contents/MacOS/Installer")"

PAYLOAD_ZIP="$APP_NAME.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$BUNDLE/Contents/Resources/$PAYLOAD_ZIP"
ok "Packed $APP_NAME ($(du -sh "$BUNDLE/Contents/Resources/$PAYLOAD_ZIP" | cut -f1))"

ICON_KEY=""
if [[ -n "$ICON_FILE" ]]; then
    icns="$APP/Contents/Resources/${ICON_FILE%.icns}.icns"
    if [[ -f "$icns" ]]; then
        cp "$icns" "$BUNDLE/Contents/Resources/Installer.icns"
        ICON_KEY="Installer"
    fi
fi

info="$BUNDLE/Contents/Info.plist"
plutil -create xml1 "$info"
put()      { plutil -insert "$1" -string "$2" "$info"; }
put_json() { plutil -insert "$1" -json "$2" "$info"; }
put CFBundleIdentifier "$INSTALLER_ID"
put CFBundleName "$INSTALLER_NAME"
put CFBundleDisplayName "$INSTALLER_NAME"
put CFBundleExecutable Installer
put CFBundlePackageType APPL
put CFBundleShortVersionString "$VERSION"
put CFBundleVersion 1
put CFBundleInfoDictionaryVersion 6.0
put LSMinimumSystemVersion "$INSTALLER_MIN_MACOS"
put NSPrincipalClass NSApplication
put_json NSHighResolutionCapable true
[[ -n "$ICON_KEY" ]] && put CFBundleIconFile "$ICON_KEY"
put NSDesktopFolderUsageDescription "To move old copies of $APP_NAME on your Desktop to the Trash."
put NSDocumentsFolderUsageDescription "To move old copies of $APP_NAME in Documents to the Trash."
put NSDownloadsFolderUsageDescription "To move old copies of $APP_NAME in Downloads to the Trash."
put NSRemovableVolumesUsageDescription "To find old copies of $APP_NAME on other disks."
put DEInstallerAppName "$APP_NAME"
put DEInstallerBundleID "$BUNDLE_ID"
put DEInstallerVersion "$VERSION"
put DEInstallerMinimumSystemVersion "$MIN_MACOS"
put DEInstallerPayload "$PAYLOAD_ZIP"
put DEInstallerTeamID "$TEAM_ID"
put_json DEInstallerLegacyBundleIDs "$(json_array "${LEGACY_IDS[@]}")"
put_json DEInstallerLegacyAppNames "$(json_array "${LEGACY_NAMES[@]}")"
put_json DEInstallerDefaults "$DEFAULTS_JSON"
put_json DEInstallerDiskImageWords "$(json_array "${IMAGE_WORDS[@]}")"
put_json DEInstallerDiskImageExcludedWords "$(json_array "${IMAGE_EXCLUDED[@]}")"
plutil -lint -s "$info" || fail "The installer's Info.plist does not parse"

codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$BUNDLE" \
    || fail "Signing the installer failed"
codesign --verify --deep --strict "$BUNDLE" || fail "The installer's signature does not verify"
ok "Signed with $SIGN_IDENTITY"

# The installer's own look at this Mac, which touches nothing: proves it starts
# and reads its config, before minutes go into notarizing it.
"$BUNDLE/Contents/MacOS/Installer" --dry-run >"$WORK/dry-run.txt" 2>&1 \
    || { cat "$WORK/dry-run.txt" >&2; fail "The installer's dry run failed"; }
ok "Dry run: $(head -1 "$WORK/dry-run.txt")"

notarize() {
    local file="$1" label="$2" result
    result=$(xcrun notarytool submit "$file" --wait --keychain-profile "$NOTARY_PROFILE" --output-format json) \
        || fail "Submitting $label for notarization failed"
    local notary_status
    notary_status=$("$PY_BIN" -I -c 'import json, sys; print(json.loads(sys.argv[1]).get("status", ""))' "$result")
    [[ "$notary_status" == "Accepted" ]] \
        || fail "Notarization of $label came back '$notary_status': $result"
    ok "$label notarized"
}

if (( NOTARIZE )); then
    step "Notarizing the installer"
    ditto -c -k --keepParent "$BUNDLE" "$WORK/installer.zip"
    notarize "$WORK/installer.zip" "$INSTALLER_NAME.app"
    xcrun stapler staple "$BUNDLE" >/dev/null || fail "Stapling the installer failed"
    ok "Stapled"
fi

# ── The zip ───────────────────────────────────────────────────────────────────
# From the stapled installer, so it opens offline too: a zip can't carry a
# ticket of its own. No resource forks or extended attributes, which only
# Apple's own unarchivers would put back.
step "Packing the zip"
mkdir -p "$OUT_DIR"
ZIP="$OUT_DIR/$INSTALLER_NAME.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$BUNDLE" "$ZIP" || fail "Zipping the installer failed"
ok "Packed $(du -sh "$ZIP" | cut -f1)"

# ── The disk image ────────────────────────────────────────────────────────────
step "Building the disk image"
"$PY_BIN" -I "$SCRIPT_DIR/make-background.py" --out "$WORK/art" >/dev/null
DMG="$OUT_DIR/$INSTALLER_NAME.dmg"
rm -f "$DMG"
PATH="/bin:/usr/bin:$PATH" "$PY_BIN" -m dmgbuild \
    -s "$SCRIPT_DIR/dmg-settings.py" \
    -D app="$BUNDLE" \
    -D background="$WORK/art/background.png" \
    "$INSTALLER_NAME" "$DMG" >/dev/null \
    || fail "dmgbuild failed"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG" || fail "Signing the disk image failed"
ok "Built and signed $(du -sh "$DMG" | cut -f1)"

if (( NOTARIZE )); then
    step "Notarizing the disk image"
    notarize "$DMG" "$INSTALLER_NAME.dmg"
    xcrun stapler staple "$DMG" >/dev/null || fail "Stapling the disk image failed"
    ok "Stapled"
fi

# ── Checking it ───────────────────────────────────────────────────────────────
step "Checking the disk image"
MOUNT="$WORK/check"
mkdir -p "$MOUNT"
hdiutil attach "$DMG" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" -quiet || fail "Could not mount $DMG"
on_image=( "$MOUNT"/*.app(N) )
(( ${#on_image} == 1 )) && [[ "${on_image[1]:t}" == "$INSTALLER_NAME.app" ]] \
    || fail "The disk image should hold $INSTALLER_NAME.app alone"
[[ -f "$MOUNT/.DS_Store" ]] && [[ -n "$(print -l "$MOUNT"/.background.*(N))" ]] \
    || fail "The disk image has no window layout"
codesign --verify --deep --strict "${on_image[1]}" || fail "The installer on the disk image does not verify"
if (( NOTARIZE )); then
    xcrun stapler validate "${on_image[1]}" >/dev/null 2>&1 || fail "The installer on the disk image is not stapled"
    spctl --assess --type execute "${on_image[1]}" 2>/dev/null || fail "Gatekeeper refuses the installer"
    spctl --assess --type open --context context:primary-signature "$DMG" 2>/dev/null \
        || fail "Gatekeeper refuses the disk image"
fi
hdiutil detach "$MOUNT" -quiet
MOUNT=""
ok "One installer, its window, $( (( NOTARIZE )) && print -n 'notarized and accepted by Gatekeeper' || print -n 'signed (not notarized: this Mac only)')"

step "Checking the zip"
mkdir -p "$WORK/unzipped"
ditto -x -k "$ZIP" "$WORK/unzipped" || fail "The zip does not unpack"
in_zip=( "$WORK/unzipped"/*(ND) )
(( ${#in_zip} == 1 )) && [[ "${in_zip[1]:t}" == "$INSTALLER_NAME.app" ]] \
    || fail "The zip should hold $INSTALLER_NAME.app alone"
codesign --verify --deep --strict "${in_zip[1]}" || fail "The installer in the zip does not verify"
if (( NOTARIZE )); then
    xcrun stapler validate "${in_zip[1]}" >/dev/null 2>&1 || fail "The installer in the zip is not stapled"
    spctl --assess --type execute "${in_zip[1]}" 2>/dev/null || fail "Gatekeeper refuses the installer in the zip"
fi
ok "One installer, $( (( NOTARIZE )) && print -n 'notarized and accepted by Gatekeeper' || print -n 'signed (not notarized: this Mac only)')"

for made in "$ZIP" "$DMG"; do
    print "\n✓ $made"
    print "  sha256 $(shasum -a 256 "$made" | cut -d' ' -f1)"
done
print "\nWhat it would do on this Mac (opening it here does it, with no question):"
sed 's/^/  /' "$WORK/dry-run.txt"
