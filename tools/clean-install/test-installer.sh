#!/usr/bin/env zsh
# test-installer.sh — Run the clean installer end to end against planted old
# copies of a throwaway test app, on this Mac.
#
# Usage: tools/clean-install/test-installer.sh
#
# Every place the installer writes (Applications, Application Support, the
# app's defaults, the Dock's preferences, the Trash) is pointed at a scratch
# folder through DE_INSTALLER_TEST_ROOT, and the test app has a bundle
# identifier of its own, so nothing of the real DoublEnder, the Dock or the
# Trash is touched. The scratch folder is in the home folder, because Spotlight,
# which the installer asks for old disk images, leaves /tmp out; it is deleted
# at the end, with the test copies taken out of Launch Services.
#
# Four runs, the first three without the installer's window:
#   A. The old copy is running and refuses to quit: nothing may be removed.
#   B. It quits: the new copy replaces the one in Applications, and the other
#      copies, the old disk images, the update state and the Dock are cleaned.
#   C. Again, at once: installs over itself and leaves the Dock alone.
#   D. As it's opened from the zip, window and all, with nobody at the Mac: it
#      starts by itself, waits for a copy that won't quit, carries on when that
#      has, and closes.
#
# Needs the Developer ID identity (the installer checks the app it installs is
# signed by it), and runs make-clean-installer.sh --no-notarize. No network
# beyond codesign's timestamp.

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h:h}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Seven Morris (T9RLNAXPWU)}"
NAME="DE Clean Install Test"
ID="io.github.sevmorris.DECleanInstallTest"
LEGACY_NAME="DE Clean Install Test Old"
LEGACY_ID="io.github.sevmorris.DECleanInstallTestOld"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
INSTALLER_DMG="$PROJECT_DIR/build/clean-install/Install $NAME.dmg"
INSTALLER_ZIP="$PROJECT_DIR/build/clean-install/Install $NAME.zip"

pass=0
failed=0
check() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        print -P "  %F{green}✓%f $label"
        pass=$((pass + 1))
    else
        print -P "  %F{red}✗%f $label"
        failed=$((failed + 1))
    fi
}
step() { print -P "\n%F{blue}▸%f $1"; }
die()  { print -P "%F{red}✗%f $1" >&2; exit 1; }

ROOT=$(mktemp -d "$HOME/DECleanInstallTest.XXXXXX")
WORK=$(mktemp -d "${TMPDIR:-/tmp}/clean-installer-test.XXXXXX")

# Launch Services keeps a record of every copy it saw, after the copy is gone,
# so each is unregistered first: the ones planted, the ones on the disk images
# (whether or not they are still mounted), and the ones the build made.
unregister() {
    local app
    for app in "$@"; do "$LSREGISTER" -u "$app" 2>/dev/null || true; done
}
cleanup() {
    pkill -f "$NAME.app/Contents/MacOS/" 2>/dev/null || true
    pkill -f "^$ROOT/Unzipped/" 2>/dev/null || true
    unregister "/Volumes/DECleanInstallTest Mounted/$NAME.app" "/Volumes/Install $NAME/Install $NAME.app"
    for volume in "/Volumes/DECleanInstallTest Mounted" "/Volumes/Install $NAME"; do
        [[ -d "$volume" ]] && hdiutil detach "$volume" -force -quiet 2>/dev/null || true
    done
    find "$ROOT" "$WORK" -name '*.app' -type d -prune 2>/dev/null | while IFS= read -r app; do
        unregister "$app"
    done
    rm -rf -- "$ROOT" "$WORK"
    rm -f -- "$INSTALLER_DMG" "$INSTALLER_ZIP"
}
trap 'exit 130' INT
trap 'exit 143' TERM
setopt POSIX_TRAPS
trap cleanup EXIT

# ── The test app ──────────────────────────────────────────────────────────────
# An app with no window that answers Quit, unless the file its Info.plist names
# exists, when it refuses, as a recording DoublEnder would until stopped.
step "Building the test app"
cat >"$WORK/TestApp.swift" <<'SWIFT'
import AppKit
final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let marker = Bundle.main.object(forInfoDictionaryKey: "RefuseQuitMarker") as? String ?? ""
        return FileManager.default.fileExists(atPath: marker) ? .terminateCancel : .terminateNow
    }
}
@main enum TestApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = Delegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
SWIFT
swiftc -parse-as-library -O -o "$WORK/TestApp" "$WORK/TestApp.swift" || die "Could not build the test app"

# make_app <folder> <name> <bundle id> <version> <identity>
make_app() {
    local app="$1/$2.app"
    mkdir -p "$app/Contents/MacOS"
    cp "$WORK/TestApp" "$app/Contents/MacOS/TestApp"
    local info="$app/Contents/Info.plist"
    plutil -create xml1 "$info"
    plutil -insert CFBundleIdentifier -string "$3" "$info"
    plutil -insert CFBundleName -string "$2" "$info"
    plutil -insert CFBundleExecutable -string TestApp "$info"
    plutil -insert CFBundlePackageType -string APPL "$info"
    plutil -insert CFBundleShortVersionString -string "$4" "$info"
    plutil -insert CFBundleVersion -string 1 "$info"
    plutil -insert LSMinimumSystemVersion -string 12.0 "$info"
    plutil -insert RefuseQuitMarker -string "$ROOT/refuse-quit" "$info"
    if [[ "$5" == "-" ]]; then
        codesign --force --sign - "$app" 2>/dev/null
    else
        codesign --force --options runtime --timestamp --sign "$5" "$app" 2>/dev/null
    fi
}
mkdir -p "$WORK/new"
make_app "$WORK/new" "$NAME" "$ID" 9.9.9 "$SIGN_IDENTITY"
print "  built $NAME 9.9.9 (Developer ID) and old copies at 1.0.0 (ad hoc)"

# ── The installer ─────────────────────────────────────────────────────────────
step "Building the installer around it"
"$SCRIPT_DIR/make-clean-installer.sh" --no-notarize "$WORK/new/$NAME.app" >"$WORK/make.log" 2>&1 \
    || { cat "$WORK/make.log"; die "make-clean-installer.sh failed"; }
print "  $INSTALLER_DMG"
print "  $INSTALLER_ZIP"

# ── A Mac in a mess ───────────────────────────────────────────────────────────
plant() {
    step "Planting old copies in ${ROOT/#$HOME/~}"
    rm -rf "$ROOT/Applications" "$ROOT/Elsewhere" "$ROOT/Downloads" "$ROOT/Application Support" "$ROOT/Trash"
    mkdir -p "$ROOT/Applications" "$ROOT/Elsewhere" "$ROOT/Downloads" "$ROOT/Application Support/$ID"
    make_app "$ROOT/Applications" "$NAME" "$ID" 1.0.0 -
    make_app "$ROOT/Elsewhere" "$NAME" "$ID" 1.0.0 -
    make_app "$ROOT/Elsewhere" "$LEGACY_NAME" "$LEGACY_ID" 0.9.0 -
    "$LSREGISTER" -f "$ROOT/Elsewhere/$NAME.app" "$ROOT/Elsewhere/$LEGACY_NAME.app"
    print '{"skipped":"9.9.9"}' >"$ROOT/Application Support/$ID/update-state.json"

    # An old disk image in Downloads, and one that is not this app's.
    rm -rf "$WORK/image-src" && mkdir -p "$WORK/image-src"
    make_app "$WORK/image-src" "$NAME" "$ID" 1.0.0 -
    hdiutil create -quiet -fs HFS+ -srcfolder "$WORK/image-src" -volname "DECleanInstallTest Old" \
        "$ROOT/Downloads/DECleanInstallTest-v1.dmg"
    hdiutil create -quiet -fs HFS+ -size 1m -volname Other "$ROOT/Downloads/Other.dmg"
    mdimport "$ROOT/Downloads/DECleanInstallTest-v1.dmg" "$ROOT/Downloads/Other.dmg" 2>/dev/null || true

    # A copy running from a mounted disk image.
    rm -f "$WORK/mounted.dmg"
    hdiutil create -quiet -fs HFS+ -srcfolder "$WORK/image-src" -volname "DECleanInstallTest Mounted" "$WORK/mounted.dmg"
    hdiutil attach -quiet -readonly -nobrowse "$WORK/mounted.dmg"
    open -n -g "/Volumes/DECleanInstallTest Mounted/$NAME.app"
    local i=0
    until pgrep -f "DECleanInstallTest Mounted/$NAME.app" >/dev/null; do
        i=$((i + 1)); (( i > 50 )) && die "The old copy did not start"; sleep 0.2
    done

    # Its settings, with Guest mode and a recording still to upload.
    rm -f "$ROOT/defaults.plist"
    plutil -create xml1 "$ROOT/defaults.plist"
    plutil -insert cloudSessionMode -string guest "$ROOT/defaults.plist"
    plutil -insert pendingUploads -string keep-me "$ROOT/defaults.plist"

    # A Dock with Safari and the old copy, and the old name among the recents.
    python3 -I - "$ROOT" "$NAME" "$ID" "$LEGACY_NAME" <<'PY'
import plistlib, sys, urllib.parse
root, name, bid, legacy = sys.argv[1:]
def tile(path, bundle_id=None):
    url = "file://" + urllib.parse.quote(path) + "/"
    data = {"file-data": {"_CFURLString": url, "_CFURLStringType": 15}, "file-label": name,
            "file-type": 41, "book": b"\x00bookmark"}
    if bundle_id: data["bundle-identifier"] = bundle_id
    return {"GUID": 1234, "tile-data": data, "tile-type": "file-tile"}
dock = {"persistent-apps": [tile("/Applications/Safari.app", "com.apple.Safari"),
                            tile(f"{root}/Elsewhere/{name}.app", bid)],
        "recent-apps": [tile(f"{root}/Elsewhere/{legacy}.app")]}
with open(f"{root}/dock.plist", "wb") as f:
    plistlib.dump(dock, f)
PY

    local n=0
    until mdfind -onlyin "$ROOT/Downloads" "kMDItemFSName == '*decleaninstalltest*'cd" 2>/dev/null | grep -q .; do
        n=$((n + 1)); (( n > 60 )) && die "Spotlight never indexed the planted disk image"; sleep 0.5
    done
    print "  3 old copies, 1 running from a disk image, 2 disk images in Downloads, update state, Dock"
}

run_installer() {
    hdiutil attach -quiet -readonly -nobrowse "$INSTALLER_DMG"
    local code=0
    DE_INSTALLER_TEST_ROOT="$ROOT" "/Volumes/Install $NAME/Install $NAME.app/Contents/MacOS/Installer" --install-now \
        >"$WORK/run.log" 2>&1 || code=$?
    unregister "/Volumes/Install $NAME/Install $NAME.app"
    hdiutil detach -quiet "/Volumes/Install $NAME"
    sed 's/^/    | /' "$WORK/run.log"
    return $code
}

dock_value() {
    python3 -I - "$ROOT/dock.plist" "$1" <<'PY'
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
p, r = d.get("persistent-apps", []), d.get("recent-apps", [])
q = sys.argv[2]
if q == "count": print(len(p))
elif q == "recent": print(len(r))
elif q == "second": print(p[1]["tile-data"]["file-data"]["_CFURLString"])
elif q == "second-book": print("book" in p[1]["tile-data"])
elif q == "first": print(p[0]["tile-data"].get("bundle-identifier"))
PY
}

plant

# ── A ─────────────────────────────────────────────────────────────────────────
step "A. The running copy refuses to quit"
touch "$ROOT/refuse-quit"
code=0; run_installer || code=$?
check "the installer stops with nothing installed (exit 3, got $code)" test "$code" -eq 3
check "the copy in Applications is still the old one" \
    test "$(defaults read "$ROOT/Applications/$NAME.app/Contents/Info.plist" CFBundleShortVersionString)" = 1.0.0
check "the other copies are still there" test -d "$ROOT/Elsewhere/$NAME.app" -a -d "$ROOT/Elsewhere/$LEGACY_NAME.app"
check "the old disk image is still there" test -f "$ROOT/Downloads/DECleanInstallTest-v1.dmg"
check "the old copy is still running" pgrep -f "DECleanInstallTest Mounted/$NAME.app"
check "the Dock is untouched" test "$(dock_value count)" = 2 -a "$(dock_value second-book)" = True
check "nothing went to the Trash" test ! -e "$ROOT/Trash"

# ── B ─────────────────────────────────────────────────────────────────────────
step "B. It quits"
rm -f "$ROOT/refuse-quit"
code=0; run_installer || code=$?
check "the installer finishes (exit 0, got $code)" test "$code" -eq 0
installed="$ROOT/Applications/$NAME.app"
check "Applications has the new version" \
    test "$(defaults read "$installed/Contents/Info.plist" CFBundleShortVersionString)" = 9.9.9
check "the new copy's signature verifies" codesign --verify --strict "$installed"
check "the new copy has no download mark" test -z "$(xattr -p com.apple.quarantine "$installed" 2>/dev/null)"
check "the old copy quit" test -z "$(pgrep -f "DECleanInstallTest Mounted/$NAME.app")"
check "its disk image was ejected" test ! -d "/Volumes/DECleanInstallTest Mounted"
check "the copy elsewhere is gone" test ! -e "$ROOT/Elsewhere/$NAME.app"
check "the old name is gone" test ! -e "$ROOT/Elsewhere/$LEGACY_NAME.app"
check "the old disk image is gone" test ! -e "$ROOT/Downloads/DECleanInstallTest-v1.dmg"
check "another disk image is kept" test -f "$ROOT/Downloads/Other.dmg"
check "the update state is gone" test ! -e "$ROOT/Application Support/$ID"
check "the replaced copy is in the Trash" test -d "$ROOT/Trash/$NAME.app"
check "the copy elsewhere is in the Trash" test -d "$ROOT/Trash/2 $NAME.app"
check "the old name is in the Trash" test -d "$ROOT/Trash/$LEGACY_NAME.app"
check "the old disk image is in the Trash" test -f "$ROOT/Trash/DECleanInstallTest-v1.dmg"
check "the update state is in the Trash" test -f "$ROOT/Trash/$ID/update-state.json"
check "Host mode is set" test "$(defaults read "$ROOT/defaults.plist" cloudSessionMode)" = host
check "the recording still to upload is kept" test "$(defaults read "$ROOT/defaults.plist" pendingUploads)" = keep-me
check "the Dock has two tiles still" test "$(dock_value count)" = 2
check "Safari stays first" test "$(dock_value first)" = com.apple.Safari
check "the second tile opens the new copy" \
    test "$(dock_value second)" = "file://${${installed// /%20}}/"
check "with no bookmark to follow the old one" test "$(dock_value second-book)" = False
check "the recents lose the old name" test "$(dock_value recent)" = 0
check "the installer said where everything went" grep -q "Not removed: \[\]" "$WORK/run.log"

# ── C ─────────────────────────────────────────────────────────────────────────
step "C. Again, at once"
code=0; run_installer || code=$?
check "the installer finishes (exit 0, got $code)" test "$code" -eq 0
check "Applications still has the new version" \
    test "$(defaults read "$installed/Contents/Info.plist" CFBundleShortVersionString)" = 9.9.9
check "the Dock is left alone" grep -q "Dock changed: false" "$WORK/run.log"
check "the copy it replaced, itself, is in the Trash" test -d "$ROOT/Trash/3 $NAME.app"

# ── D ─────────────────────────────────────────────────────────────────────────
plant
step "D. Opened from the zip, with nobody to click"
mkdir -p "$ROOT/Unzipped"
ditto -x -k "$INSTALLER_ZIP" "$ROOT/Unzipped"
touch "$ROOT/refuse-quit"
rm -f "$ROOT/installer.log"
DE_INSTALLER_TEST_ROOT="$ROOT" "$ROOT/Unzipped/Install $NAME.app/Contents/MacOS/Installer" >"$WORK/window.log" 2>&1 &
installer=$!
# wait_for <seconds> <command…>
wait_for() {
    local n=$(($1 * 5)); shift
    until "$@" >/dev/null 2>&1; do n=$((n - 1)); (( n > 0 )) || return 1; sleep 0.2; done
}
gone() { ! kill -0 "$1" 2>/dev/null; }
check "it starts by itself and asks the open copy to quit" wait_for 60 grep -q "Asking .* to quit" "$ROOT/installer.log"
check "it stops when that copy stays open" wait_for 60 grep -q "Still open after" "$ROOT/installer.log"
sleep 3
check "it goes on waiting" kill -0 "$installer"
check "with nothing changed" \
    test "$(defaults read "$installed/Contents/Info.plist" CFBundleShortVersionString)" = 1.0.0 -a ! -e "$ROOT/Trash"
rm -f "$ROOT/refuse-quit"
pkill -f "DECleanInstallTest Mounted/$NAME.app"
check "once it has quit, the installer finishes and closes by itself" wait_for 90 gone "$installer"
code=0; wait "$installer" || code=$?
check "without an error (exit 0, got $code)" test "$code" -eq 0
check "Applications has the new version" \
    test "$(defaults read "$installed/Contents/Info.plist" CFBundleShortVersionString)" = 9.9.9
check "the old copies and the old disk image are in the Trash" \
    test -d "$ROOT/Trash/$NAME.app" -a -d "$ROOT/Trash/$LEGACY_NAME.app" -a -f "$ROOT/Trash/DECleanInstallTest-v1.dmg"
check "the Dock opens the new copy" test "$(dock_value second)" = "file://${${installed// /%20}}/"
sed 's/^/    | /' "$ROOT/installer.log"

print "\n$pass passed, $failed failed"
(( failed == 0 ))
