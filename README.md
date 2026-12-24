# DoublEnder
### Minimal macOS Audio Recorder

<p align="center">
  <strong>Dead-simple guest recording for podcasters</strong>
  <br />
  <strong>Version:</strong> 2.11.12lr
  <br />
  <a href="https://sevmorris.github.io/DoublEnder/">App Page</a>
  ·
  <a href="https://sevmorris.github.io/DoublEnder/manual/theory.html">Theory of Operation</a>
</p>

> **No installer needed.** DoublEnder is a self-contained app — just double-click it wherever it is: your Desktop, Downloads folder, an external drive, or anywhere else you like.

**[Download Latest (DMG)](https://github.com/sevmorris/DoublEnder/releases/latest/download/DoublEnder-v2.11.12lr.dmg)**

Updates come from the app itself: DoublEnder checks GitHub for a new version at launch and from **Check for Updates…** in the app menu, and **Update and Relaunch** installs the new version over the old one. A copy that can't replace itself, such as one still running from the disk image, offers the DMG instead.

---

Pick your microphone, hit the button, get an AAC file on your Desktop. That's it.

Designed for podcast guests who shouldn't need to know anything about audio. No setup, no account, no cloud. You send them the app; they record their side of the conversation and send you the file.

<p align="center">
  <img src="docs/images/doublender-idle.png" width="49%" alt="DoublEnder — idle" />
  <img src="docs/images/doublender-recording.png" width="49%" alt="DoublEnder — recording" />
</p>

---

## Features

- **One-button recording** to AAC (M4A, 256 kbps at 48 kHz, mono) or WAV (24-bit PCM, mono at the input device's native sample rate)
- **Settings popover** (gear icon) — override the filename prefix, attach notes (written as file description metadata), or switch output format
- **Input selector** — pick any system audio input from the mic dropdown
- **Level meter** — lights up when audio is coming in so you know the mic is working, at the level the file records (no gain control in the app)
- **No-voice warning** — two minutes into a recording with no voice in it, or ten minutes after the last one, a pop-up floats over your call app, so a muted or wrong mic is caught early; it never stops or changes the recording
- **No DSP processing** — what the mic captures is what hits the file (apart from the unavoidable AAC encode if you pick m4a)
- **LCD-style timer** — seven-segment HH:MM:SS readout with visible ghost segments
- **Save confirmation** — when a recording finishes, a confirmation dialog shows the saved filename (always visible, even if notifications are off)
- **Native notifications** — if enabled in System Settings, a banner also appears with a Reveal in Finder action
- **Quit protection** — ⌘Q during a recording prompts to save or discard before terminating
- **Crash recovery** — if the app exits unexpectedly mid-record, an AAC recording is kept up to about two seconds before it stopped, and the next launch says so; a WAV recording's crash backup is re-wrapped into a playable WAV (or you can delete it)
- **Input changes** — if the mic disconnects mid-recording, the take is stopped and saved, and DoublEnder switches to another input and says which; a newly plugged-in USB input is offered as a switch
- **Disk space guard** — a recording won't start without room for it. Below 1 GB free, a WAV recording deletes its crash backup and keeps going, which makes the remaining space last over twice as long; one that still runs the Desktop's disk low is stopped and saved, with the reason on its confirmation
- **Updates** — DoublEnder checks for a new version at launch and from Check for Updates… in the app menu; Update and Relaunch installs it in place, waiting for a recording to finish first

**Output:** `DoublEnder_<timestamp>.m4a` saved to your Desktop (or `.wav` if WAV is selected — 24-bit PCM, mono at the input device's native sample rate). The filename prefix is overridable from the settings popover.

---

## Operational Specifications

- **Environment:** macOS 15.0+ (Sequoia); Apple Silicon and Intel
- **Output Format:** AAC/M4A (256 kbps) or WAV (24-bit PCM), mono
- **Dependencies:** None — fully self-contained

## Building from Source

```bash
git clone https://github.com/sevmorris/DoublEnder.git
cd DoublEnder
open DoublEnder.xcodeproj
```

Or from the command line:

```bash
xcodebuild -project DoublEnder.xcodeproj -scheme DoublEnder -configuration Release
```

The project is generated from `project.yml` via [XcodeGen](https://github.com/yonaskolb/XcodeGen) — if you edit `project.yml`, run `xcodegen generate` to regenerate the Xcode project.

## Technical Origin
I designed the recording workflow and UI. The Swift implementation was built with AI assistance. The app deliberately does no DSP — what the mic captures is what hits the file (apart from the unavoidable AAC encode when recording M4A).

---

### Support
If DoublEnder saves you time, [buy me a coffee](https://ko-fi.com/sevmo). Free forever either way.

### License
Copyright © 2026 Seven Morris.
Distributed under the [MIT License](LICENSE).

Bundled fonts, both licensed under the SIL Open Font License 1.1: [DSEG7 Classic](https://github.com/keshikan/DSEG) by keshikan, and [Saira](https://github.com/Omnibus-Type/Saira) by The Saira Project Authors (licence text in `DoublEnder/Resources/Fonts/Saira-OFL.txt`).
