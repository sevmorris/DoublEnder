# Clean installer

An installer to send someone whose DoublEnder is too old, or too scattered, to update itself. They click a link, double-click **Install DoublEnder Cloud**, click **Open**, and it's done: the new version is in Applications and in the Dock, every older copy is in the Trash, and from then on the app keeps itself up to date.

It isn't a release channel. Each release's own disk image stays as `release.sh` and the Cloud release make it, because the in-app updater only accepts a disk image whose one app is the app itself.

## Making one

From a released disk image (it has to be notarized):

```bash
tools/clean-install/make-clean-installer.sh DoublEnder-Cloud.dmg
```

This writes the same installer two ways in `build/clean-install`, signed, notarized and stapled, and prints what it would do on this Mac:

- **`Install DoublEnder Cloud.zip` is the one to send.** Safari unpacks a zip by itself as it downloads (unless "Open safe files after downloading" is off), so the installer is the only thing to open. In Chrome and Firefox the zip takes one double-click to unpack, the same as opening a disk image.
- `Install DoublEnder Cloud.dmg` is a disk image with a picture that says to double-click. No browser opens one by itself: macOS doesn't count a disk image among the files that are safe to.

Opening either one on your own Mac installs, with no question first. The Local recorder works too, from `DoublEnder-v<version>.dmg`. It takes a minute or two, most of it Apple's two notarizations: one for the installer and one for the disk image. The zip needs none of its own, since the installer inside it is stapled.

## What the other Mac sees

1. The link downloads the zip. The first time, Safari asks whether to allow downloads from that site: **Allow**.
2. **Install DoublEnder Cloud** is in Downloads, and in the list behind Safari's download arrow. They double-click it.
3. macOS's usual "downloaded from the Internet" question: **Open**.
4. A window says what it's doing, with nothing to click. The app opens, and the installer closes.

Steps 2 and 3 can't go: macOS never starts a downloaded program by itself. Only two other things can come up:

- If an old copy of the app is in Downloads, Desktop or Documents, macOS asks whether the installer may use that folder. If they say no, that copy stays where it is, and the log says so. An old disk image alone is never worth that question: it's left unless its folder is being asked about anyway.
- If DoublEnder is recording, it asks about the recording before it quits, as it does for ⌘Q. The installer waits, and carries on once it has quit.

## What it does

First it looks, without changing anything, for:

- every copy of the app: from Launch Services, from Spotlight, in `/Applications` and `~/Applications`, and the one that's running. That includes copies under its earlier names (DoublEnder Client for Cloud, DoublEnder Lite for Local);
- the app's old disk images at the top of Downloads and the Desktop (for Cloud, names with both "doublender" and "cloud" in them).

Then, at once:

1. For Cloud, it sets `cloudSessionMode` to `host`. A copy left in Guest mode never installs an update by itself, and Guest is what the first-launch question offers by default. Setting it before the old copy quits also keeps that copy from offering to uninstall itself on the way out.
2. It asks each running copy to quit, the same as ⌘Q, so a recording is stopped and saved by the app. A copy that hasn't quit after 30 seconds is never forced: with nothing changed, the installer says to stop the recording and quit, and carries on by itself when that has happened.
3. It unpacks the new copy next to the Applications folder, checks that it's a Developer ID release from the same team at the expected version, removes its download mark (as `MoveToApplications` does), and swaps it with any copy already in Applications in a single step. If any of that fails, it stops there, nothing has been removed, and the old copy still works.
4. Only then does it move the other copies, the old disk images and the app's update state in `~/Library/Application Support/<bundle id>` to the Trash (a version an update had rolled back from, failure counts, a kept previous version). It ejects any old disk image still mounted, and re-registers the new copy with Launch Services.
5. It points the Dock at the new copy. The first tile for the app, found by bundle identifier, name or path, is replaced where it sits with a tile that has no bookmark, because a tile's bookmark follows the old copy into the Trash and would open it from there. Any other tiles for the app are dropped, along with its entries in recent apps. If there wasn't one, the new tile goes at the end. The Dock restarts only if something changed.
6. It opens the new copy, and closes a few seconds later. From the disk image, it ejects that. From the zip, the installer stays in Downloads, since removing it would mean a question about that folder.

It never touches recordings, anything else on the Desktop, or the app's other settings, including Cloud's list of recordings still waiting to upload. It also leaves alone copies in the Trash, Xcode build output, and copies on a read-only disk that isn't a disk image. If the Mac already has a newer version in Applications, it changes nothing and opens that, so an installer left in Downloads is harmless. If the Mac's macOS is older than the app needs, it says so and does nothing.

It writes a log to `~/Library/Logs/DoublEnder Installer.log`.

## Checking it

- `Tests.swift` checks the rules in `InstallPlan.swift` (which copies go, how the Dock is rewritten), touching no disk. CI runs it, and compiles the installer, on every leg.
- `test-installer.sh` runs the real installer four times against planted copies of a throwaway app, with every place it writes redirected to a scratch folder (`DE_INSTALLER_TEST_ROOT`): once with the old copy refusing to quit (nothing may change), once for the full clean-up, once more on top of that, and once opened from the zip with its window and nobody to click. It needs the Developer ID identity, so it runs on the owner's Mac.
- `Install….app/Contents/MacOS/Installer --dry-run` prints what it would do on the Mac it's run on, and changes nothing.
