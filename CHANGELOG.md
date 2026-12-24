# Changelog

All notable changes to DoublEnder are documented here. Every released version has a matching `v*` git tag. The entries start at 2.5.5lr, the first version with curated release notes; for anything older, read the commits between its tags.

Write a version's entry before releasing it, and put the same prose in `release-notes/v<version>.md`: `release.sh` publishes that file as the release's notes, and stops when it is missing.

## [Unreleased]

**Developer**
- `release.sh` no longer waits for CI. It stops only when the commit's CI run has failed, or a job in an unfinished run has, and warns when CI has no result yet. It still runs the test suite itself before it builds.
- The shell scripts are checked on every push and pull request.
- The shared-files check compares against Downlord too, the tenth app that carries them.

## [2.11.12lr] — 2026-12-24

**DoublEnder**
- **A Desktop on another drive no longer stops you recording.** The figure macOS gives for free space can be 0 on a volume other than the startup disk, however much is free, and DoublEnder then refused every take with "Not enough disk space". When it is 0, DoublEnder goes by the plain free-space figure.
- **DoublEnder can update itself when it is kept on another drive.** macOS can report 0 free space there however much is free, and the updater then said there wasn't enough disk space to install the new version. It now goes by the plain free-space figure when that happens. This takes effect from the update after this one, because the version you have now installs this one.

**Developer**
- `SelfUpdater.swift`, shared verbatim with the sibling apps, falls back to `volumeAvailableCapacity` when `volumeAvailableCapacityForImportantUsage` is 0. All ten copies changed together.
- CI tests with Xcode 27.3, the version releases are built with, in place of 27.0.

## [2.11.11lr] — 2026-12-16

**DoublEnder**
- **AAC recordings need far less free space.** DoublEnder no longer writes a second, much larger backup file beside an AAC take while you record: about 115 MB an hour instead of about 805 MB.
- **If DoublEnder or your Mac stops mid-take, an AAC take is kept**, up to its last 2 seconds. The next time you open DoublEnder, it tells you which recording it recovered. The recording is an ordinary .m4a on the Desktop.
- **WAV recordings keep going on a nearly full disk.** WAV takes still write their backup file. Below 1 GB free, DoublEnder deletes it and keeps recording, which makes the remaining space last more than twice as long.
- A take is kept if saving it goes wrong at the very moment you press Stop.

**DoublEnder Cloud** (2.11.11cr)
- Cloud has had the recording changes above since 2.11.9cr, and the Stop fix since 2.11.10cr.
- **Every finished upload is checked against the take on the guest's Mac**, including one that finished on an earlier try. Before, two rare paths relied on the storage service's own check, which also refuses a damaged upload.

**Developer**
- `CrashBackup.kind` writes every AAC take in fragments (`movieFragmentInterval` 2 s) with a locked `TakeInProgress` marker, in place of the `.pcmrec` sidecar; WAV keeps the sidecar, which is dropped below 1 GB free (`DiskSpaceChecker.crashBackupDropFreeBytes`).
- Each app finds only its own markers: `.NAME.m4a.recording` in Cloud, `.NAME.m4a.recording-local` in Local. Cloud 2.11.9cr and 2.11.10cr test `hasSuffix(".recording")`, so they leave Local markers alone. Local shows `RecoveredTakeConfirmation` for each take it recovers.
- `WriterTearDown.plan` leaves a writer that fails mid-stop to the stop under way, which finishes or reads its fragments, rather than cancelling it.
- The Cloud uploader now compares `x-goog-hash` on a finalize that a status query finds, not only on a chunk's 200/201.
- `release.sh` refuses a commit CI has not proven green, re-checks HEAD before each commit and the push, and commits only its own files.
- The Theory of Operation covers all of it.

## [2.11.8lr] — 2026-12-05

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **A minimized DoublEnder keeps reporting to your producer every 5 seconds.** DoublEnder Cloud now asks macOS not to nap it (App Nap) while it reports to the dashboard, so a recorder that's minimized or hidden behind other windows keeps its pace, on battery too. The Mac can still go to sleep as usual.
- Testing found no slowdown before this. It's a precaution for Macs on battery and for a recorder with no microphone open.

**Developer**
- `AppNapHold` holds a `ProcessInfo` activity (`.userInitiatedAllowingIdleSystemSleep`) from the heartbeat timer's start to its stop, so it lasts as long as `HeartbeatSchedule` lets the beats run. It sits outside the Cloud gate, so `AppNapHoldTests` run in every CI job; only the heartbeat holds it.
- Before this, a minimized recorder didn't nap anyway: coreaudiod keeps an `audio-in` sleep assertion for the app while its capture session runs. A test app with no audio did nap, and its 5 s timer still kept time, on AC power.
- The Theory of Operation says so.

## [2.11.7lr] — 2026-12-05

**DoublEnder**
- **Close and Minimize buttons on the faceplate.** Two metal buttons in the top-left corner of the plate do what a window's red and yellow buttons do, and each one presses in while you hold it.
- **Close** quits, the same as ⌘W. While you're recording it asks first, as quitting always has: Stop & Save, Quit Without Saving, or Cancel.
- **Minimize** puts DoublEnder in the Dock, and a recording keeps going. Click DoublEnder in the Dock to bring it back. Window ▸ Minimize (⌘M) works now too.
- **OPEN DOUBLENDER** on the no-voice notice brings the recorder back from the Dock if you've minimized it.

**DoublEnder Cloud**
- Everything above.

**Developer**
- `FaceplateWindowControls` sits on top of both faceplates' `ZStack`, drawing `de_close_button` and `de_minimize_button` (new in `SharedAssets.xcassets`, cropped to the ring, 256 px) at `s(16)`. Close sends `performClose`, which reaches `windowShouldClose` and the quit checks; Minimize sends `performMiniaturize`.
- `FaceplateWindow` gains `.miniaturizable`, without which a borderless window ignores `miniaturize`; it still draws no title bar. Its `performMiniaturize` override calls `miniaturize`, since AppKit's beeps when there is no minimize button.
- `FaceplateWindowButtonStyle` sinks the cap while a button is held: a masked copy shrinks 5 % and darkens under an inner shadow from above, and the ring stays put.
- `FaceplateWindow.bringToFront` deminiaturizes before `makeKeyAndOrderFront`, which leaves a minimized window in the Dock. A Dock click (`applicationShouldHandleReopen`), the floating notices' `showRecorder` and the quit path that keeps a Cloud take uploading in view all use it.
- The self-updater's disk image tests skip when `hdiutil attach` doesn't succeed, as on GitHub's macOS 27 runner, where a stalled mount failed a test about a copy's deadline.
- The Help window and the Theory of Operation say so.

## [2.11.6lr] — 2026-12-03

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **Your producer can suggest a different microphone.** If their dashboard shows that another microphone connected to your Mac would be better, they can suggest it while you're ready to record. A panel names it and the one you're on.
- **SWITCH** brings DoublEnder forward and records from it, the same as choosing it yourself. **KEEP CURRENT** closes it. Nothing changes unless you click SWITCH, and never during a recording.
- **What your producer sends now arrives within about 5 seconds**, not half a minute: a reminder to record, a suggested microphone, a request for the diagnostic log, a retried upload or a stop.
- Your producer's dashboard also shows the other microphones DoublEnder could record from. As with the one you use, it never gets the name of a Bluetooth headset or iPhone.

**Developer**
- Each Cloud beat lists the inputs the picker offers (`inputs`, `SessionDiagnostics.InputChoice`), at most twelve, each by a per-launch ref (`InputRefs`) instead of its UID, with a name only where the hardware supplies it.
- A `switch` command names one by its ref. `RemoteCommand.answer(toSwitchTo:current:in:)` asks the guest only while the state is `ready` and the input is still connected; the input already in use answers `started`, and anything else `refused`.
- `ProducerInputSuggestion` is a panel like the reminder's. SWITCH checks again and calls `chooseInput`, answered `started`; KEEP CURRENT answers `declined`; a take starting first closes it, answered `refused`.
- The heartbeat beats every 5 s instead of 30. The timer skips its beat while one is still out, and a beat gives up after 15 s, so a slow network gets one at a time. A change of state, an answer or a log still goes at once.
- Tests cover reading `switch`, passing over one without a valid ref, the answer rules, `InputRefs`, and the name rule for the list.
- The Help window and the Theory of Operation say so.

## [2.11.5lr] — 2026-12-03

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **The reminder to start recording now reads "Seven is ready for you to start recording."** RECORD and NOT YET work as before.

**Developer**
- `ProducerRecordReminder.message` names Seven. The rest of the guest-facing text is unchanged.

## [2.11.4lr] — 2026-12-02

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **Your producer can remind you to start recording.** If their dashboard shows you haven't, they can send a reminder. It appears over your other apps within about 30 seconds, with no sound and without taking over your keyboard.
- **RECORD** brings DoublEnder forward and starts a recording the usual way, asking for your name first. **NOT YET** closes it. Nothing records until you click RECORD.
- Your producer sees which you chose, and when you start recording.

**Developer**
- A `remind` command on the command channel. `RemoteCommand.answer(toReminderIn:)` shows the reminder only while the state is `ready`: a take under way answers `started`, and any other state answers `refused`.
- `ProducerRecordReminder` is a non-activating panel like `ProducerLogRequest`. Its RECORD sends `recordRequests`, which the faceplate takes as a press of PRESS TO RECORD. The next take to start answers `started`; NOT YET answers `declined`.
- The no-voice warning and the reminder share one helper to bring the faceplate forward.
- Tests cover reading `remind` from a beat's response and which states show the reminder.
- The Help window and the Theory of Operation say so.

## [2.11.3lr] — 2026-11-28

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **The first screen is larger and easier to read.** What it says and what each choice does are the same.
- A copy you've already set up doesn't show this screen again.

**Developer**
- `CloudSetupView` grows from 400 to 460 points wide, with its text, icon and spacing scaled to match.

## [2.11.2lr] — 2026-11-28

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **A clearer first screen.** It asks "Are you a guest or a host?" Guest comes first, and pressing Return picks it. Each choice says in a line what it does.
- **It now names mic levels** among the things your producer can see. What your producer sees hasn't changed.
- A copy you've already set up doesn't show this screen again.

**Developer**
- `CloudSetupView` is redesigned around one `SetupChoiceCard` for both choices; what Guest and Host do is unchanged.
- Tests cover Return picking Guest, both forms of the Host line and each choice's accessibility label.
- The Theory of Operation describes the new card.

## [2.11.1lr] — 2026-11-28

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **The recorder no longer says "Your producer can see this session".** Your producer's dashboard shows the same as before.
- **The first time you open it, it says what your producer can see:** your Mac, microphone and recording status. Your audio is only sent when a recording uploads.
- **Messages from your producer are gone.**

**Developer**
- The `message` command, `ProducerNote` and the faceplate's line are removed; `retry` and `log` remain on the command channel.
- `GuestUninstall.firstLaunchVisibilityNotice` words the notice on the Host/Guest setup card.
- The pending-upload threading test keeps its defaults in memory (it failed once in CI on its own storage).
- The Help window and the Theory of Operation say so.

## [2.11.0lr] — 2026-11-28

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **Your producer can check your setup before you record.** While DoublEnder Cloud is open, their dashboard shows your Mac and microphone, so a wrong one can be caught in time. The recorder says "Your producer can see this session". It goes quiet after an hour with nothing happening, and switching cloud upload off stops it.
- **Your producer can send you a note.** It appears over your other apps, with no sound and without taking over your keyboard. OK closes it.
- **Your producer can retry a failed upload for you** while RETRY UPLOAD is on your recorder.
- **Your producer can ask for DoublEnder's diagnostic log.** Nothing is sent unless you click SEND. The log can include your file names and the names of your devices, never your audio.
- **Help is corrected about retries.** A failed upload is tried again by itself when the connection comes back.

**Developer**
- The heartbeat starts when the recorder opens (`HeartbeatSchedule.opened`), runs for an idle hour, two while a take waits to upload, and restarts on activation.
- A command channel on the beat's response (`RemoteCommand`, `CommandLedger`): `message`, `retry` and `log`. The beat lists what the app takes, and later beats answer.
- `ProducerNote` and `ProducerLogRequest` are non-activating panels, sharing `FloatingNotice` with the no-voice warning.
- The Theory of Operation says so, and has its heartbeat wiring paragraph back, dropped by mistake in 2.10.7.

## [2.10.7lr] — 2026-11-28

**DoublEnder**
- No changes you'll notice. This release is for DoublEnder Cloud.

**DoublEnder Cloud**
- **Your producer can follow an upload to the end.** The dashboard used to stop hearing from DoublEnder Cloud 5 minutes after a recording stopped, even with the upload still running. It now hears from it until the upload finishes and for 5 minutes after, including whether it succeeded and how many recordings are still waiting.
- **Your producer can see how loud you are.** While you record, the dashboard shows your microphone's level, and any clipping, silence or dropped input, so a problem can be caught during the take. These are numbers only. Your audio isn't sent.

**Developer**
- `HeartbeatSchedule` decides when the heartbeat beats: its 5-minute idle window no longer runs out during an upload, and starts again when one ends. Beats add `lastUpload` and `waitingUploads`.
- Beats add the take's levels (`SessionDiagnostics.RecentLevels`, `TakeLevels`), from the 5 s intervals the Service Monitor already keeps.
- `SelfUpdater.swift`, shared with the sibling apps, now quits for its relaunch while a sheet is open. That is in its prompt's flow, which DoublEnder doesn't use.
- A test run starts with an empty scratch defaults suite.
- The Help window and the Theory of Operation say so.

## [2.10.6lr] — 2026-11-20

**DoublEnder**
- **The Service Monitor says what it means.** The hidden diagnostics panel that support may ask you to open (About DoublEnder, then ⌥-click the icon) now reports in plain terms instead of raw counts. Every 5 seconds of a take it writes one line saying how loud the microphone was (OK, quiet, hot, clipping or silent), whether the full 5 seconds of audio arrived, how big the file is and how long the free disk space will last. During a take each line shows how far into the take it came, and when a take ends a summary says how long and how big it was, how it ended, and anything that went wrong.
- **More to see at a glance.** A status block at the top of the panel shows the microphone, a level bar, the file and the free space as they change. New commands list every connected microphone (`inputs`) and describe this Mac (`sys`: macOS, power and battery, heat, a closed lid, microphone access), and the text can be made larger with ⌘+ and ⌘−.

**DoublEnder Cloud**
- Everything above.

**Developer**
- One `LEVEL` line every 5 s (`RecorderViewModel.logInterval`) replaces the `TLM` and `DISK` pair. The engine adds each buffer to a locked `TelemetryWindow` on the writer queue, and the view model drains it on the disk-watch tick (`AudioEngine.drainTelemetry`), so an interval with no buffers still has a line. It carries a level verdict, seconds of audio against seconds passed (`INPUT DROPPING` past 0.5 s short), every dropped or refused buffer (only the first was logged before), and the file and disk (`DiskReading`).
- `DiagnosticLogger.beginTake`/`endTake` stamp each line with its offset into the take; `dump` keeps both times and starts with a header naming the app and the Mac. A `TakeTally` summary is pinned when a take ends (`Pin.summary`).
- `status` is in sections and marks problems as warnings (`DiagnosticLogger.Answer`). New `inputs`, `sys` and `text` commands; `AppState.serviceName` and `CaptureFailure.serviceDescription` word states and faults. The text size (`serviceMonitorTextSize`) is kept in `UserDefaults.app`.
- The Theory of Operation says so.

## [2.10.5lr] — 2026-11-19

**DoublEnder**
- **The offer to switch microphones says what you're on.** When a USB audio device is connected, DoublEnder offers to switch to it. The offer used to read "USB audio input detected", with **Switch** and **Keep Current**, and never said what "current" was. It now asks "Switch to C920 HD Pro Webcam?", says which microphone DoublEnder is recording from, and its buttons name both: **Switch to C920 HD Pro Webcam** and **Keep AirPods Pro**. Escape keeps the one you're on.
- **One question when you have a choice.** When you open DoublEnder with three or more microphones connected, it now asks once which one to record from, instead of asking about each USB device in turn. It also asks when your laptop is closed and more than one other microphone is connected, since the built-in one can't hear you then. The microphone it started on is selected, so you can just confirm it. A Bluetooth headset is marked as call quality.

**DoublEnder Cloud**
- Everything above.

**Developer**
- `SwitchOfferWords` words the USB offer. `InputRanking.asksAtLaunch` decides whether a launch asks, among `InputRanking.launchChoices` (every hardware input but a dock's audio port, and the built-in mic only while it can hear), and `presentLaunchChooser` asks, with a radio button per input (`InputChoiceList`). The answer goes through `chooseInput`. `usbOffers` is now `inputOffers`, a `WaitingOffers<InputOffer>`.
- The Help window and the Theory of Operation say so.

## [2.10.4lr] — 2026-11-19

**DoublEnder**
- **The recorder starts on the microphone your Mac is using.** Every launch used to start on the built-in microphone, whatever your Mac was set to. Now, if your Mac's input is a USB microphone or audio interface, the recorder starts on that. The app still never changes your Mac's input setting; it only reads it.
- **A closed laptop no longer records silence.** With the lid closed (on an external display), the built-in microphone hears nothing, but the recorder could still start on it, or switch to it when another microphone was unplugged. It now passes over the built-in microphone while the lid is closed.
- **Bluetooth headsets.** A Bluetooth headset as a microphone records at phone-call quality, and makes what you hear in it sound like a call too. So with the lid open the recorder still starts on the built-in microphone, as before. With the lid closed, or on a Mac with no built-in microphone, it starts on the headset you're using.
- When a microphone is unplugged during a session, the recorder now picks the replacement the same way.

**DoublEnder Cloud**
- Everything above.
- **No "Checking for updates…" behind the first question.** The first time you open DoublEnder Cloud, it asks whether you're a host or a guest. A "Checking for updates…" window used to sit beside that question, animating, while nothing was being checked. It now stays out of the way until there is something to check.

**Developer**
- `InputRanking.startingInput` chooses the input a launch starts on, and the one a lost input falls back to: the system default (`AVCaptureDevice.default(for: .audio)`, read only) when it is a hardware input and not a dock's audio port, a Bluetooth one only when the built-in mic can't hear; then the built-in mic unless the lid is closed (`AudioEngine.isLidClosed`, IOKit's `AppleClamshellState`); then the first hardware input. `InputCandidate` gains `isBluetooth`.
- `UpdatePanel.setHidden` keeps Cloud's launch window out of sight while the launch asks Host or Guest, or whether to move to Applications.
- The Theory of Operation says so.

## [2.10.3lr] — 2026-11-19

A release for DoublEnder Cloud. Nothing changes in DoublEnder itself.

**DoublEnder Cloud**
- **Uninstalling a guest copy opened from its disk image works again.** If you opened DoublEnder Cloud straight from the downloaded disk image and chose **Uninstall** when you quit, it said it couldn't move itself to the Trash, and the disk image stayed open. Now it ejects the disk image when it quits and moves the downloaded `.dmg` file to the Trash. Your recordings on the Desktop are kept, as before.
- **The offer to move to Applications knows it's on a disk image.** For a copy opened from its disk image, the question used to say it was running from the folder it was downloaded to, and after the move the disk image stayed open. It now says it's running from its disk image, and ejects it afterwards.

**Developer**
- macOS translocates an app opened from a quarantined disk image as well as one in Downloads. `GuestUninstall.origin` and `MoveToApplications.decide` now treat a translocated copy whose original is on a mounted disk image as `diskImage`, rather than trying to trash the original on the read-only volume.
- The Theory of Operation's uninstall section says so.

## [2.10.2lr] — 2026-11-18

A release for DoublEnder Cloud's one-time guests. Nothing changes in DoublEnder itself.

**DoublEnder Cloud**
- **A copy you kept now tells you about new versions.** A One-Time Guest copy installs no update by itself. One you kept with **Keep & Quit** used to stay on its version for good, without ever saying a newer one was out. It now checks when it opens and tells you when there is one. It never asks during a recording, and it installs the update only if you choose to.
- **An uninstall that doesn't work now says so.** If DoublEnder Cloud can't move itself to the Trash when you quit (in your Applications folder on an account that isn't an administrator, say), it now tells you and offers to show you where it is. It used to quit as if it had worked.
- **Uninstalling leaves less behind.** DoublEnder Cloud's own folder in Application Support now goes with it. It stays if another copy of DoublEnder Cloud is installed on the Mac, because that copy uses it too.
- **Return no longer uninstalls.** In the question at quit, pressing Return used to choose Uninstall. Now you click the choice you want; Escape still keeps the app.
- **Fewer hosts asked "Host or Guest?" after updating.** A copy that has already updated itself is now recognised as a host's.

**Developer**
- Guest copies run `UpdateCoordinator.checkForUpdates(silent: true)` after launch.
- `GuestUninstall.perform` returns an `Outcome` (`kept`, `removed(clearedSettings:)`, `notRemoved(URL)`). It trashes the Application Support folder and clears the defaults only once the app is in the Trash, and only when no other installed copy shares them.
- `storedOrInferredMode` counts update history as a host's.
- The Theory of Operation has a new section, "Host and guest copies".

## [2.10.1lr] — 2026-11-18

The Service Monitor, new in 2.10.0, now tells the truth about a silent microphone, stays quiet during a take, and records more of what support needs.

**Fixed**
- **A silent microphone now reads as silent.** The Service Monitor's level line borrowed the meter's reading, which never goes below −36 dB, so a microphone sending nothing at all looked louder than a quiet one that was working. It now measures the recording itself: a microphone sending nothing reads **SILENT**, and the level covers the whole five seconds, not the last instant.
- **The Service Monitor makes no sound during a take.** Its click as it opens and closes, and the `degauss` sound, played through your speakers, where your microphone could record them. They are silent while you record.
- **You can scroll back while recording.** The console used to jump to the newest line every few seconds. Scroll up and it now holds where you are, and says **HOLD**. Scroll back down, press End, or type a command to follow again.
- **A take that had to be rebuilt no longer reads as a failure.** When the recording couldn't be finished and DoublEnder rebuilt it from its backup copy, the console said it had failed. It now says it is rebuilding, then whether that worked.
- Smaller fixes:
  - `paths` shows DoublEnder's own folder instead of a line that always read `/`.
  - Pasting stops at the same length as typing.
  - `clear` leaves an empty screen.
  - Closing the console with its close button is noted like turning it off.
  - The console always opens on screen.

**New**
- **The console records more.**
  - It notes each microphone that is plugged in or unplugged, and when an interruption ends.
  - In DoublEnder Cloud, it notes each upload: its start, every failed attempt and what happens next, and how it ended.
  - `dump` also copies whatever DoublEnder has written to the Mac's system log since it opened. That is nothing in a calm session, because DoublEnder only writes there when something goes wrong.

**Developer**
- `TelemetryWindow` builds the `TLM` line from the samples, not the meter:
  - the true peak, and the RMS of the whole interval (one `vDSP_svesq` per buffer);
  - frames from the `CMSampleBuffer`;
  - **SILENT** when every sample is zero.
- `dump` adds the process's own unified log through `OSLogStore(scope: .currentProcessIdentifier)`: the app's subsystem, the latest 2,000 entries, read off the main thread.
- `ServiceSound` mutes the panel's sounds while recording.
- The scrollback follows only while it is at the bottom (`onScrollGeometryChange`).
- `ServiceMonitorPanel.topLeft` keeps the panel inside the screen's visible frame.
- The take's pin waits for the engine to start; a writer failure logs `RECOVERING` and the sidecar rebuild's outcome.
- See "The Service Monitor" in the Theory of Operation.

## [2.10.0lr] — 2026-11-18

A diagnostics console for troubleshooting a take, a safer way back from a bad update, and a take that fails to save no longer freezes the app.

**New**
- **A Service Monitor for troubleshooting.** Open **About DoublEnder** from the DoublEnder menu, then Option-click the icon (or click it three times). A small console opens that shows what the recorder is doing: which microphone it is using, at what sample rate and buffer size, each step of a take, and every few seconds the level and the disk space. Type `help` for its commands; `dump` copies everything to the clipboard to send to whoever is helping you. Nothing in it is saved or sent anywhere by itself, and it is gone when you quit.

**Fixed**
- **Stopping a long take whose file failed to save no longer freezes DoublEnder.** When the recording can't be finished (a full disk is the usual reason), DoublEnder rebuilds it from its backup copy. It used to do that in a way that froze the app for as long as it took, which on a long take was a long time. It now works in the background.
- **A full disk no longer leaves a broken "(recovered)" file.** If there isn't room to rebuild the take, DoublEnder now deletes the part-written copy rather than leaving a file that claims to be the whole take, and keeps the backup so the next launch can try again.
- **The way back from a bad update is kept somewhere safe.** If a new version fails its first launches, DoublEnder puts the previous one back. It kept that previous version in the Mac's temporary folder, which macOS can clear after a few days, so a version you didn't open for a week could have nothing to go back to. It is now kept in DoublEnder's own folder. And an update no longer installs when the disk is too full to record how to undo it.
- **Every USB input is offered at launch, not just the newest.** With a webcam and a USB microphone both plugged in, choosing **Keep Current** for the webcam meant the microphone was never offered. DoublEnder now offers the next one. On a Mac with no built-in microphone, the input it starts on is skipped rather than ending the offers.

**DoublEnder Cloud**
- An upload that fails because the Mac has just woken, or the Wi-Fi has dropped, now waits up to two minutes for the connection to come back before it spends a retry, so it no longer gives up before the Wi-Fi rejoins.
- Quitting while DoublEnder checks for updates in the background no longer throws away an update it had already downloaded.
- A take that was waiting to upload and has since been moved or deleted is now reported at launch, so you know to send it another way. It used to be dropped without a word.
- When a microphone is unplugged during a take, "Uploaded" now waits for "Microphone disconnected" to be closed rather than opening on top of it.

**Developer**
- `DiagnosticLogger` keeps the Service Monitor's lines in a 500-line ring in memory, with the input handshake, low-quality warning, writer-open and take-start lines pinned outside it so a long take can't scroll them out. `log` never waits on the main thread, so the writer queue can't be stalled by the UI. See "The Service Monitor" in the Theory of Operation.
- Recovery at STOP converts the `.pcmrec` sidecar off the main thread (`PCMSidecar.recoverFailedTake`) while `AudioEngine` keeps the sidecar open and locked, so a second copy can't recover it at the same time.
- After an update's swap, the previous version moves to `Previous Version.noindex` beside the update state in Application Support, and the probation record follows it (`UpdateRollback.keepPrevious`). A probation record that can't be saved refuses the swap (`UpdateCommit.Refusal.cannotKeepPrevious`).
- Upload retries wait for `CloudConnectivity.isReady`, for up to 120 s, on a connectivity error (`UploadRetry`). `ModalGate.afterDialogs` runs a dialog once no other is up. `installAtQuit` installs a waiting copy in any phase but `.committing` and `.relaunching`.

## [2.9.0lr] — 2026-11-16

A release synchronized with DoublEnder Cloud 2.9.0cr, adding unified Host and Guest session modes.

**Developer**
- Added `CloudSessionMode` (`host` / `guest`), the themed first-launch setup card (`CloudSetupView`), the Settings mode picker, and self-uninstall / disk-image cleanup (`GuestUninstall`) for DoublEnder Cloud.

## [2.8.7lr] — 2026-11-16

A maintenance release synchronized with DoublEnder Cloud 2.8.7cr.

**Developer**
- Added `GuestUninstall` support for the one-off Guest Cloud build (`GUEST_SESSION=YES`), including origin detection across installed, translocated, and disk-image launches and unit tests (`GuestUninstallTests`).

## [2.8.6lr] — 2026-11-14

DoublEnder leaves your Mac's settings and your other recordings alone. It no longer changes the Mac's microphone for other apps, and a second copy of DoublEnder no longer interferes with the first.

**Fixed**
- **DoublEnder no longer changes your Mac's microphone for other apps.** Every launch used to make the built-in microphone the Mac's input, and so did every microphone you picked. If you were already in a call on a USB microphone, and the call app follows the Mac's input, the call dropped to the laptop microphone. DoublEnder still records from the microphone you pick; it just doesn't change the Mac's choice for anything else.
- **Opening a second copy no longer deletes a take the first one is recording.** DoublEnder and DoublEnder Cloud share the Desktop, and a second copy of either can be opened while the first is recording, from its disk image for example. At launch it took the take being recorded for one left by a crash and deleted it. It now leaves alone any take that is still being written.
- **Opening a second copy no longer deletes the first one's update.** A copy opened from the disk image while the installed one was downloading an update, or holding one ready, deleted it.
- The last two need both copies to be 2.8.6lr or later: an earlier version neither marks what it is using nor checks for it.

**Developer**
- A process holds an flock on what it is using: a take's `.pcmrec` sidecar, created locked while it records (`PCMSidecar`), and an update's staging folder from the moment it goes on the staging journal (`InUseLock`). Crash recovery and the launch sweep pass over anything locked. The kernel drops the lock when the process ends, however it ends, so what a crash leaves is still recovered or swept at the next launch. See the Theory of Operation.
- `setDevice` no longer sets the system default input. It remembers the pick instead, and `start()` (TRY AGAIN) rebuilds the session on it while it is connected (`AudioEngine.restartInputUID`); it used to take the system default, which was the pick only because `setDevice` had moved it.
- `release.sh` sets `POSIX_TRAPS` before its EXIT trap, so a step that fails inside a function still runs the cleanup.

## [2.8.5lr] — 2026-11-14

Microphones are handled better. A USB microphone is always offered, the microphone you picked comes back by itself when it reconnects, and no dialog holds up a take while it waits for a click.

**New**
- **The microphone you picked comes back by itself.** If the input you chose drops out, unplugged or switched off, and then returns, DoublEnder switches back to it and says "Back on" with its name for ten seconds. It never switches during a take, and if you picked another input in the meantime, that one stays.
- **A USB microphone plugged in during a take is offered after it.** Once the take has finished and its confirmation is closed, DoublEnder asks whether to switch to it.

**Fixed**
- **The offer to switch to a USB microphone could be lost.** In 2.8.4, an offer that arrived while another dialog was up was never shown. It now waits for that dialog to close.
- **Dialogs no longer hold anything up.** While "Microphone disconnected" or "Recording saved" waited for a click, DoublEnder couldn't carry on with what came after it. It now does.
- **RECORD on a first launch.** RECORD now stays off until you've answered the microphone question, instead of failing with "Audio engine is not running".
- **A take that ends while "Recording in progress" is up.** If the take ended under the quit question, because the microphone was unplugged or the disk filled, Stop & Save reported "No audio was captured" for a take that had been saved. The quit is now decided from what is actually happening.
- **A microphone that reconnects on a Mac with no built-in microphone is used again.** It used to stay silent until you picked it again.

**Developer**
- Offers wait in `WaitingOffers` and open from the run loop, and the engine reports a closed take or a lost input through `MainRunLoop.deliver`, so none of the recorder's dialogs holds the main queue. See the Theory of Operation.
- A clean quit before the recorder opens no longer counts as a failed start of a new version.
- Running the tests no longer asks for microphone access or takes the keyboard.

## [2.8.4lr] — 2026-11-13

Nothing changes in how DoublEnder records. This release makes updating safer. Most of it takes effect from the update after this one, because the version you have now installs this one.

**New**
- **If a new version won't start, DoublEnder goes back to the one you had.** Before an update replaces anything, DoublEnder checks that the new version starts on your Mac. After installing, it keeps the previous version until the new one has been open for a few seconds. If the new version fails to open three times in a row, DoublEnder puts the previous version back and reopens it, and doesn't offer that version again at launch. **Check for Updates…** still offers it if you ask.

**Changed**
- **An update waits for your recording before it downloads, not just before it installs.** Downloading and unpacking a new version no longer runs alongside a take. If you start recording during a download, the download stops and starts again once you've finished.
- **Nothing from the updater appears over a recording.** If an update fails while you're recording, DoublEnder tells you after you stop. An update that had to wait asks before it relaunches, and never relaunches while any DoublEnder dialog is open.
- **An update won't fill your disk.** It doesn't start unless there's room for the new version and enough left over to start a recording. A download that stops making progress for 30 seconds is given up.
- **Quitting during an update leaves nothing behind.** DoublEnder stops the download and cleans up before it quits. Anything an interrupted update left, after a force quit or a crash, is removed the next time DoublEnder opens.
- **A copy that can't update itself where it is says so up front.** On a drive that can't swap an app in one step, such as an exFAT or network drive, the prompt explains and offers **Download**. It used to download everything first and then fail.

**Fixed**
- **Cancel stops an update at once.** While DoublEnder was checking a download, Cancel waited for the check to finish.
- **One update at a time.** Choosing **Check for Updates…** while the check at launch was still answering could show two prompts and start two downloads. It now brings up the update already under way.
- **The USB audio prompt no longer opens on top of another dialog.** The new device is in the input picker either way.

**Developer**
- One `UpdateCoordinator` runs every update. `AppActivity` is the single definition of what the app is in the middle of, and both the quit intercept and the updater read it, so an update's own quit never meets the "Recording in progress" question. Every dialog opens through `ModalGate`.
- The install is one synchronous step (`UpdateCommit`), with no suspension from its last check to the quit. It re-checks the staged copy, confirms the app at its path is still the running one, and starts the relaunch helper before the swap. Probation and rollback are in `UpdateRollback`. See "SelfUpdater — installing an update" in the Theory of Operation.
- A modal started inside a main actor task stops the main dispatch queue until it closes. The updater's dialogs now open from the run loop instead.
- `SelfUpdater.swift`, shared with the sibling apps, runs hdiutil and ditto with a deadline and real cancellation, and limits downloads by stall time, size and free space. All ten copies were updated together.
- Running the tests no longer asks for microphone access.

## [2.8.3lr] — 2026-11-11

Nothing changes in how DoublEnder records. This release comes out alongside DoublEnder Cloud 2.8.3cr, whose updates now install before it opens.

**Developer**
- The release script no longer deletes old release pages when it can't confirm which ones to keep. It used to treat a failed lookup as "nothing to protect" and could remove the last release for an older macOS.
- The shared-files check compares against Transcoder, the newest sibling app.
- Quitting before the recorder window exists no longer builds the recorder just to ask whether it is recording.

## [2.8.2lr] — 2026-11-08

**Changed**
- **Help explains what DoublEnder may tell you while you record.** A new section covers the no-voice pop-up, the Microphone disconnected alert, and the prompt that appears when you plug in a USB audio device.
- **Help says which settings DoublEnder remembers.** The format you pick stays picked. The filename and notes start empty each time DoublEnder opens.

**Fixed**
- **Mistakes in Help.** The gear sits to the right of the level meter, not the record button, and the list of apps that play your file no longer names one that doesn't exist. ⌘W is listed next to ⌘Q, since both ask before quitting during a recording.

**Developer**
- The Theory of Operation catches up with `release.sh` (the test step, the main-only check, the minimum-macOS footer, and the pruning rule that keeps the last release for each older macOS) and with the update checker's minimum-macOS gate. New sections cover the Cloud name prompt, the RETRY UPLOAD card and a table of what persists across launches, and the HTML manual gains the input fallback after a disconnect between takes.
- The README and the app page describe the no-voice warning, input changes and the disk space guard, and the screenshots show 2.8.1.
- An unused "Start recording?" prompt, left from the withdrawn auto-record countdown, is gone.

## [2.8.1lr] — 2026-11-08

This is the first release DoublEnder 2.8.0 can install by itself: choose **Update and Relaunch** when it offers the update.

**Changed**
- **The level meter hears every input of an interface with many.** Some audio interfaces give macOS many inputs without saying which is which: the Neumann MT 48 gives 32. The recording takes in all of them, but the level meter and the no-voice warning listened to the first one only. A mic plugged into the second input recorded normally while the meter stayed dark, and after 2 minutes the no-voice warning appeared. The meter and the warning now hear every input, as the recording does, and show anything else the interface sends on its other inputs too.
- **An update that had to wait asks before relaunching.** If you start an update during a recording, DoublEnder downloads it and waits for the take to finish, as before. Then it asks before relaunching, because a relaunch would clear the confirmation on screen. **Not Now** leaves the update for later. This applies to updates from this version on.

**Developer**
- `PCMSidecar.writerMixGains` weights each channel 1 when a source has three or more channels and no channel layout, which is how AVAssetWriter mixes them to the mono file. That was measured from 3 to 32 channels, interleaved and planar. `PCMSidecarTests` writes 3, 4, 8 and 32 such channels through the writer on every CI run. See "The mono mix" in the Theory of Operation.
- `SelfUpdater.swift` is shared verbatim with the sibling apps, and `scripts/check-shared.sh` compares it. The prompt, the progress window and the relaunch moved into it, so `UpdateChecker` only fills in a `SelfUpdatePrompt`.

## [2.8.0lr] — 2026-10-31

**New**
- **DoublEnder updates itself.** The update prompt now offers **Update and Relaunch**. DoublEnder downloads the new version, checks that it's a signed release, replaces itself and reopens, with no disk image to open or app to drag. This starts with the update after this one: to get 2.8.0, download it as usual.
- **An update never interrupts a recording.** If you start an update during a take, it downloads and waits for the take to finish before relaunching.

**Changed**
- **No update prompt during a take.** The check at launch could answer just after you pressed RECORD and put a prompt on top of the recording. It now stays quiet, and the next launch offers the update.
- **If DoublEnder can't update itself, it says why.** A copy running from the disk image, or one you don't have permission to change, still offers **Download**, with the reason. So does any update that fails, and the installed app is left as it was.

**Developer**
- `SelfUpdater` needs no update feed or new key: it relies on the Developer ID signature that release DMGs and apps already carry. The DMG's signature is checked before it's mounted. The app inside must match this build's bundle identifier and team, be newer than the installed version, and run on this Mac's macOS and processor. See "SelfUpdater — installing an update" in the Theory of Operation.

## [2.7.0lr] — 2026-10-30

**New**
- **A warning when a recording has no voice in it.** DoublEnder now listens during a take, and if it hears no voice for 2 minutes from the start, or for 10 minutes once it has heard one, a pop-up says so. An empty jack, a muted mic or a cable that has come out all look like a healthy recording otherwise, and the level meter just stays dark. The pop-up floats above your other apps, including a full-screen call, without taking the keyboard or making a sound, and it goes away when a voice comes back. Its **Open DoublEnder** button brings the app forward. The recording itself is never affected, and no audio is kept for this or sent anywhere.
- **The confirmation says so too.** A take long enough to be warned about that never had a voice in it says so when it's saved.

**Changed**
- **A dock's audio port no longer passes for a microphone.** A dock's headset jack looks like any other USB input to macOS. On a Mac with no built-in mic, such as a Mac mini, DoublEnder could start on one, or offer it as a mic. It now prefers any other input, never offers a dock's port when one appears, and only starts on it if there is nothing else. It's still in the input list if you want it.
- **The USB prompt says "USB audio input detected"**, since not everything it finds is a mic.
- **Disconnect alerts name the input you were switched to**, rather than always saying the built-in mic, which a Mac mini or Mac Studio doesn't have. They warn you if it's a dock's port, and say so if there's nothing to switch to. The no-audio error no longer tells you to use a built-in mic either.

**Developer**
- `VoiceDetector` tells a voice from noise by how the level moves: at least two bursts of 150 ms, 10 dB above the quietest tenth of the last 5 seconds and above -55 dBFS. The thresholds were set against the tracks of a real 75-minute show, where hosts who were only listening went up to 305 seconds without a word, and checked against a real 66-minute take of nothing but input noise. See "The no-voice watch" in the Theory of Operation.
- `InputRanking` decides which inputs count as a dock's port, by name, for USB inputs only.

## [2.6.0lr] — 2026-10-04

**Changed**
- **DoublEnder now requires macOS 15 (Sequoia) or later.** It ran on macOS 13 and 14 until now. GitHub no longer offers macOS 14 to test on, so nothing could check DoublEnder there any more. On an older Mac, keep 2.5.10lr: from that version on, the update check sees that this release needs macOS 15 and doesn't offer it.

**Developer**
- The macOS 13 and 14 fallbacks are gone: `focusEffectDisabledIfAvailable()` and `View+Compat.swift`, the `AVCaptureDevice.devices(for:)` path in device enumeration, and the `allowsWindowActivationEvents` availability check. The capture-session observers use the notification names macOS 15 introduced, since the old `AVCaptureSession*` constants are deprecated from 15 on.
- The theory docs drop the macOS 13 enumeration path, and note that `@Observable` is now a choice rather than ruled out by the deployment target.

## [2.5.10lr] — 2026-10-03

**Changed**
- **Check for Updates won't offer a version this Mac can't run.** From this release on, every DoublEnder release says which macOS it needs, and the update check reads it. When a newer version needs a newer macOS than this Mac has, Check for Updates… says which macOS that is instead of offering the download, and the check at launch says nothing. This is in place before any release needs macOS 15: without it, an older Mac would be offered that release, and dragging the app into Applications would replace the working copy with one that does not open.

**Developer**
- `release.sh` runs the test suite before the version bump, with the Xcode that builds the release. CI tests with Xcode 26.3, and its Xcode 27 leg is a preview. `--skip-tests` skips it for an emergency release. It regenerates the project first, as the version bump does.
- `release.sh` reads the minimum macOS from the built app's `LSMinimumSystemVersion` and ends every release's notes with it: a "Requires macOS" line, and a `<!-- minimum-macos: … -->` marker that the update check reads and GitHub does not show.
- `release.sh` releases only from `main`, and finds the Cloud overlay's git directory in `~/Projects`.
- CI tests on `macos-26` as well as `macos-15`, and on `macos-26-intel`, the first time anything has run the Intel half of the app. CI also builds and tests on GitHub's `xcode-27` runner, macOS 27 with Xcode 27.0, which is the toolchain releases are built with.

## [2.5.9lr] — 2026-09-27

**Fixed**
- **The record button looks the same on every Mac.** Its label used whichever of a few fonts the Mac happened to have installed, so PRESS TO RECORD looked different from one Mac to the next, and on macOS 15 the wider font it found there cut off the first and last letters. DoublEnder now ships its own font for the button, Saira, so every Mac draws it the same way.

**Developer**
- Saira Regular (SIL Open Font License 1.1) is bundled and registered at launch alongside DSEG7, and its licence ships in the app. `panelFont` no longer looks for installed fonts, the label's vertical nudge, which only suited Eurostile, is gone, and so is the unused `handelFont`.

## [2.5.8lr] — 2026-09-27

**Changed**
- Nothing changes in how DoublEnder records. This release keeps DoublEnder and DoublEnder Cloud on the same version; its work is for the Cloud session monitor.

**Developer**
- The engine records why it ended a take and counts a take's interruptions. `SessionDiagnostics` describes the Mac, the input and the last take for the Cloud heartbeat, and 14 new tests hold it to its privacy rules. The Local build compiles it but never sends it.
- `release.sh` checks the Cloud overlay's repo before building: clean, on main, and in sync with its remote.
- Barkeep joins the sibling apps whose shared files `check-shared.sh` compares.

## [2.5.7lr] — 2026-09-27

**Fixed**
- **Crash recovery no longer offers to keep a recording that won't play.** After a crash, the recovery dialog judged whether the interrupted file was a finished recording by its size, and almost every crashed recording is large enough to pass. So it offered Keep Saved for a file that would not open, and keeping it discarded the recovery copy, the only way back to that audio. It now checks that the file actually plays.
- **The level meter shows the level you're recording.** With a two-channel interface, the file came out 3 dB louder than the meter showed, so a voice sent to both inputs could clip the recording while the meter still showed headroom. The meter, and the crash-recovery copy, now mix the channels the way the recording does.
- **A brief interruption no longer ends the take early, and a silent restart is caught.** When another app took the microphone, DoublEnder gave up after 3 seconds rather than the intended 5. And if the input came back but sent no sound, nothing noticed. Both are fixed.
- **No more "your audio is safe" when nothing was captured.** If a recording failed before any sound arrived, DoublEnder said the audio was safe and would be recovered on relaunch, though there was nothing to recover. It now says no audio was captured.
- **A take stopped for lack of disk space says so.** When the Desktop's disk ran low mid-recording, the take was saved with the usual confirmation and no reason given. The confirmation now says the recording stopped early, and why.
- **The Desktop permission prompt explains itself.** macOS asks before DoublEnder reads your Desktop, where it saves recordings and looks for any left by a crash, and the prompt now says why. Help names both launch prompts and where to turn each back on, and no longer says the RECORDING light flashes: it has been solid since 2.2.0.

**Developer**
- The Theory of Operation and the manual were checked claim by claim against the code, the project history and tests of AVAssetWriter's behaviour, and corrected, including the release pipeline. Stale code comments were corrected too.
- `release.sh` checks that `gcloud` can reach the download bucket before building, and prunes Pages deployments with `prune-deployments`, keeping ten and always the live one. Its unused staging directory is gone.

## [2.5.6lr] — 2026-09-26

**Fixed**
- **The window can be moved on macOS 27.** macOS 27 stopped moving a window by its background when the click lands on SwiftUI content, which is all the faceplate is, so DoublEnder stayed where it first opened, in the middle of the screen. The faceplate now moves its own window: drag it by the bezel, or by the screen between the controls, on every macOS version. On macOS 15 and later a drag also works on the first click from another app. The crash-recovery dialog and the recording-saved confirmation can be dragged by their empty area too.
- **Dialogs open in the middle of the screen.** They were placed before they had a size, so each opened with its corner in the middle, up and to the right of centre.
- **⌘W quits, after the same check as ⌘Q.** It did nothing, because the window has no close button. During a recording it now asks whether to stop and save, as ⌘Q does.
- **There is only ever one recorder window.** File ▸ New Window, and clicking the Dock icon while the recorder was hidden, opened a second faceplate with a title bar and none of the first one's behaviour. The menu item is gone, and the Dock icon brings back the one recorder.
- **DoublEnder builds its own window.** The recorder was SwiftUI's window, converted after launch by swapping its class, which cut it off from SwiftUI's handling of it. The window is now DoublEnder's own, borderless from its first frame, and it opens where you left it, including the first time after this update.

**Developer**
- The Theory of Operation and the manual explain the app's own window and how it moves, and correct what they said about the class swap.

## [2.5.5lr] — 2026-09-24

**Fixed**
- **The app keeps its notarization once it is out of the disk image.** Only the disk image was stapled, so the copy dragged into Applications — the only one anyone runs — carried no ticket of its own, and Gatekeeper had to ask Apple about it on first launch, which needs a working network. The app is now notarized and stapled by itself before the image is built around it, and the release checks the ticket on the copy that ships.
- **The disk image is signed.** Only the app inside it was, so `spctl` reported the download itself as having "no usable signature", even with a valid ticket stapled to it.

**Developer**
- **Running the tests no longer touches your settings.** The tests run inside DoublEnder, so a test run started all of it. That cleared the session's custom filename, asked for the microphone, recorded connected USB devices, scanned for unfinished recordings and checked for updates. One test also wrote a name over the remembered guest name before putting it back. Now a test run starts the app with no window, and a test's settings go to a scratch store in the temporary folder.
- The tests run in CI.
- `release.sh` no longer bumps the deprecated Homebrew cask: the app updates itself from GitHub. It requires curated release notes, leaves no version bump behind when interrupted, and says when a locked screen rather than a missing profile stops notarization.
- The project site is served as written, without Jekyll.
- `scripts/check-shared.sh` looks for the sibling repos beside the main checkout, so a release made from a worktree compares the shared files. Before, it compared none and still reported them in sync.
