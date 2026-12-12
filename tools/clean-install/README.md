# Clean installer

A disk image to send someone whose DoublEnder is too old, or too scattered, to update itself. They open it, double-click **Install DoublEnder Cloud**, click **Install**, and it's done: the new version is in Applications and in the Dock, every older copy is in the Trash, and from then on the app keeps itself up to date.

It isn't a release channel. Each release's own disk image stays as `release.sh` and the Cloud release make it, because the in-app updater only accepts a disk image whose one app is the app itself.

## Making one

From a released disk image (it has to be notarized):

```bash
tools/clean-install/make-clean-installer.sh DoublEnder-Cloud.dmg
```

This writes `build/clean-install/Install DoublEnder Cloud.dmg`, signed, notarized and stapled, and prints what the installer would do on this Mac (here it does nothing unless opened). The Local recorder works too, from `DoublEnder-v<version>.dmg`. It takes a minute or two, most of it Apple's two notarizations: one for the installer and one for the disk image, so the installer opens offline too.

## What the other Mac sees

1. The disk image's window: one icon, **Install DoublEnder Cloud**, and "Double-click to install".
2. macOS's usual "downloaded from the Internet" question for the installer: **Open**.
3. A window listing the old copies it found, with one button, **Install**.
4. If an old copy is in Downloads, Desktop or Documents, macOS asks whether the installer may use that folder. If they say no, that copy stays where it is, and the last screen says so.
5. "DoublEnder Cloud is installed", and the app opens. **Done** ejects the disk image.

## What it does

When the window opens it looks, without changing anything, for:

- every copy of the app: from Launch Services, from Spotlight, in `/Applications` and `~/Applications`, and the one that's running. That includes copies under its earlier names (DoublEnder Client for Cloud, DoublEnder Lite for Local);
- the app's old disk images at the top of Downloads and the Desktop (for Cloud, names with both "doublender" and "cloud" in them).

When **Install** is clicked:

1. For Cloud, it sets `cloudSessionMode` to `host`. A copy left in Guest mode never installs an update by itself, and Guest is what the first-launch question offers by default. Setting it before the old copy quits also keeps that copy from offering to uninstall itself on the way out.
2. It asks each running copy to quit, the same as ⌘Q, so a recording is stopped and saved by the app. A copy that hasn't quit after 30 seconds is never forced: the installer stops with nothing changed and says to stop the recording and try again.
3. It unpacks the new copy next to the Applications folder, checks that it's a Developer ID release from the same team at the expected version, removes its download mark (as `MoveToApplications` does), and swaps it with any copy already in Applications in a single step. If any of that fails, it stops there, nothing has been removed, and the old copy still works.
4. Only then does it move the other copies, the old disk images and the app's update state in `~/Library/Application Support/<bundle id>` to the Trash (a version an update had rolled back from, failure counts, a kept previous version). It ejects any old disk image still mounted, and re-registers the new copy with Launch Services.
5. It points the Dock at the new copy. The first tile for the app, found by bundle identifier, name or path, is replaced where it sits with a tile that has no bookmark, because a tile's bookmark follows the old copy into the Trash and would open it from there. Any other tiles for the app are dropped, along with its entries in recent apps. If there wasn't one, the new tile goes at the end. The Dock restarts only if something changed.
6. It opens the new copy.

It never touches recordings, anything else on the Desktop, or the app's other settings, including Cloud's list of recordings still waiting to upload. It also leaves alone copies in the Trash, Xcode build output, and copies on a read-only disk that isn't a disk image. If the Mac already has a newer version in Applications, it says so and does nothing. If the Mac's macOS is older than the app needs, it says so and does nothing.

It writes a log to `~/Library/Logs/DoublEnder Installer.log`.

## Checking it

- `Tests.swift` checks the rules in `InstallPlan.swift` (which copies go, how the Dock is rewritten), touching no disk. CI runs it, and compiles the installer, on every leg.
- `test-installer.sh` runs the real installer from its disk image three times against planted copies of a throwaway app, with every place it writes redirected to a scratch folder (`DE_INSTALLER_TEST_ROOT`): once with the old copy refusing to quit (nothing may change), once for the full clean-up, and once more on top of that. It needs the Developer ID identity, so it runs on the owner's Mac.
- `Install….app/Contents/MacOS/Installer --dry-run` prints what it would do on the Mac it's run on, and changes nothing.
