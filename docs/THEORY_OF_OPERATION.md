# DoublEnder — Theory of Operation

**Version:** 2.11.12lr

---

## Table of Contents

1. [Product Overview](#1-product-overview)
2. [Architecture Overview](#2-architecture-overview)
3. [Audio Capture Pipeline](#3-audio-capture-pipeline)
4. [The State Machine](#4-the-state-machine)
5. [Robustness Architecture](#5-robustness-architecture)
6. [Device Management and Hot-Plug](#6-device-management-and-hot-plug)
7. [Crash Recovery in Detail](#7-crash-recovery-in-detail)
8. [Cloud Variant — What's Added](#8-cloud-variant--whats-added)
9. [App Lifecycle and Release Model](#9-app-lifecycle-and-release-model)
10. [Known Constraints and Design Decisions](#10-known-constraints-and-design-decisions)

---

## 1. Product Overview

### What the name means

A "double-ender" is a standard remote podcast recording technique. The host and guest each record their own microphone locally, then a producer combines the two independent recordings in post. This eliminates the compression artifacts and latency of a live stream capture and gives the editor full-quality stems from both sides. DoublEnder is the guest's end of that equation — the host typically uses professional DAW software; the guest needs something that can't be misconfigured.

### Who it's for and what problem it solves

DoublEnder is for podcast guests who should not need to know anything about audio. The problem is that most recording software is either consumer-grade and unpredictable (built for voice notes, with compressed defaults, and quiet about what survives a crash mid-take) or professional and intimidating. DoublEnder occupies the gap: it produces production-usable files, survives crashes and device disconnects, and presents little more than a microphone picker and a single button.

The design philosophy is deliberately Voice Memos-like in UX simplicity and field-recorder-like in reliability. It is closer to a hardware recorder (Zoom H6, Sound Devices MixPre) than to a consumer screen recorder: it records continuously to a safe format, protects each take against a crash, and never silently loses a take.

### The two variants

Both build from the one `DoublEnder/` source tree. They differ in what is compiled in — the Local target leaves out the four Cloud-only source files, which exist only in the private overlay, and the Cloud target leaves out `ContentView.swift` in favour of `CloudContentView` — and in what assets and credentials are bundled.

| Variant | Version suffix | Key addition | Distribution |
|---|---|---|---|
| **DoublEnder Local** | `lr` | — | GitHub releases + GCS permalink |
| **DoublEnder Cloud** | `cr` | GCS resumable upload (Uploader, CloudConnectivity, CloudContentView, `GCS_ENABLED` flag), session heartbeat (SessionHeartbeat), pre-recording name prompt (`REQUIRE_RECORDING_NAME_AT_START`), a runtime switch that turns all of the above off for a session (§8), and Cloud-only art in `CloudAssets.xcassets` — the blue LED pair and the `CLOUD` label overlay (§2) | GCS (private) |

The `GCS_ENABLED` Swift compilation condition gates every Cloud-only code path. Every `#if GCS_ENABLED` block in the shared source tree compiles to nothing in Local builds, so the service-account key and upload logic are never shipped in the public app.

---

## 2. Architecture Overview

### Component map

```
┌─────────────────────────────────────────────────────────────┐
│                     DoublEnderApp (AppDelegate)              │
│  recorder window · quit intercept · crash recovery scan     │
└───────────────────────────┬─────────────────────────────────┘
                            │ @NSApplicationDelegateAdaptor
                            ▼
┌─────────────────────────────────────────────────────────────┐
│                    RecorderViewModel (shared singleton)      │
│  AppState · timers · disk watch · device selection logic    │
│  isFinalizingRecording · USB first-seen map                 │
└──────────┬──────────────────────────────┬───────────────────┘
           │ owns · Combine sinks          │ @ObservedObject
           ▼                              ▼
┌──────────────────┐              ┌────────────────────────────┐
│   AudioEngine    │              │   ContentView /            │
│                  │              │   CloudContentView         │
│  AVCaptureSession│              │                            │
│  AVAssetWriter   │              │  FaceplateDesign system    │
│  PCMSidecar      │              │  NSPopover-based settings  │
│  Watchdogs       │              │  RecorderMainPanel         │
└──────────────────┘              └────────────────────────────┘
```

### Layer responsibilities

**AppDelegate** owns what SwiftUI's scenes can't: the recorder window itself (`FaceplateWindow`, borderless yet able to become key, on screen before SwiftUI's launch pass; see §10), the quit intercept (`applicationShouldTerminate`, which ⌘W reaches too), and the crash-recovery scan, which hides the recorder until every recovered take is dealt with.

**RecorderViewModel** is the single source of truth. It holds `AppState`, the take's timers (elapsed time, the disk watch and the input-health poll; the watchdogs live in AudioEngine), the `selectedInputDeviceID`, and user preferences. It mediates between AppDelegate's event-driven callbacks (quit, crash-recovery) and AudioEngine's completion handlers. It is a singleton (`shared`) because AppDelegate needs access independently of SwiftUI's view hierarchy.

**AudioEngine** owns all AVFoundation objects. It knows nothing about SwiftUI or app state — it publishes `@Published` flags and fires callbacks that the VM handles. This isolation means the engine can be rebuilt, stopped, or torn down without touching the UI layer.

**PCMSidecar** is a pure I/O object. It writes a flat raw-PCM crash-recovery file alongside the main output. It has no dependencies on AudioEngine or the VM — AudioEngine calls it from the writer delegate queue.

**The faceplate** is a layered SwiftUI stack: a `ZStack` with the screen surface behind, interactive content (RecorderMainPanel) in the middle, then the faceplate PNG as a non-interactive decoration, then (on Cloud) a transparent label overlay, a screen glow, and finally the LED images. Beneath all of it is `WindowDragArea`, which moves the window when the faceplate is dragged (see "Moving the window" in §10). The window is borderless with a transparent background — the faceplate image provides the visual frame — so the plate carries its own Close and Minimize buttons (`FaceplateWindowControls`) in its top-left corner (see "Close and Minimize" in §10). Settings and device-picker popovers are standard `NSPopover`s that float outside the borderless window.

**One plate, variant overlays.** `de_faceplate` lives in `SharedAssets.xcassets` and is rendered by *both* variants. It carries the brushed metal, the bezel, the DoublEnder wordmark, and the engraved `RECORDING` label. The only variant-specific art is the Cloud build's engraved `CLOUD` label:

| Overlay | Catalog | Appears in |
|---|---|---|
| `de_cloud_label` (engraved `CLOUD` label) | `CloudAssets.xcassets` | Cloud only |

Overlays are **authored** full-canvas, on the plate's own 5480 × 4680 canvas, so they register with it exactly and no position has to be measured by hand. They are **shipped cropped**: an overlay is decoded at full resolution however little of it is ink, costing roughly 98 MB of resident memory each — measured by removing one layer and watching the app drop from 350 MB to 242 MB. `tools/crop-overlay.py` crops an export to its ink and emits the frame and centre that put it back in the same place, in base-design points so it still scales. Re-run the tool when the art changes rather than hand-editing the constants.

The Cloud target excludes `Assets.xcassets` and adds `CloudAssets.xcassets`, so variant-specific art resolves per build with no conditional in the view. The alternative — a complete plate per variant — was rejected because the viewport cutout must line up exactly with the hardcoded `vpTop/vpLeading/vpTrailing/vpBottom` insets; a single shared plate makes that alignment identical by construction, where two plates could drift a few pixels apart in one variant only.

**The LEDs are not in the art.** Each LED asset supplies its own recessed socket and ring, and is composited over the plate; the plate has no holes drawn in it. Their coordinates are derived, not hardcoded: the column is right-aligned to the screen bezel's measured outer edge (`bezelRightEdge`), and each light is vertically centred on the engraved label it belongs to. Both LEDs are solid — see §8.

**One scale factor.** All faceplate geometry and type derive from `FaceplateDesign.scale` through `FaceplateDesign.s(_:)`. The base 1.0 design is a 504 × 430 window; the shipped scale is 1.2, so the real window is 604.8 × 516. Resizing the whole UI is that one constant — the plate art is 5480 px wide, roughly 9× oversampled even at 1.2, so no scale change needs new assets. `ledSize` scales with it deliberately: the engraved labels are baked into the plate and grow with it, and what matters is the light's proportion to the word it labels.

### Why this architecture vs. alternatives

**AVCaptureSession over AVAudioEngine:** AVAudioEngine uses an installTap approach that delivers samples through AVAudioPCMBuffer intermediates and requires explicit format negotiation. The old AUHAL-based path (used up to 1.6.26; AVCaptureSession replaced it in 1.6.27) had a race condition: when a USB device was selected, AUHAL's `kAudioUnitProperty_CurrentDevice` setter needed the device's hardware stream description to already be available, but fresh USB devices sometimes hadn't committed it yet, causing silent capture failures or click artifacts regardless of retry delay. AVCaptureSession binds the device directly (not via the system default), and delivering buffers in the device's native format through `AVCaptureAudioDataOutput` eliminates both the format negotiation and the AUHAL race. The capture-stage format conversion that produced click artifacts in every earlier attempt is simply not present.

**AVAssetWriter over AudioFile / ExtAudioFile / custom PCM writer:** AVAssetWriter writes the audio into the output file as it records — there is no temp file and no move on stop. It handles AAC encoding internally, writes the moov atom for M4A at `finishWriting`, and applies any necessary sample-rate conversion (for AAC only; WAV is written at native rate). It is a system framework with failure surfaces (writer status, write errors) that are explicit and catchable.

**Observable pattern:** RecorderViewModel conforms to `ObservableObject` with explicit `@Published` properties rather than using the newer `@Observable` macro. That began as a requirement, while the deployment target was macOS 13 and the Observation framework behind `@Observable` needed 14. The target is 15 now, so it is a choice that could be revisited. `@ObservedObject` on the view side, and `objectWillChange.send()` from Combine sinks that forward AudioEngine's `@Published` flags, cover everything; AppDelegate simply reads the shared instance.

---

## 3. Audio Capture Pipeline

### End-to-end data flow

```mermaid
graph LR
    A[Physical mic\nHardware] -->|CoreAudio driver| B[AVCaptureSession\nsessionQueue]
    B -->|CMSampleBuffer| C[captureOutput delegate\nwriterQueue]
    C -->|isRecording = false| D[Meter update only]
    C -->|isRecording = true| E{First buffer?}
    E -->|yes| F[Build AVAssetWriterInput\nwith sourceFormatHint\nStart writing session]
    E -->|no| G[AVAssetWriterInput.append]
    F --> G
    G -->|success| H[AVAssetWriter\nstreams to file]
    G -->|parallel| I[PCMSidecar.append\nnormalize → Float32 mono\nwrite to .pcmrec]
    G -->|success| J[markDataFlowing\nre-arm data-flow watchdog\nupdate isWritingData]
    H -->|stopRecording| K[finishWriting\nmoov atom written\nfile complete]
    I -->|stopRecording success| L[sidecar.discard\ndelete .pcmrec]
    I -->|stopRecording failure| M[sidecar.flush, kept open\nrecovered, then closed]
```

### Two serial queues

**`sessionQueue` (`.userInitiated`):** All `AVCaptureSession` configuration and control runs here. `startRunning()` is a blocking call; Apple recommends it and all `beginConfiguration/commitConfiguration/stopRunning` calls be on a dedicated serial non-main queue. Every `rebuildSession` invocation dispatches its entire body to this queue and hops results back to the main actor.

**`writerQueue` (`.userInitiated`):** Set as the `setSampleBufferDelegate(_, queue:)` argument. Every `CMSampleBuffer` delivery lands here in serial order — the delegate and `AVAssetWriterInput.append` run synchronously on this queue. `PCMSidecar.append` is *invoked* from the delegate on `writerQueue`, but the sidecar's disk writes are dispatched to a separate `ioQueue` (see §3 sidecar) so capture is never blocked on sidecar I/O. `stopRecording` drains `writerQueue` with `writerQueue.sync {}` before taking the writer lock, guaranteeing any in-flight delegate call completes before writer refs are cleared; `sidecar.close()` / `sidecar.discard()` then `ioQueue.sync {}` to flush pending sidecar writes.

`writerLock` (an `NSLock`) mediates shared state between main-thread callers (`startRecording`, `stopRecording`, `cancelRecording`) and the delegate (which arrives on `writerQueue`). The lock scope is kept as narrow as possible: only the operations that read or write `assetWriter`, `assetWriterInput`, `pcmSidecar`, `pendingOutputSettings`, `pendingFileURL`, and the error/drop counters.

### Why AVCaptureAudioDataOutput has no `audioSettings`

The `AVCaptureAudioDataOutput` is created with default `audioSettings` (nil), so the session delivers CMSampleBuffers in whatever native format the device produces — linear PCM at the device's own bit depth, sample rate and channel layout (24-bit integer from many USB interfaces, 32-bit float from others). This is intentional.

Every prior attempt to set explicit `audioSettings` (specifying a target format like `AVLinearPCMBitDepthKey: 16`) produced click artifacts at format conversion boundaries — most noticeably at USB device attach/detach and on macOS CoreAudio reconfiguration events. The AVAssetWriter's internal transcoder handles format adaptation far more reliably when it sees the source format hint at writer-input creation time. No per-buffer PCM conversion happens anywhere in the hot path.

### The lazy AVAssetWriterInput

`startRecording()` creates the `AVAssetWriter` and stores the output settings (`pendingOutputSettings`) but does **not** create an `AVAssetWriterInput`. That happens in `captureOutput(_:didOutput:from:)` on the very first CMSampleBuffer.

The reason is `sourceFormatHint`. The `AVAssetWriterInput` initializer accepts a `CMFormatDescription` that describes the source PCM it will receive, and taking it from the first buffer's actual format description means the writer is configured, when the input is created, for exactly what the device delivers. The hint is not strictly required: in a test on macOS 26.7 with the app's settings, an input created without one accepted the same Int24 buffers and wrote a correct file, for both AAC and WAV. It is used because it states the real source format rather than leaving the writer to learn it from the first append. The first buffer's `CMSampleBufferGetPresentationTimeStamp` also becomes `writer.startSession(atSourceTime:)`, giving exact CoreMedia timestamps rather than synthesised ones.

### Format resolution: AAC vs. WAV

**AAC:** `AVFormatIDKey: kAudioFormatMPEG4AAC`, `AVSampleRateKey: 48_000`, `AVNumberOfChannelsKey: 1`, `AVEncoderBitRateKey: 256_000`. These are final — the writer downmixes multi-channel input and resamples to 48 kHz internally. Fixed rate is intentional: AAC is a delivery format for podcast production and 48 kHz is the broadcast-standard sample rate for voice.

**WAV (LPCM):** `AVFormatIDKey: kAudioFormatLinearPCM`, `AVLinearPCMBitDepthKey: 24`, little-endian, interleaved. `AVSampleRateKey: 48_000` is written into `pendingOutputSettings` as a **placeholder**, and 48 kHz is never actually used for WAV output. (The writer doesn't need it: on macOS 26.7 it accepted LPCM settings without a sample rate. The placeholder is harmless, and the explicit rate below is what counts.)

In the first-buffer delegate path, when the pending format ID is `kAudioFormatLinearPCM`, the code replaces the placeholder with the device's actual sample rate extracted from the buffer's `CMFormatDescription`:

```swift
var resolvedSettings = outputSettings
if let formatID = outputSettings[AVFormatIDKey] as? UInt32,
   formatID == kAudioFormatLinearPCM,
   let actualRate = sidecarRateUpdate {
    resolvedSettings[AVSampleRateKey] = actualRate
}
```

The `AVAssetWriterInput` is then created with `resolvedSettings` — so a device running at 48 kHz gets a 48 kHz WAV, one at 96 kHz a 96 kHz WAV, and the writer does not resample. This matters for production: a DAW importing a native-rate file needs no sample-rate conversion at the mix stage.

### The PCM sidecar mirror

While `AVAssetWriterInput.append` streams to the M4A/WAV, `PCMSidecar.append(sampleBuffer:)` is called from the capture delegate on `writerQueue` and writes a parallel Float32 mono stream to a companion file (the main file's name plus `.pcmrec`, e.g. `DoublEnder_….m4a.pcmrec`). Normalization happens on `writerQueue`; the actual `FileHandle.write` runs on a dedicated `ioQueue` so a slow disk never blocks the writer append. Under disk pressure the sidecar can fall behind the main file, with the pending writes held in memory; nothing bounds the gap. A write that fails fires `onFirstWriteFailure` once — the main recording continues regardless. On a nearly full disk the take deletes its sidecar and records on without it (§4, "Abnormal paths"). On stop, `sidecar.close()` / `sidecar.discard()` synchronizes `ioQueue` so all samples dispatched before the delegate returned are flushed before the handle closes.

The sidecar is opened in `startRecording()` before `isRecording` is set, using a provisional sample rate from the device's `activeFormat`. Even a crash before the first buffer arrives leaves a sidecar on disk with a valid header. The provisional rate is patched later via `updateSampleRateIfNeeded` on every buffer where the rate changed (a no-op in practice unless a CoreAudio rate-change event occurred mid-session).

The DEP2 sidecar header format (20 bytes):

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | Magic: `"DEP2"` (ASCII) |
| 4 | 8 | Sample rate (Float64, little-endian bit pattern) |
| 12 | 4 | Channel count (UInt32, little-endian) |
| 16 | 4 | Payload format code (UInt32, little-endian; `1` = Float32) |

DEP1 (16-byte, `"DEP1"`) omits the format code field. The parser handles both for backward compatibility with sidecars written by builds before 1.6.33, when DEP2 arrived.

The sidecar flushes to disk via `FileHandle.synchronize()` every 512 KB of payload. At 48 kHz Float32 mono (192 KB/s) this is approximately every 2.7 seconds; at 96 kHz it's roughly every 1.4 seconds. A power loss loses at most one sync interval rather than the entire session.

### Sidecar PCM normalization (Float32, Int16, Int24, Int32)

`PCMSidecar.normalizedMonoFloatSamples(from:)` reads the CMSampleBuffer's `AudioStreamBasicDescription` to determine format and bit depth, reads each channel through the buffer's `AudioBufferList` (so a planar channel is found wherever CoreMedia put it), decodes each sample to `Float`, and mixes the channels to mono as the writer mixes the main file (below). The four sample formats:

- **Float32** (`kAudioFormatFlagIsFloat` + 32 bits): used as is.
- **Int16** (`kAudioFormatFlagIsSignedInteger` + 16 bits): divide by `32768.0`.
- **Int24** (`kAudioFormatFlagIsSignedInteger` + 24 bits): 3 bytes per sample, little-endian on macOS. Read `b0, b1, b2` and sign-extend: `raw = (b2 << 16) | (b1 << 8) | b0`; if `raw & 0x800000 != 0`, set high byte to `0xFF`. Divide by `8388608.0` (2²³). This path covers interfaces that deliver 24-bit integer PCM.
- **Int32** (`kAudioFormatFlagIsSignedInteger` + 32 bits): reinterpret as `Int32`, divide by `Float(Int32.max)`.

Any other format (`mBitsPerChannel` not 16/24/32, or `mFormatFlags` not matching float or signed integer) returns nil and the sidecar gets no data for that buffer. The main writer still records normally.

### The mono mix

The output settings ask AVAssetWriter for one channel, and it makes the main file mono itself, with CoreAudio's downmix: each source channel is weighted by its label in the source format description's channel layout, and the results are summed. Measured on macOS 15 by writing each layout through the writer with the app's settings, for an unlabelled pair on macOS 26.7 too, and for three to 32 unlabelled channels on macOS 26.7:

| Source channels | Weight in the mono mix |
|---|---|
| One channel, whatever its label | 1 |
| A pair with no layout; Left, Right; tags Stereo, StereoHeadphones, Binaural | 0.707 each (−3 dB) |
| Three or more channels with no layout | 1 each |
| LeftSurround, RightSurround (tag Quadraphonic is L R Ls Rs) | 0.5 each |
| Center, Mono, Unknown | 1 each |
| Tag MidSide | mid 1, side 0 |
| Discrete channels (tag DiscreteInOrder, or Discrete_*n* labels) | Discrete_0 1, the rest 0 |
| Unused | 0 |

Discrete channels map to the writer's outputs by number, so with one output only the channel labelled Discrete_0 is heard: a mic on another input of such a device records nothing. Unlabelled channels are the opposite: every input is recorded, at its own level, and whatever else the device puts on its other channels is added in. The Neumann MT 48 delivers 32 planar Float32 channels with no layout. Up to 2.8.0 the meter, the sidecar and the voice detector read its channel 0 alone, so a mic on its second input recorded but read as silence and a "no voice" warning, and the dashboard flagged the meter as possibly not matching the file. `PCMSidecar.writerMixGains` returns those weights for a format description and `normalizedMonoFloatSamples` applies them, so the sidecar, and a WAV recovered from it, carry the file's mix. `PCMSidecarTests` writes every layout in the table through the writer on each CI run and requires the two to peak within 0.1 dB of each other, so a change in Apple's mix fails the build. A layout not in the table falls back: a pair mixes as left and right, and more channels as before this followed the writer (interleaved channels averaged, planar input's channel 0), which can differ from the file.

The meter in the UI reads from `PCMSidecar.normalizedMonoFloatSamples` too, so it shows the level the file records. Up to 2.5.6 every multi-channel source was averaged (interleaved) or reduced to channel 0 (planar), so for an ordinary two-channel source the meter read 3 dB under the file: a mic duplicated on both channels at −0.92 dBFS showed −0.92 on the meter while clipping the WAV at full scale and taking the AAC to +2.1 dBFS. The meter now reaches full scale when the file does. See "Mono output" in §10.

---

## 4. The State Machine

### States

```
AppState (RecorderViewModel.state):
  .selectingMic       — waiting for the microphone permission request to return
  .ready              — permission granted and an input chosen; the session may
                        still be building, and RECORD stays disabled until
                        canStartRecording (engine healthy, pick usable, not rebuilding);
                        disabled in .selectingMic too
  .recording          — take in progress
  .uploading          — (GCS only) writer done, upload running
  .uploadFailed(URL)  — (GCS only) retries exhausted; file still on Desktop
  .error(String)      — fatal condition; reset() returns to .ready
```

### Normal lifecycle

"RECORD tap" and "STOP tap" below are shorthand for the single record/stop button, which is labelled **PRESS TO RECORD** when idle and **PRESS TO STOP** while recording. Both labels render at one shared size so the type never changes when the button toggles.

```
init()
  └─ .selectingMic
       └─ AVCaptureDevice.requestAccess granted
            └─ refreshDevices + start engine
                 └─ .ready
                      └─ RECORD tap
                           └─ DiskSpaceChecker.recordingBlockedReason == nil
                                └─ startRecording()
                                     └─ .recording
                                          └─ STOP tap
                                               └─ stopRecording()
                                                    ├─ .success(.some(url))
                                                    │     ├─ (Local) .ready + RecordingSavedConfirmation
                                                    │     └─ (Cloud) .uploading → performUpload()
                                                    │                     ├─ success → .ready + UploadConfirmation
                                                    │                     └─ retries exhausted → .uploadFailed(URL)
                                                    │
                                                    └─ .success(.none)   — no samples written
                                                          ├─ .error — typical: the first-buffer watchdog (§5)
                                                          │           fired and left a disconnect reason
                                                          └─ .ready — user stopped within the 5 s watchdog window
```

### Abnormal paths

**Device disconnect during recording:**
`audioEngine.onDisconnectedDuringRecording` fires on the main thread. RecorderViewModel sets `suppressIdleInputLossAlert`, stores `pendingDisconnectReason`, and calls `stopRecording`. The stop completes as normal — `finishWriting` is attempted — and the file is saved if possible. After the completion block, `switchToFallbackInputAfterLoss` rebuilds with the fallback input (§6), and `presentDisconnectAlert` then says which one that is.

If the main file writer was in an error state at disconnect time, `stopRecording` receives `.failure`; if a PCM sidecar holds audio, `recoverSidecar` re-wraps it to WAV and presents that as the saved file instead. The conversion runs off the main thread (`PCMSidecar.recoverFailedTake`, about 690 MB per hour of take), with `AppActivity`'s `.recovering` held and `isFinalizingRecording` kept true until the WAV is whole, so no take or update starts meanwhile and a quit asks about the take and waits for it (below). The sidecar stays locked throughout: when `finishWriting` fails the engine flushes it and keeps it open (`PCMSidecar.flush`), hands it over with `takeSidecarOfFailedTake`, and the recorder closes it once the conversion is over; a sidecar the engine had already closed is locked by the recorder (`InUseLock`), and one another copy of the app holds is left to that copy. Until 2026-11-18 the conversion ran on the main thread, freezing the app for the length of the copy, logout included, and after the engine had closed the sidecar, so another copy scanning the Desktop at that moment could take it for a crash and recover it too. In the Cloud build with upload on, the recovered WAV becomes the take and is uploaded like one that finalized (`.uploading`, `performUpload`), and the upload's confirmation is the one the user sees; up to 2.5.6 it was saved but never uploaded, and no dialog appeared unless a disk note forced one. What the user is told otherwise is decided by `RecorderViewModel.stopFailureMessage`. A sidecar that holds audio but could not be re-wrapped gets "your audio is safe", with a relaunch to recover it. When the writer was torn down before any sample reached it (`canAdd` or `startWriting` failed on the first buffer), the engine has already dropped it and the stop comes back as `.noActiveRecording`, with a sidecar holding only its header: the user is told no audio was captured, in the same words as the no-samples stop above. Anything else reports the error. Up to 2.5.6 the check was only that a sidecar existed, so the torn-down case said the audio was safe, and the next launch deleted the empty sidecar without a word.

**Session interruption (another app takes the mic):**
`AVCaptureSessionWasInterrupted` fires. No buffers arrive during an interruption, so the data-flow watchdog is cancelled and the interruption watchdog arms for 5 seconds in its place. Meanwhile `sessionInterrupted = true` is published, and the UI shows "Input interrupted — reconnecting…" without stopping the clock. If the session recovers (either `AVCaptureSessionInterruptionEnded` or a successful sample buffer arriving), the watchdog is cancelled and the take continues. When `AVCaptureSessionInterruptionEnded` arrives, the session is restarted if it stopped. If it is running again, a fresh 3-second data-flow deadline is armed, so a session that restarts but delivers nothing fails the take like any other stall; if it did not restart, the take fails at once. If 5 seconds pass without recovery, the watchdog fires `handleRecordingCaptureFailure` and the take is stopped and saved. Up to 2.5.6 the data-flow watchdog stayed armed through an interruption and failed the take 3 seconds after the last buffer, so the 5-second allowance never applied.

**Data-flow stall (driver silently stops delivering):**
The data-flow watchdog fires after 3 seconds with no successful `append`. This catches USB hub starvation, driver firmware hangs, and Bluetooth profile transitions that don't generate an `AVCaptureSessionWasInterrupted` notification. The path is identical to the interruption watchdog: `handleRecordingCaptureFailure` → `dispatchDisconnectIfNeeded` → `onDisconnectedDuringRecording` → VM stop.

**No first buffer after record start:**
The first-buffer watchdog fires 5 seconds after record start if not a single buffer has been appended (see §5, Watchdog 4). The route is identical to the other watchdogs — `handleRecordingCaptureFailure` → `dispatchDisconnectIfNeeded` → `onDisconnectedDuringRecording` → VM stop — but because nothing was written, the stop completes as `.success(.none)` and the VM surfaces `.error` with "The microphone delivered no audio. No audio was captured — try again with another input." This is the *typical* way a no-samples take ends; a silent `.ready` exit happens only when the user taps STOP inside the 5-second window.

**1-second input health poll:**
`checkRecordingInputHealth()` is called from `inputWatchTimer` every second. It checks `device.isConnected` and the device's presence in `availableInputDevices`. This is a belt-and-suspenders catch for USB unplugs that CoreAudio's listener reports slowly. It uses `disconnectStopPending` to prevent double-firing with the listener path.

**Sustained backpressure (writer can't keep up):**
If `AVAssetWriterInput.isReadyForMoreMediaData` returns false for 3 consecutive buffers (tens of milliseconds of dropped audio, depending on the device's buffer size), `tearDownWriterLocked` is called. If the writer has already received at least one sample (`didAppendAtLeastOneSample = true`), writer refs are left intact for `stopRecording` to finalize rather than cancelling. The VM then gets the same `onDisconnectedDuringRecording` path, but the `finishWriting` call in `stopRecording` may still succeed and produce a partial-but-valid file. A writer that fails while a stop, a discard or an abandon is already under way (it cleared `isRecording` after the buffer passed the check at the top of `captureOutput`) is not touched at all: that call takes the writer as it is once writerQueue drains (`WriterTearDown.leaveToStopUnderWay`). Until 2026-12-16 it was cancelled there, which deletes the file, and a take written in fragments (§3), with no sidecar to fall back on, was lost.

**Disk full during recording:**
`diskWatchTimer` fires every 5 seconds. First, for a take that has a sidecar (WAV; AAC is written in fragments, §3), below 1 GB free (`DiskSpaceChecker.crashBackupDropFreeBytes`), the take gives up its crash backup: `AudioEngine.dropCrashBackup` takes the sidecar from the writer on `writerQueue`, so no delegate call still holds it, and `discard`s it off that queue, and the take records on. The sidecar is uncompressed 32-bit float, about 690 MB an hour at 48 kHz, six times an AAC take's own file (about 115 MB an hour), so an AAC take, while it had one, gained most: 1 GB that held about an hour before the stop held about eight. Since 2.11.11 AAC has no sidecar to drop, and the rule is WAV's: at 48 kHz its own file is about 520 MB an hour, so the same space lasts a little over twice as long. The cost is the safety net: from then on a crash, or a file that can't be finished, loses the take. Nothing is shown to the guest. The "Crash backup unavailable" line stays off when a write the deletion cut short fails (`crashBackupDropped`), the Service Monitor logs `CRASH BACKUP // deleted to make room`, and the heartbeat's `crashBackup` reads `dropped`. That check skips the stop check on its tick, so the space it frees is counted 5 seconds later rather than taken for a full disk. Up to 2.11.8 the backup ran to the end, and a take on a disk with 1 GB free stopped after about an hour of AAC.

Then the watch calls `DiskSpaceChecker.recordingBlockedReason`. If it returns a reason, the view model keeps it in `diskStopReason` and calls `stopRecording()` immediately. Because the writer is still active (not in an error state), `finishWriting` usually succeeds and the file is saved. The saved confirmation then carries one more line, "Recording stopped early." followed by the DiskSpaceChecker message, so the user learns why when the take is confirmed, in the same dialog. In the Cloud build with upload on, the take goes to `.uploading` and the line rides on the upload's confirmation instead, whether the upload succeeds or fails, and only once: a later retry doesn't repeat it. In local-only mode it behaves as Local. If the stop saves nothing, the disk message is the error; if the writer could not finish, the message leads the error, or rides on the confirmation of a take recovered from the sidecar. The reason is kept apart from `pendingDisconnectReason`, which would add the microphone advice and the disconnect alert. Up to 2.5.6 nothing mentioned the disk: the take was saved with the ordinary confirmation, and the message appeared only when the next RECORD was refused.

**Duplicate stop calls (race between disconnect, disk watcher, and user STOP):**
`RecorderViewModel.isFinalizingRecording` is set true at the top of `stopRecording` and cleared when the engine's completion fires (success or real failure). A second `stopRecording` call that arrives while `isFinalizingRecording` is already true — and gets back `RecordingError.noActiveRecording` from AudioEngine (because the writer refs were cleared by the first call) — is silently swallowed as a no-op, and its completion waits for the first call's (`stopFollowers`): the quit's Stop & Save during a stop or a recovery under way quits once the file is closed or recovered. Until 2026-11-18 it ran at once, so that quit could end the app halfway through the conversion. A real `.noActiveRecording` (no finalize in flight) still surfaces as an error.

**Crash/force-quit:**
`applicationWillTerminate` never fires. The PCM sidecar is left open on disk. At next launch, the crash-recovery scan finds it and presents the recovery dialog. See §7.

**Reset after error:**
`viewModel.reset()` is called from `FaceplateErrorView`'s "TRY AGAIN" button. It cancels all timers, abandons stale engine state (via `audioEngine.abandonStaleRecordingState()` if `isRecordingActive`), clears `lastError`, sets state to `.ready`, and calls `audioEngine.start()` to rebuild the capture session on the input last picked (see `setDevice` flow). The sidecar is closed but not deleted by `abandonStaleRecordingState` — it stays on disk for the next launch recovery scan.

---

## 5. Robustness Architecture

The design philosophy is closer to a hardware field recorder than a consumer screen recorder. A hardware Zoom H6 does not stop recording because the headphone was unplugged; it writes continuously to SD card and keeps going. DoublEnder applies the same principle: no recording is lost to a recoverable failure, and no failure is silent.

### The four watchdogs

#### Watchdog 1: Interruption watchdog (5 seconds)

**What it covers:** `AVCaptureSessionWasInterrupted` indicates the session has lost the input to something else — another app or the system taking the audio hardware. It is treated as recoverable: a brief interruption ends and the session resumes.

**Mechanism:** On `captureSessionWasInterrupted` during a take, cancel the data-flow watchdog (no buffers flow during an interruption, so it would otherwise fire 3 seconds after the last one) and arm a `DispatchWorkItem` for 5 seconds. If the session recovers — either via `captureSessionInterruptionEnded` or a successful sample buffer arriving (whichever is first) — cancel the watchdog. If 5 seconds pass without recovery, the take is treated as a hard failure.

**Cancellation points:** `captureSessionInterruptionEnded`, `markDataFlowing` (first successful buffer after interruption), all recording-stop and cancel paths. Its firing is guarded by `disconnectStopPending`, so it stands down if another path is already stopping the take.

**UI surface:** While the watchdog is running, `sessionInterrupted = true` is published. RecorderViewModel exposes this as `recordingWarning = "Input interrupted — reconnecting…"`, shown as a yellow badge in the viewport. The clock keeps running.

#### Watchdog 2: Data-flow watchdog (3 seconds, re-armed per buffer)

**What it covers:** "Session running but driver stopped delivering." This is distinct from an interruption — `AVCaptureSessionWasInterrupted` does not fire. Causes include USB hub power starvation (the device reports as connected but stops sending), driver firmware hangs, and certain Bluetooth profile transitions where the hardware silently switches to SCO mode without signalling the session.

**Mechanism:** `armDataFlowWatchdog` cancels the existing watchdog and creates a new `DispatchWorkItem` for 3 seconds. It runs on every call to `markDataFlowing` (which is called from the delegate whenever `input.append` returns true), and when an interruption ends with the session running again, so a restart that delivers nothing fails the take instead of recording silence. If 3 seconds pass without a successful append, the watchdog fires `handleRecordingCaptureFailure`. Because the watchdog is cancelled and re-armed on every successful buffer, it only fires when the data truly stops. An interruption cancels it when it begins, leaving the interruption watchdog's 5 seconds to govern until the session recovers.

**Interaction with interruption watchdog:** If both fire in close proximity (a device disconnect that coincides with an interruption notification), `disconnectStopPending` and `didDispatchDisconnect` latches prevent duplicate teardowns. See "The disconnect latch chain" below.

#### Watchdog 3: Input-health poll (1 second, RecorderViewModel)

**What it covers:** CoreAudio's device-list listener can lag behind a physical USB unplug. The poll reads the bound device's `AVCaptureDevice.isConnected` directly rather than waiting for the list to change.

**Mechanism:** `inputWatchTimer` fires every second. `AudioEngine.checkRecordingInputHealth()` reads `currentInput?.device.isConnected` and checks whether the device UID still appears in `availableInputDevices`. Either failure triggers `triggerRecordingInputDisconnect`, which sets `disconnectStopPending` and routes through `handleRecordingCaptureFailure`.

#### Watchdog 4: First-buffer watchdog (5 seconds, armed at record start)

**What it covers:** A device that enumerates, reports connected, and starts a session — but never delivers a single buffer (wedged driver, USB hub power starvation already present at record start). The data-flow watchdog cannot catch this: it is armed only from `markDataFlowing`, i.e. only after at least one successful append. Before this watchdog existed (added in 1.8.1), such a take "recorded" silence indefinitely with no failure surface.

**Mechanism:** Armed once in `startRecording` with a 5-second deadline (`firstBufferTimeoutSeconds`). If it fires with no sample appended, it sets `disconnectStopPending` and routes through `handleRecordingCaptureFailure` with reason "The microphone delivered no audio" — the same latch chain as the other watchdogs. Five seconds matches the interruption watchdog's hard-failure patience: the capture session is already running and feeding the level meter before RECORD is even tappable, so a healthy first buffer lands ~10–20 ms after `isRecording` flips; the slowest observed cold-USB bring-up is over 1 s but well under 5.

**Cancellation points:** the first successful append in `markDataFlowing`, and every recording-stop / cancel / teardown path (`stopRecording`, `cancelRecording`, `abandonStaleRecordingState`, `clearStaleRecordingSessionIfNeeded`, both `tearDownWriterLocked` branches).

**Deliberately NOT cancelled on `captureSessionInterruptionEnded`:** a take whose first buffer never arrived keeps this deadline whatever an interruption did — and a genuinely healthy restart cancels it via `markDataFlowing` within milliseconds anyway. Do not "fix" this by adding that cancellation point.

That guard covers only a take whose first buffer never arrived, since the first append cancels this watchdog. A restart later in the take is guarded by the data-flow watchdog, which `captureSessionInterruptionEnded` arms afresh once the session is running again. Up to 2.5.6 it only cancelled the data-flow watchdog, so a mid-take interruption that ended with the session running but silent was left with no watchdog at all; the 1-second input-health poll checks only that the device is connected.

### The no-voice watch

The watchdogs above catch audio that stops arriving. None of them can see audio that arrives and has nobody on it: a dock's empty jack, a mic muted at its interface, a cable that came out at the mic end. Buffers flow, the file grows, the take saves and uploads, and the producer finds an hour of noise. This happened on 2026-10-30, a 1h 6m take through a CalDigit dock's audio port, with every diagnostic reading healthy. The meter can't show it either: its floor is −36 dB, so an empty input and a muted one both leave it dark, and a guest who isn't watching it has no reason to notice.

`VoiceDetector` (`Utilities/VoiceDetector.swift`) listens to the same mono mix the meter reads, on `writerQueue`, only during a take. It tells a voice from noise by how it moves: noise holds a steady level however loud the gain has made it, and a voice starts and stops well above whatever is underneath it. Each 50 ms frame's RMS level goes into a 5-second window. The floor is the level a tenth of those frames are under. A frame is active when it is at least 10 dB above the floor and above −55 dBFS, and a voice is two or more bursts of at least 150 ms of active frames. Hiss, hum, a step in the noise, a click or a keystroke don't qualify, at any level. It keeps no audio and judges nothing about what was said, and a television in the room counts as a voice.

**When it warns:** 2 minutes into a take that hasn't had a voice, or 10 minutes after the last voice in one that has. The second is long because a host who is only listening goes quiet for a long time: on a 75-minute three-way show, the hosts' own tracks ran up to 305 s without a word, past 60 s 15 times on one track. The warning is a pop-up (`NoVoiceAlert`), and on the Cloud build a badge on the dashboard (§8). A guest recording a call has the call in front and the app behind it, so a line on the faceplate or a banner they may have turned off would go unseen, and the pop-up floats above every app, on every Space and over a full-screen call. It takes nothing from the call: it is a non-activating panel that isn't modal, so the app stays in the background and the keyboard stays where it is, and it has no sound, since the mic would record one. OPEN DOUBLENDER brings the faceplate forward, where the input picker and STOP are. It goes away when a voice comes back or the take ends, and a later stretch without a voice shows it again. The 10-minute case is also what a forgotten recording looks like once the show has ended, so the pop-up says to stop if finished, and the dashboard's badge sits beside its Stop button.

**When a take ends:** a take that ran long enough to be warned about and never had a voice gets a line on its confirmation, and the file is saved and uploaded regardless. The detector never affects the recording: a guest may be recording something it can't recognize.

### The drop threshold (3 drops → take failure)

`AVAssetWriterInput.isReadyForMoreMediaData` returning false is a backpressure signal — the writer's internal ring buffer is momentarily full. A single false is normal on startup or during a brief encoder stall. Three consecutive false values (≈30 ms at a 48 kHz, 10 ms buffer) means sustained loss — audio is being dropped, the take is already compromised, and failing sooner triggers sidecar recovery before more audio is lost.

On the first drop, `droppedFrameWarning = true` is published. RecorderViewModel surfaces this as "Dropped frames — check disk" — a non-fatal warning. After three drops, `tearDownWriterLocked` is called. If samples were already appended, the writer refs are left intact for `stopRecording` to finalize the partial take.

A separate counter (`consecutiveWriteErrors`) tracks failed `input.append()` calls, with the same threshold of 3. Both counters reset to zero on any successful append.

### The disconnect latch chain

Three separate latches prevent duplicate teardowns when several failure paths converge:

1. **`disconnectStopPending` (AudioEngine):** Every failure path checks that it is clear, sets it, and then calls `handleRecordingCaptureFailure`, which proceeds only when it is set: `triggerRecordingInputDisconnect` (device list and health poll), all three watchdogs, `captureSessionRuntimeError`, and an interruption that ends with the session still down. `tearDownWriterLocked` sets it too and dispatches directly. The first path to set it wins; the others find it set and stand down for the rest of the take. It is cleared by every stop path and at the next `startRecording`.

2. **`didDispatchDisconnect` (AudioEngine):** Set in `dispatchDisconnectIfNeeded`. Because multiple paths can all arrive at `handleRecordingCaptureFailure → dispatchDisconnectIfNeeded` (interruption watchdog, data-flow watchdog, runtime error, health poll), this latch guarantees `onDisconnectedDuringRecording` fires exactly once per take. Reset in `startRecording` for the next take.

3. **`isFinalizingRecording` (RecorderViewModel):** Set at the top of `stopRecording`, cleared in the engine completion block. When AudioEngine has already cleared its writer refs (first caller won), a second `stopRecording` arriving in the same window gets `RecordingError.noActiveRecording` back. With `isFinalizingRecording = true`, the VM swallows this as a no-op instead of surfacing a spurious "failed to finalize" error.

### The PCM sidecar as crash safety net

**AAC is written in fragments instead** (`CrashBackup.kind`, `TakeInProgress`): in DoublEnder Cloud from 2.11.9cr, and in the public DoublEnder from 2.11.11. The sidecar, about 690 MB an hour, was most of what an AAC take wrote, since the take's own file is about 115 MB an hour; in Cloud, where a take is deleted from the Desktop once it has uploaded (§8), it was nearly all of it. So the writer adds a fragment to the .m4a every 2 seconds (`AVAssetWriter.movieFragmentInterval`, `CrashBackup.fragmentInterval`), and a take cut off by a crash or a power cut reads up to its last fragment, at most 2 seconds short, with no second copy of the audio. Measured on macOS 27: a fragmented take killed at 24 seconds read as 23.96 s in AVFoundation and in WaxOn's FFmpeg, with no warnings, where a plain .m4a killed the same way could not be opened at all; finishing a 3-hour take took 0.02 s either way, and the fragmented file was about 1% larger.

A fragmented file opens like a finished one, so the take carries a marker: an empty hidden file beside it, `.NAME.m4a.recording` in DoublEnder Cloud and `.NAME.m4a.recording-local` in the public DoublEnder, created locked when the take starts, with the sidecar's lock (flock, O_EXLOCK, O_CLOEXEC), and deleted when the take ends in any planned way: saved, discarded, or nothing captured. A crash leaves it, unlocked. If `finishWriting` fails, the engine reads the file instead of reporting a failure: if its fragments hold audio it is the take, saved (and in Cloud uploaded) as usual, and the Service Monitor logs `WRITER // could not finish (…); kept the N s its fragments hold`. A file with nothing readable keeps its marker for the next launch. `abandonStaleRecordingState` does not call `cancelWriting` on such a take, which would delete the file; it leaves the marker for the next launch instead. A take whose marker could not be made still reads after a crash, but nothing would find it, so the faceplate shows "No crash recovery", as for a sidecar that failed to open. WAV keeps the sidecar, in both apps. Up to 2.11.8 every take wrote one, and the public DoublEnder's AAC takes did until 2.11.11.

The sidecar parallel-writes the entire session as uncompressed Float32 mono PCM. Because it's a flat append-only file with a self-describing header, even an abruptly truncated sidecar (power loss mid-session) re-wraps into a valid WAV at recovery time — there is no moov atom, no container integrity requirement. The recovered WAV plays from the first sample.

On a normal successful stop, `sidecar.discard()` deletes the `.pcmrec` file — it's redundant once the main file is closed. When `finishWriting` fails, `sidecar.flush()` puts it all on disk and keeps it open, and locked, for the recovery that follows ("Abnormal paths", above), which closes it; when the engine tears the writer down, `sidecar.close()` keeps the file for recovery; a crash or a kill simply leaves it where it is. The critical invariant: the sidecar file exists on disk if and only if the main recording is unrecoverable.

**Sidecar write failure (mid-take):** If any `FileHandle.write` fails (disk full, filesystem error), `onFirstWriteFailure` fires once and sets `audioEngine.sidecarFailedDuringRecording = true`. The main recording continues — the sidecar is the backup, not the primary. The VM surfaces "Crash backup unavailable" as a non-fatal warning. Subsequent write failures are silent (latch prevents re-notification).

### Quit protection flow

`applicationShouldTerminate` asks `AppActivity.quitQuestion`, which the updater reads too (§8), and returns `.terminateLater` when a take is in progress. `presentRecordingInProgressAlert` shows a dark-themed modal (dark aqua appearance) with three choices:

- **Stop & Save:** Calls `vm.stopRecording { NSApp.reply(toApplicationShouldTerminate: true) }`. The app stays alive until `finishWriting` completes, then terminates normally.
- **Quit Without Saving:** Calls `vm.abortRecording { NSApp.reply(toApplicationShouldTerminate: true) }`. `AudioEngine.cancelRecording` calls `writer.cancelWriting()` (which deletes the partial output file) and `sidecar.discard()`.
- **Cancel:** Calls `NSApp.reply(toApplicationShouldTerminate: false)`. The recording, which never paused, continues.

The take can end while the question is up: the producer stops it from the dashboard, the microphone is unplugged, the disk fills, or a stop already under way closes the file. The answer is then about a take that no longer exists, so `QuitDuringTake.action` checks `AppActivity.quitQuestion` again once the dialog closes. With no take in progress, neither Stop & Save nor Quit Without Saving is carried out, and the quit is decided afresh from what the app is doing now, which gives an upload under way its own question. Before this, Stop & Save ran a second stop that found nothing, put "No audio was captured" on the faceplate and quit over the upload, and in Cloud Quit Without Saving deleted the file that had just been saved.

**Uploading (Cloud):** `applicationShouldTerminate` also returns `.terminateLater` when `isCurrentlyUploading` is true and the guest asked for the quit — recording and uploading are mutually exclusive states, so at most one intercept presents (`QuitDuringTake.decision`). A logout, restart or shutdown during an upload is not asked about: it quits at once, and the take, whose pending record and session were saved before the upload began, is offered at the next launch and resumes from the committed offset. Until 2026-11-15 a logout during an upload asked "Upload in progress", and Return (Keep Uploading) called the logout off. `presentUploadInProgressAlert` offers exactly two choices:

- **Keep Uploading** (default — pressing Return keeps the upload alive): replies `false`; the upload continues.
- **Quit Anyway:** termination proceeds immediately.

There is deliberately **no** "wait for the upload to finish" option, so a stalled upload can never hang quit. The recording is already safe on the Desktop, and the pending-upload record was persisted before initiation — quitting only defers the upload to the next-launch prompt, which resumes from the committed offset (§8).

**Stop & Save in Cloud** does not quit while the take uploads. The upload starts the moment the file is closed, and the app used to quit right then, so the take waited on the Desktop for the next launch, which might be days, while the producer waited for it. Now, with upload on, the question says that Stop & Save keeps the app open to upload, and when the file is closed and the upload has started, the quit is cancelled (`QuitDuringTake.quitsAfterStop`) and the recorder comes to the front showing the upload. When the upload succeeds, its confirmation says the app quits when OK is clicked, and it does (`RecorderViewModel.quitWhenUploaded`); a failed upload calls the quit off and leaves the card with RETRY UPLOAD. Quitting again during the upload asks "Upload in progress", as above, whose Quit Anyway quits at once with the take kept, so nothing can hold a quit for ever. With upload off, or nothing captured, it quits as before. A logout, restart or shutdown (`kAEQuitReason` on the quit event) is not held up: it quits once the file is closed, and the take, recorded as pending before the upload started (§8, "The pending record"), is offered at the next launch.

### Disk space fail-closed

At record start: if `DiskSpaceChecker.recordingBlockedReason` returns a non-nil reason, the state is set to `.error(reason)` and recording does not start. Thresholds: 50 MB for AAC, 200 MB for WAV. If `volumeAvailableCapacityForImportantUsage` cannot be queried (unusual filesystem, permission error), the function returns a blocking message — it does not allow recording. Fail-closed means a recording cannot start on a volume the app can't measure.

During recording, the 5-second disk watch calls the same function. If it returns non-nil, `stopRecording()` is called immediately — the writer is still healthy at this point, so `finishWriting` usually succeeds and the file is saved — and the take's confirmation says the disk stopped it, with the same message (§4).

### The Service Monitor

A hidden diagnostics console, in both builds, for when a take goes wrong and the useful facts would otherwise be only in the unified log. **About DoublEnder** in the app menu opens the app's own About window (`AboutView`, which replaces the stock panel through `CommandGroup(replacing: .appInfo)`). ⌥-clicking its icon, or clicking it three times within 0.6 s, opens or closes the panel `DE-DIAG // SERVICE MONITOR` (`ServiceMonitorPanel`, `ServiceMonitorView`).

**What it records.** `DiagnosticLogger.shared` collects lines from the moment the engine is created (`ENGINE INIT`), whether or not the panel is ever opened:

- `AudioEngine`:
  - the capture session's handshake on each rebuild: device, native sample rate, channels, the device's IO buffer size (`kAudioDevicePropertyBufferFrameSize`) in frames and milliseconds, and whether the session is running;
  - an input at 16 kHz or below (a Bluetooth headset's call profile, usually);
  - the inputs present at launch, and each one that arrives or goes after;
  - an input selected, or refused for having no input streams;
  - a session interruption, and its end;
  - a capture fault (`dispatchDisconnectIfNeeded`), in words (`CaptureFailure.serviceDescription`: "no audio arrived for 3 s") with its kind in brackets;
  - the writer opening on its first buffer, with that buffer's format;
  - the take's first dropped buffer, at once (every one is counted in the `LEVEL` lines).
- While recording, one **`LEVEL` line** every 5 seconds, on the disk-watch tick and once more as the take stops (`RecorderViewModel.logInterval`). On the writer queue the engine adds each buffer to a `TelemetryWindow` under its own lock (`recordTelemetry`): its frames and its length in seconds, from the buffer's own sample rate, one `vDSP_svesq` pass beside the meter's peak, and every buffer the writer drops or refuses. On the main thread the view model takes the window whole (`drainTelemetry`), measures how long the interval really was, and writes one line:

  ```
  LEVEL pk -12.3 · avg -30.1 dBFS · OK · audio 5.0 s / 5.0 s · file 412.3 MB · free 393 GB (~30 h)
  ```

  - **The level**, the samples' peak and the interval's RMS, with a verdict: **CLIP** at -0.1 dBFS, **HOT** within 3 dB of full scale, **QUIET** below -40 dBFS (nobody speaking on this side, which is normal on a double-ender), **OK** otherwise. Nothing but zeros reads **SILENT**, the sign of a denied microphone or a muted interface; a format the mix cannot read reads **UNREADABLE**; no buffer at all reads **NO AUDIO**. Until 2026-11-19 the peak was the meter's, which reads no lower than -36 dB, and the RMS was the last buffer's, through `LevelMeter.dbFS`, which turns zero into that floor, so a dead input read "peak -36.0 · rms -36.0", louder than a quiet working one.
  - **Audio against time**: the seconds of audio the input delivered, against the seconds that passed. More than half a second short is **INPUT DROPPING**, an input losing audio that the file never shows; the watchdogs act only on a full stall. The window being taken from the main thread is what lets an interval in which no buffer came still have a line.
  - **Buffers the writer dropped or refused**, every one, where until 2026-11-20 only the first dropped buffer of a take was logged.
  - **The file and the disk**: the file so far, the volume's free space, and how long that lasts at the take's average write rate before the disk watch stops it (`DiskReading`, to `DiskSpaceChecker.minimumFreeBytes`).

  The line is a warning when anything in it is wrong: CLIP, SILENT, NO AUDIO, a shortfall, or a dropped or refused buffer. Until 2026-11-20 this was two lines, a `TLM` line from the writer queue (buffers and frames, peak and RMS) and a `DISK` line (file, free space in MB, whether data was flowing), so the buffer held half as much of a take.
- `RecorderViewModel`:
  - the take's states: armed, recording, flushing, saved, nothing captured, fault, aborted, and, when the writer fails, recovering from the sidecar and how that ended;
  - when a take ends, its **summary** (`TakeTally.summary`), a warning unless all went well, logged as the take's result comes back and before any confirmation, which is modal and would otherwise add the time the guest took to click OK to its offset:

    ```
    TAKE // 00:42:10 · 1.93 GB · SAVED, stopped in the app · peak -1.2 dBFS · 0 dropped · 0 short · 0 silent · 3 CLIPPED · 0 interruptions · voice heard
    ```

    how long and how big, how it ended (`SessionDiagnostics.TakeEnd`) and why (`takeCause`, a capture failure in words), the take's peak, and the count of dropped buffers, short, silent and clipped intervals, interruptions, and whether a voice was heard. `TakeTally` adds up each `LEVEL` interval;
  - Cloud: each upload's start, each failed attempt (with the same sanitized summary as the system log, and the retry or the wait for the connection that follows), its end, and LATER.

**How it records.** `log` is safe from any queue and never waits on the main thread. It takes a lock, appends the line with its time, and schedules at most one `DispatchQueue.main.async` per batch. The batch is stamped (`HH:mm:ss.SSS`) and published on the main thread. Between the take's start and its summary (`beginTake`, `endTake`), each line also carries how far into the take it was logged, taken as it is logged: the console's time column shows that (`+00:12:35.120`, the question support asks being "how far in did it drop?"), and the time of day outside a take, and `dump` keeps both. So a blocked UI cannot stall the writer queue. A modal that keeps the main queue waiting ("Modals and the main queue", §8) holds lines back, and they arrive when it closes, still carrying the time they were logged.

**What it keeps.** The buffer holds the last 500 lines (`DiagnosticLogger.capacity`), in memory only: nothing is written to disk, nothing leaves the Mac unless the guest sends it (`dump`, or on Cloud the producer's request, §8), and it is gone when the app quits. A take adds about one line every 5 seconds (`LEVEL`), so the buffer holds roughly the last 40 minutes of one. So the facts support needs most are also **pinned** (`DiagnosticLogger.Pin`): the latest line of each kind is kept outside the ring, shown above the scrollback under a rule, and put first in `dump`. The kinds are:

- the input's handshake, or its failure;
- a low-quality input, removed when the next handshake is not one;
- the writer opening on the take's first buffer, removed when the next take is armed, so a take is never shown beside the last one's writer;
- the take's start, with its file and format, once the engine has started it; or, when it could not start, that failure. Until 2026-11-19 the take was pinned as armed before the engine tried, so a take that never started stayed pinned as one;
- the last take's summary, removed when the next take is armed.

Each is also in the scrollback as usual. Until 2026-11-18 nothing was pinned, so on a take longer than about 20 minutes the handshake and the take's start had scrolled out by the time it ended.

**The live status block**, above the pinned lines under its own rule, is read twice a second while the panel shows (`RecorderViewModel.serviceLiveLines`) and never logged: the state (`● REC` and the elapsed time during a take), the input with its rate and channels; the meter as a bar of 24 cells, and during a take whether a voice has been heard; and the file, its write rate, the free space and how long it lasts, and the take's dropped buffers so far. A low rate, a missing voice past its warning, a dropped buffer or a file not being written is shown as a warning.

The lines name files and folders, and a take's name carries the guest's name. They leave the app only through `dump`, which copies them to the clipboard for the guest to send, and on Cloud when the guest agrees to the producer's request for the log (§8).

**The system log in `dump`.** `dump` also copies the app's own entries in the unified log since this launch, the latest 2,000 (`DiagnosticLogger.systemLogLines`, an `OSLogStore` of the current process, filtered to the app's subsystem): everything its `Logger`s wrote, which the ring never saw. Values the code marks private stay `<private>`, as the upload code marks every path and name. Reading the process's own log needs no entitlement, but takes a second or so, so it runs off the main thread and the panel says when it is done. The app logs only what goes wrong, so a calm session has nothing there, and the section says so. Debug and info entries can be missing, since the system keeps those in memory only.

**The panel** is a utility `NSPanel`, not a dialog. It does not go through `ModalGate` or count in `AppActivity`, so it holds off no USB offer, update or upload, and it stays up when the app is in the background. Its sounds (a click as it opens and closes, and `degauss`) play through the Mac's output, so during a take they stay silent (`ServiceSound`): a guest on speakers would record them. The scrollback follows new lines while it is at the bottom; scrolling up holds it, and the header says so, so a take's line every few seconds does not pull the view away from what is being read. Scrolling back down, End, or any command follows again. It opens centred under the About window, or above it when there is no room below, and always inside the screen's visible frame (`ServiceMonitorPanel.topLeft`). Closing it with its close button or ⌘W logs `SERVICE MODE // OFF`, as toggling it off does. It opens at 760 × 500 and resizes. Its text is 13 pt to start; ⌘+ and ⌘− step it from 11 to 18 pt, ⌘0 puts it back, and the size is kept in the app's defaults (`serviceMonitorTextSize`, through `UserDefaults.app`, so a test run never touches it). Until 2026-11-20 the text was fixed at 11 pt, so a larger window only held more lines. A command line takes at most 120 characters, typed or pasted. A command's answer that reports a problem is shown as a warning. It takes these commands:

| Command | Does |
|---|---|
| `help` | Lists the commands, and how to read a `LEVEL` line and the time column |
| `status` | In sections (`serviceStatusLines`). **Input**: the device, its connection and maker, sample rate (16 kHz or below flagged), channels, format and layout, a meter that may differ from the file's level, a closed lid under the built-in mic, and the meter's level. **Recorder**: the state in words and the elapsed time, the session, the output format, the active file, its size and write rate; during a take whether data is reaching the file, whether a voice has been heard, and the take's tally so far; and any recording warning. **Disk**: free space, and how long it lasts at the take's rate. The state names are `AppState.serviceName` ("SELECTING MIC"); `diagnosticName` is the heartbeat's and stays as the dashboard reads it |
| `inputs` | Every input present (`AudioEngine.serviceInputLines`): its connection, nominal sample rate and input channels, which is the Mac's default and which is in use, a rate of 16 kHz or below, and a built-in mic under a closed lid |
| `sys` | The app's version, build and architecture, and how long it has been open; macOS; the Mac's model, chip and memory (`SessionDiagnostics.SystemInfo`); the Mac's uptime; power (AC, or battery with its charge and time left, 20% or less a warning); thermal state (serious or critical a warning); Low Power Mode; the lid; microphone access |
| `text N` | Sets the text size, 11 to 18 pt; `text` alone puts it back to 13 |
| `paths` | The output folder, the app's Application Support folder (update state, the version kept for going back), the app bundle and the temporary folder. `paths open` reveals the active file in Finder, or opens the output folder, and says which, or that it could not |
| `dump` | Copies the pinned lines, the buffer and the system log since launch to the clipboard, under two lines naming the app, its version and build, macOS, the Mac's model, chip and memory, and when it was copied (`ServiceConsole.dumpHeader`), so a pasted log says where it came from |
| `clear` (`cls`) | Empties the buffer, with any line logged but not yet shown, so its own `> clear` is gone too; the pinned lines stay |
| `degauss` | A shake and a flash; it does nothing else |

---

## 6. Device Management and Hot-Plug

### Device enumeration

`AudioEngine.refreshDevices()` calls `AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)`. It filters the result to remove `CADefaultDeviceAggregate-*` entries. These are macOS-internal aggregate devices CoreAudio auto-creates around the current system default for AUHAL compatibility; they mean nothing to the user and picking one is effectively a no-op (it re-points at whatever the real default is).

Hardware vs. virtual classification uses CoreAudio `kAudioDevicePropertyTransportType`. Devices with transport `kAudioDeviceTransportTypeAggregate` or `kAudioDeviceTransportTypeVirtual` are classified as `.virtual`; everything else, including a device whose transport CoreAudio can't report, is classified as `.microphone`, so real hardware is never hidden. The `hardwareInputDevices()` filter exposes only the `.microphone` class to the picker, so BlackHole, Loopback, and similar virtual routing devices never appear in the UI.

### Refresh triggers

`refreshDevices()` has three engine-side triggers:
1. **CoreAudio listener** (`kAudioHardwarePropertyDevices`, dispatched to main): fires the moment any device is added or removed from the system device list.
2. **`NSApplication.didBecomeActiveNotification`**: devices plugged while DoublEnder was backgrounded are picked up when the app comes front.
3. **`NSWorkspace.didWakeNotification`**: catches devices that reconnected during sleep.

The two notification triggers share `handleRefreshTrigger`, which skips the refresh while a take is in progress — a device change mid-recording is the disconnect machinery's concern (§5), not the picker's. RecorderViewModel additionally calls `refreshDevices()` directly at permission grant and in `switchToFallbackInputAfterLoss`. The listener and the notifications overlap on purpose, as belt-and-suspenders.

### Hot-plug offer

On each `refreshDevices`, new UIDs (UIDs present now but absent in `knownInputDeviceUIDs`) that are USB devices trigger `onNewUSBDeviceDetected`, during a take as well: the recorder keeps the offer until the take is over. Up to 2.8.4 the engine stayed quiet during a take, and since the UID was then known, that input was never offered at all. The offer is an app-modal `NSAlert` that names both inputs (`SwitchOfferWords`): "Switch to C920 HD Pro Webcam?", saying which input the recorder is on and to switch if the offered one is the guest's microphone or it is connected through it, with **Switch to C920 HD Pro Webcam** and **Keep AirPods Pro** (Escape). Until 2026-11-19 it said "USB audio input detected", with **Switch** and **Keep Current**, and never said what "current" was: a tester on a Bluetooth headset took it for the headset their Mac was using, kept the built-in mic every launch then started on, and recorded silence behind a closed lid. Before that it said "USB mic detected", which oversold what a USB input is: an interface, a headset adapter or a dock's port with nothing in it. The names are shown only on the guest's Mac; the session heartbeat still sends none. `knownInputDeviceUIDs` is updated **before** firing the callback, so a later `refreshDevices` sees the new UID as already known and does not raise a second offer. The first `refreshDevices` after init seeds `knownInputDeviceUIDs` silently — launch-time device population is not a "new arrival."

**An offer waits for its turn.** `RecorderViewModel.offerUSBInput` only adds the device to `inputOffers` (`WaitingOffers`, which holds the launch's question too). The offer opens on a later pass of the run loop, when no take is in progress or being saved, no upload is running (its confirmation is the take's own, and the offer follows it) and no other dialog is up (`RecorderViewModel.offerMayOpen`, `ModalGate.canOpenOffer`), and it is looked at again at that moment: a device unplugged meanwhile, chosen by hand, turned down this session, or a dock's port, is forgotten. One that cannot open yet is kept and tried again when `ModalGate.didChange` says a dialog has closed and when the recorder's state changes. Offers open one after another, in the order they came. Two things rest on this. An offer never opens from inside the device listener's or the permission callback's block of the main queue, so the main queue stays live under it (§8, "Modals and the main queue"). And an offer is never lost to another dialog: 2.8.4 dropped it whenever one was up, and since nothing offers a known device again, a guest whose launch had a dialog to show (a crashed take to recover, an upload left unfinished) was never asked about the USB microphone they had plugged in.

The name prompt is the one dialog an offer opens over (`ModalGate.run(admitsOffers:)`). There the guest is on the way to a take, and an offer that waited for the prompt to close would find the take already running on the other input. Switch takes effect at once, and the take then waits for the session to be rebuilt (§8, "The name prompt").

If the user keeps the input they are on, the UID is stored in `dismissedUSBDevices` (memory-only, per-session). It will not be offered again until the next app launch. The same UID will be offered at the next launch if the device is still present.

**The input a launch starts on** (`startingDevice`, `InputRanking.startingInput`) is the one the Mac is using: its system default input (`AVCaptureDevice.default(for: .audio)`, read and never set), when that is a hardware input and not a dock's audio port. A Bluetooth headset as the system default gives way to the built-in mic while that can hear: taken as a mic, a headset records in its call profile, at 16 kHz or less (the Service Monitor and the producer's dashboard flag it), and what the guest hears in it drops to call quality too, while the built-in mic records at full rate and leaves the headset alone. With the lid closed, or no built-in mic, the headset is what the guest is using, and it wins. Otherwise it is the built-in mic, then the first hardware input, a dock's port last. A closed lid (`AudioEngine.isLidClosed`, IOKit's `AppleClamshellState`) passes over the built-in mic, which CoreAudio still lists but which hears nothing then, unless nothing else is there. Never a saved preference: a guest's input is whatever they have on today. Until 2026-11-19 every launch started on the built-in mic, so that it started the same way every time, and only USB inputs were offered. A tester on a Bluetooth headset, laptop closed on external displays, said Keep Current to a webcam's offer and recorded silence: the input kept was not the one the Mac was using but a mic behind a shut lid.

**A launch asks once when there is a choice to make** (`InputRanking.asksAtLaunch`, `presentLaunchChooser`): with three or more inputs to choose among, or two when it had nothing to go on (the built-in mic can't hear, and the Mac's own input is not one `startingInput` takes). The inputs are every hardware input but a dock's audio port, and the built-in mic only while it can hear (`InputRanking.launchChoices`). The question is an app-modal `NSAlert` with a radio button for each (`InputChoiceList`), the one the recorder started on selected and marked as current, a Bluetooth one marked as call quality, and one button, **Record from This Microphone**; with the lid closed it says why the built-in mic is not there. It waits for its turn like an offer (`InputOffer.chooseAtLaunch`). The answer is the guest's pick (`chooseInput`), so it comes back by itself if it drops out, and no launch offer follows it. Two inputs otherwise get the one offer, which names both. Asked for by the tester of 2026-11-19, whose launch would otherwise have had to guess between a headset and a webcam; up to then a launch with a webcam and a USB mic asked "switch?" twice in a row.

**Otherwise, at launch,** `requestPermissions` offers the USB inputs present one after another, through the same `offerUSBInput` (`LaunchUSBOffers`): the most recently first-seen first (`InputRanking.usbOffers`, no dock's port), and the next only after Keep Current on the one before. An input that cannot be offered when its turn comes is passed over for the one after it (`usbDeviceToOffer`: already the current input, unplugged since launch), since only Keep Current moves the series on: a Mac with no built-in mic starts on its first hardware input, and a webcam that was both that input and the newest would otherwise end the series before the USB mic beside it. Switch, or an input picked by hand (`chooseInput`), ends the series, and a Keep Current to an input plugged in since launch is not part of it. Until 2026-11-18 a launch offered only the newest, so with a webcam and a USB mic plugged in, Keep Current to the webcam meant the mic was never offered that session.

### A dock's audio port

A dock's audio port ranks below every real mic, in the launch default, the fallback and the offer. To CoreAudio it is one more USB input, and with nothing plugged into its jack it still delivers a steady stream of input noise. On 2026-10-30 a guest on a Mac mini, which has no built-in mic, recorded 1 h 6 m of that through "CalDigit Thunderbolt 3 Audio". How that input got selected isn't known: on such a Mac the launch default could land on it, and on any Mac the prompt called it a USB mic.

`InputRanking.isDockPort` calls an input a dock's port when its transport is USB and its name or manufacturer contains "thunderbolt" or "caldigit", or has "dock", "docking" or "hub" as a whole word. The USB condition is what makes "thunderbolt" safe: a real Thunderbolt interface has Thunderbolt transport, while a dock's audio chip is a USB device behind the dock's own hub. Going by name is the exception to the transport-only classification above, because no transport or level tells these apart, and a wrong answer costs little: the port stays in the picker either way. A dock whose chip has a generic name ("USB Audio Device") reads as a mic and can still be offered, so the prompt's wording doesn't promise one.

- **Default input** (`InputRanking.defaultInput`, behind `preferredDefaultDevice`): the first hardware input that isn't a dock's port. With nothing else present it is the dock's port after all, since a headset may be plugged into it and the engine needs an input to run.
- **Offer** (`InputRanking.usbOffers`, behind `usbDevicesInOfferOrder`, and a guard in `presentUSBSwitchPrompt` for hot-plug): never a dock's port, even as the only USB input. A dock plugged in alongside a USB mic still offers the mic.

### USB first-seen map

`recordCurrentUSBDevicesFirstSeen()` stamps every currently-present USB device with a timestamp in `UserDefaults` (key `usbDeviceFirstSeenAt`, value `[UID: Double]`). Entries are never pruned — UIDs are stable per physical device, so the map grows only with new hardware. At launch, `mostRecentlyConnectedUSBDevice()` picks the USB device with the most recent timestamp, leaving out a dock's audio port, and offers it via `presentUSBSwitchPrompt`. This captures "the one I just plugged in" intent when multiple USB devices are present.

### `setDevice` flow

`RecorderViewModel.selectedInputDeviceID.didSet` → `AudioEngine.setDevice(_:)`:
1. **Pre-check:** `deviceHasInputStreams` queries CoreAudio for input stream count. Zero → set `selectedDeviceUsable = false` and return (no session rebuild). The previously-bound device stays bound. (During a recording the view model reverts a pick before calling `setDevice`, which refuses anyway.) `deviceHasInputStreams` returns true on query failure rather than false-rejecting.
2. **The system default is left alone.** The Mac's default input belongs to the guest and their other apps, and the session binds the device directly. `setDevice` remembers the pick (`requestedDeviceUID`) instead, and `start()`, which TRY AGAIN and a few fallbacks call, builds the session on it while it is connected (`AudioEngine.restartInputUID`), or on the system default when nothing was picked or the pick is gone. Until 2026-11-15 `setDevice` also made each pick the system default, a leftover of the AVAudioEngine path, which captured through the default: launch picks the built-in mic, so every launch moved the Mac's default input there, and a guest already in a call on a USB mic, with the call app following the default, dropped to the laptop mic. That move was also the only thing keeping `start()` on the pick.
3. **Session rebuild:** `rebuildSession(with: device, intendedDeviceID: id)` tears down the current session on `sessionQueue` and builds a new one bound to the explicit `AVCaptureDevice`. After `session.startRunning()`, the code resolves `intendedDeviceID` back to an `AVCaptureDevice` and compares UIDs; if they differ, `selectedDeviceUsable = false` is published. Because the session is built from that same device, this is a check that the session is on the requested input. It cannot see the system-default setting.

### Disconnect during recording vs. while idle

**Recording:** `notifyIfRecordingInputDisconnected` (from `refreshDevices`) or `checkRecordingInputHealth` (from the 1s timer) calls `triggerRecordingInputDisconnect` → `handleRecordingCaptureFailure` → `dispatchDisconnectIfNeeded` → `onDisconnectedDuringRecording`. The VM stops, saves, and switches to fallback.

**Idle:** `notifyIfActiveInputLostWhileIdle` detects that the bound device is gone and calls `onActiveInputLostWhileIdle`, once per loss (`idleInputLossNotified`). RecorderViewModel calls `switchToFallbackInputAfterLoss` and then presents an alert that says which input it landed on.

**The input the guest chose comes back.** `chosenInputUID` is the input the guest picked, in the picker or with Switch on an offer (`chooseInput`); not one the app fell back to, nor the one a launch starts on. When the chosen input is gone and a connected device with its UID appears again, `returnToChosenInputIfBack` selects it without asking and the faceplate says "Back on <input>" for ten seconds (`inputNotice`, in the warning line). It runs when the device list changes, when a rebuild ends and when the state changes, and never during a take, while its file is closed, while RECORD waits for a rebuild, or during another rebuild (`mayReturnToChosenInput`). A later pick always wins, so an input the guest moved away from is not come back to. The chosen input coming back is not offered as a USB input, since it comes back by itself. Before this, a USB input that came back was offered and anything else was left for the guest to notice.

**Idle, and it comes back:** a device that is plugged back in is a new `AVCaptureDevice` with the same UID; the old object never says it is connected again. On a Mac with no other input (a Mac mini, a laptop closed on a display) the recorder had nothing to fall back to, so the selection still names the device and the session is still bound to the old object, which the engine goes on calling running. `AudioEngine.idleInputCheck` sees a bound device that is gone with a connected one of the same UID in the list (`.returned`) and rebuilds the session on it. A rebuild already under way is left to whoever asked for it, so the engine never puts the old input back under the recorder's own fallback. Before this the input showed by name over a flat meter, and RECORD failed five seconds in with "The microphone delivered no audio". On a Mac with a built-in microphone the recorder has already fallen back to that, and the returning device is offered like any other USB input.

**Fallback device selection:** `switchToFallbackInputAfterLoss` calls `refreshDevices()` first to get the current list, then makes a launch's choice among what is left (`startingDevice`): the system default when it is a real mic (a Bluetooth one only when the built-in mic can't hear), the built-in mic unless the lid is closed, the first hardware device otherwise, a dock's audio port last, or `audioEngine.start()` (engine with no device) if there is none. Until 2026-11-19 it took the built-in mic whenever there was one, lid closed or not. It returns the sentence both alerts end with (`fallbackInputMessage`): "the built-in microphone", the input's name, a warning when that is a dock's audio port, or that no other input is available. Both used to say "the built-in microphone" whatever had happened, which on a Mac with none was false.

---

## 7. Crash Recovery in Detail

### The invariant

The sidecar file exists if and only if the main recording was never successfully finalized. The launch-time recovery scan relies on this to decide what to do. A take written in fragments (AAC, §3) has no sidecar. Its `TakeInProgress` marker follows the same rule instead: it exists if and only if the take never ended as planned.

### Launch-time scan

In `AppDelegate.applicationDidFinishLaunching` → `runCrashRecoveryIfNeeded`:

1. **Read the Desktop directory.** `FileManager.contentsOfDirectory(at: recordingsDirectory)`. If this throws (permission error, inaccessible Desktop), an alert shows `error.localizedDescription` and the function returns. This is the fail-closed scan behavior: an inaccessible Desktop is surfaced to the user rather than silently skipped.

2. **Filter for sidecars of ended takes.** `pathExtension == "pcmrec"`, less any sidecar still being written (`PCMSidecar.sidecarsLeftByEndedTakes`). The writer creates its sidecar locked, with `open(…, O_EXLOCK)`, and holds that flock(2) lock until the handle closes; `PCMSidecar.isInUse` asks for a shared lock without waiting, and a refusal means a take is still recording into it. Another copy of the app can be recording on the same Desktop: DoublEnder Local beside DoublEnder Cloud, or a second copy of either. Up to 2.8.5 such a take looked like a crash: step 3 deleted it, sidecar and main file, without a word when it had only just begun, and step 4 recovered half of it and deleted the files the other app was still writing, so the rest of the take had nowhere on disk. The kernel drops a flock lock when its process ends, however it ends, so a crashed take's sidecar is unlocked by the next launch. The descriptor is opened `O_CLOEXEC`, so a tool the app starts (the relaunch helper, hdiutil) cannot hold the lock past a crash. A sidecar written by a version from before the lock is never locked, so a take still running in one of those is not protected.

3. **Discard empty sidecars.** `PCMSidecar.hasRecoverableContent` checks the file size against the 20-byte V2 header size. Sidecars that are header-only (a take that ended, by a crash or an engine tear-down, before any audio reached the sidecar; a failed `PCMSidecar.init` deletes its own file) are discarded. An engine tear-down of that kind has already told the user, when the take stopped, that no audio was captured (§4). Their companion main files are checked:
   - Main file `> PCMSidecar.mainFileValidThresholdBytes` (8 KB) → treated as a valid finalized recording; keep it, log a warning that the sidecar was orphaned. (Size alone can't establish that — see below.)
   - Main file `≤ PCMSidecar.mainFileValidThresholdBytes` → stub/aborted container; delete both.

4. **Recover non-empty sidecars.** The main window is hidden (`mainWindow?.orderOut(nil)`), `NSApp.activate(ignoringOtherApps: true)` brings DoublEnder forward, and each recoverable sidecar gets a `presentRecoveryDialog` call. The dialogs are sequential modals — the user must clear each before seeing the next. After all dialogs complete, `mainWindow?.makeKeyAndOrderFront(nil)` brings the app forward normally. In the Cloud build with upload on, a take recovered here is then offered for upload (§8, "Pending-upload recovery").

5. **Recover takes written in fragments.** Before the sidecar dialogs, every `TakeInProgress` marker nobody holds (`markersLeftByEndedTakes`; a take another copy of the app is recording holds its own) names a take that never finished. Its file needs no conversion and gets no dialog: `TakeInProgress.recovery` reads it, and one with audio joins the takes recovered, logged as `RECOVERED // NAME, N s, from its fragments after the app ended mid-take`, and the Cloud build offers it for upload with the rest. The public DoublEnder tells the user instead, one notice for each (`RecoveredTakeConfirmation`): the recording was cut off when DoublEnder quit, has been recovered, is on the Desktop, and may be up to 2 seconds short. One that ended before its first fragment, unreadable and at most 64 KB, is an empty shell and is deleted; one that can't be read and is bigger is kept, with a warning in the unified log. The marker is deleted in every case. Each app finds only its own markers, by their ending (`TakeInProgress.suffix(cloud:)`): the two can share a Desktop, Cloud offers what it recovers for upload, which a Local take must never be, and Local would delete a crashed Cloud take's marker without offering it for upload. The endings hold for copies already installed: Cloud 2.11.9cr and 2.11.10cr test for `.recording`, which `.recording-local` doesn't end with, and the public DoublEnder before 2.11.11 looks for no marker at all.

### The 8 KB threshold

`PCMSidecar.mainFileValidThresholdBytes` (8 KB) is the single source of truth for this check in launch-time cleanup and `RecoveryModel.hasValidMainFile`. It is meant to separate a finalized main file from a stub whose `finishWriting` never ran. Size cannot make that distinction. Measured on macOS 26.7 with the app's own writer settings:

| Main file | AAC (`.m4a`) | WAV |
|---|---|---|
| Finalized, 0.1 s take | 4,607 bytes | 18,496 bytes |
| Crashed (never finalized), 1 s take | 26,122 bytes | 148,096 bytes |
| Crashed, 10-minute take | 16.5 MB | 86.4 MB |
| After `cancelWriting()` | deleted | deleted |

AVAssetWriter writes the audio into the file as it records and adds the M4A's moov atom only at `finishWriting`, so a crashed M4A has all its audio but no index, and does not open. A crashed WAV has all its audio too, but its header records a data size of zero, so it reads as empty. Either way the file passes 8 KB within about a third of a second of recording, so exceeding the threshold means only that something was written, not that the file was finalized. `cancelWriting()` removes the file rather than leaving a stub.

The threshold is therefore used only where keeping the file is the safe side: launch cleanup, next to an empty sidecar, where a file over 8 KB holds the only audio there is. The recovery dialog asks a different question (below).

### RecoveryModel and RecoveryView

`RecoveryModel` is an `ObservableObject` that drives the recovery dialog through four phases:
- `.prompt` — one of two prompts depending on `hasValidMainFile`
- `.working` — spinner, running `PCMSidecar.recoverToWAV` on `DispatchQueue.global(qos: .userInitiated)`
- `.success(URL)` — the recovered WAV path
- `.failure(String)` — error message; the sidecar is left in place

`hasValidMainFile` is computed at init by `RecoveryModel.isFinishedRecording`: the companion main file (`.m4a` or `.wav`) must open with `AVAudioFile` and hold at least one frame. That is true of a finished take of any length and false of a crashed one — a crashed M4A has no moov atom and does not open, and a crashed WAV opens with no frames because its header records a data size of zero. It catches the race window where `finishWriting` completed but `sidecar.discard()` hadn't run before the crash — a valid recording on disk alongside a now-redundant sidecar. Up to 2.5.6 this check was the 8 KB threshold, which a crashed take passes within a third of a second, so almost every crash offered KEEP SAVED for a file that would not play, and keeping it deleted the sidecar, the only recoverable copy. `PCMSidecarTests` writes finished and unfinished takes in both formats with the app's own writer settings and checks both outcomes.

**Prompt options:**

When `hasValidMainFile = false` (interrupted recording — most common case):
- **RECOVER:** Run `PCMSidecar.recoverToWAV`. On success, delete both the sidecar and the companion (unplayable partial) main file, and offer REVEAL IN FINDER or CLOSE.
- **DELETE:** Delete both files without recovering. The audio is lost.

When `hasValidMainFile = true` (sidecar orphaned next to a valid main file):
- **KEEP SAVED:** Delete the sidecar, keep the main file. The already-finalized recording is preserved.
- **RECOVER:** Run recovery anyway (in case the user has reason to believe the saved file is bad).
- **DELETE:** Delete both files.

### Recovery WAV format

`PCMSidecar.recoverToWAV` reads the sidecar header for sample rate and channel count, writes a canonical 44-byte RIFF/WAVE header (`WAVE_FORMAT_IEEE_FLOAT`, 32-bit), and streams the sidecar payload in 1 MB chunks. The output is a valid IEEE float PCM WAV compatible with any DAW. A WAV that cannot be finished (a full disk, the likeliest reason the take failed to finalize) is deleted and the sidecar kept for the next try; until 2026-11-18 it was left, cut short under a header claiming the whole take. Output path: `"{stem} (recovered).wav"` adjacent to the main output file, de-duplicated with " (recovered 2)", " (recovered 3)", etc.

---

## 8. Cloud Variant — What's Added

The `GCS_ENABLED` compilation condition gates all Cloud-only code. Everything in this section is compiled out of Local builds.

### The local-only switch (runtime)

Two independent gates govern the cloud features, and conflating them is a mistake with real consequences:

| Gate | Kind | What it controls |
|---|---|---|
| `GCS_ENABLED` | Compile-time | Whether cloud code and credentials exist in the binary at all. This is the security boundary. |
| `cloudUploadEnabled` | Runtime | Whether a Cloud build *uses* its cloud features this session. Purely behavioural. |

`RecorderViewModel.cloudUploadEnabled` is a single master switch, exposed in the settings popover, that turns off every cloud-side behaviour at once: the GCS upload, the session heartbeat, the pre-recording name prompt, and the launch-time pending-upload prompt. With it off, the Cloud build takes the same code path as Local — the take still records and saves to the Desktop with the same confirmation, it simply never leaves the machine. This exists so one install can serve both purposes instead of a user keeping two apps side by side.

**It is not a security boundary.** The bundled service-account key and ingest token ship in the Cloud build regardless of the setting. A Cloud build stays client-only and must never be distributed publicly no matter how the switch is set; only `GCS_ENABLED` keeps credentials out of an app.

**Always on at launch.** The setting is deliberately session-scoped and never persisted — every launch starts with cloud on, so disabling is a conscious act repeated each session. The failure it guards against is specific: a guest who switched uploading off once, and had that silently persist, would leave the producer with no file *and* no dashboard row, with nothing on screen to explain why. Uploading is the safe default, so the burden belongs on turning it off rather than on remembering to turn it back on. `eraseSessionDefaults()` also removes the key persisted by 2.1.0, so a stored "off" from that build is cleared and never honoured.

**Two visible indicators**, because a silently disabled upload is exactly the failure mode a producer cannot see:
- The cloud LED stays dark. On its own this is ambiguous — dark also means "unreachable" — so it is paired with:
- A `LOCAL` marker beside the version in the viewport's metadata strip, present for the whole session.

**Interaction with in-flight work.** The toggle is disabled while recording or uploading, so a mode change can never strand a take mid-flight. Turning it off calls `SessionHeartbeat.deactivate()` so the dashboard sees the instance go quiet (row ages to Stale, then TTL-clears) rather than keep receiving "idle", and clears a stranded `.uploadFailed` state. A persisted pending-upload record is deliberately **preserved**, not discarded: the launch prompt simply stays silent while cloud is off, and turning it back on still offers to finish that upload, resuming from the committed offset.

### The name prompt

With upload on, RECORD first asks "Who is recording?". The prompt is gated by `REQUIRE_RECORDING_NAME_AT_START`, an Info.plist key only the overlay declares, so Local never asks. The name becomes the whole filename, with no timestamp: `sanitizedRecordingName` turns characters a filename can't hold into `_`, drops leading dots and stops at 64 characters, and a name already on the Desktop gets `_2`, `_3`, …. It is also the `guestName` the heartbeat reports. Start Recording stays disabled until the name sanitizes to something; Cancel records nothing. Because the name replaces the timestamped name outright, the settings popover disables its Filename field while the prompt applies, with a line saying why, and enables it again when upload is switched off.

`canStartRecording` is checked before the prompt opens, and the input can change while it is up: the selected one unplugged, or a USB input offered and taken. Either rebuilds the capture session off the main thread. So Start Recording goes through `startRecordingWhenInputIsReady`: with a rebuild under way the take waits for it (`FlagWait`, up to five seconds), holding `AppActivity`'s `starting` so that no update replaces the app in that moment, and then starts on the new input. A rebuild that fails has said why itself, and no start is put over that. Before this, a Return in that moment ended on the error card with "Audio engine is not running".

The name is remembered across launches (`lastGuestName`, in `UserDefaults`) and pre-filled, so a guest types it once and presses Return every session after: DoublEnder runs on the guest's own Mac, so the name answers "who am I", not "who is on today". With upload off the prompt is skipped and the file takes the timestamped name, as in Local, since the name exists so the producer can identify the uploaded object.

### GCS authentication — V4 signed URL, entirely on-device

DoublEnder Cloud has no backend server. Authentication uses GCS V4 signed URLs generated entirely on the client from a bundled GCP service-account JSON key. The approach:

1. Load the bundled service-account key (JSON) from the app bundle (via `Bundle.main.url(forResource:)`).
2. Parse `private_key` (PEM-encoded PKCS#8 RSA key) and `client_email`.
3. Build a canonical request string for the resumable-initiation POST according to the V4 signing protocol. The signed headers are `host;x-goog-hash;x-goog-resumable` — `x-goog-*` extension headers must be signed for GCS to accept the start request and remember the checksum for finalize-time validation.
4. SHA-256 hash it with CryptoKit, and build the V4 string-to-sign: the algorithm, the timestamp, the credential scope and that hash in hex.
5. Sign the string-to-sign with RSASSA-PKCS1-v1_5 over SHA-256 via `SecKeyCreateSignature` (`.rsaSignatureMessagePKCS1v15SHA256`; Security.framework, because CryptoKit has no RSA). The PKCS#8 outer `PrivateKeyInfo` wrapper is stripped via a minimal DER walk to extract the bare PKCS#1 `RSAPrivateKey` that `SecKeyCreateWithData` expects.
6. Hex-encode the signature and append to the canonical query string.

The signed URL is valid for 15 minutes — but it gates **only the initiation POST**. GCS answers that POST with a **session URI** which is itself the upload capability: every subsequent chunk PUT goes to it unsigned, and it stays valid for about a week. That split is the load-bearing fact of the design: a multi-gigabyte take on a slow connection can far outlive the 15-minute signing window, because the signature only has to survive the instant of initiation. No OAuth token, no refresh cycle, no backend round-trip.

### Upload flow

`RecorderViewModel.stopRecording` completion (`.success(.some(url))`) sets `state = .uploading` and hands off to `performUpload()`, which drives a **two-phase resumable upload** (replacing the pre-2.0 single-shot PUT). When the local-only switch is off, this branch is skipped entirely and the completion takes the Local path instead — saved, confirmed, never uploaded:

**Phase 1 — initiate (`Uploader.beginUpload`):** compute the file's CRC32C, then POST to the V4-signed initiation URL with `x-goog-resumable: start` and `x-goog-hash: crc32c=…`. GCS answers `201` with a `Location` header — the session URI that carries the rest of the transfer.

**Phase 2 — transfer (`Uploader.continueUpload`):** first query what GCS has already committed (`Content-Range: bytes */TOTAL` → `308` + `Range: bytes=0-N`; GCS is the source of truth for persisted bytes, so a resume re-queries rather than trusting a local counter), then stream the remaining bytes to the session URI in 16 MiB chunks with `Content-Range: bytes start-end/total`. Intermediate chunks return `308` with the committed offset; the final chunk returns `200/201` and finalizes the object. The upload is done only on a `200/201`, to a chunk or to a status query: a `308` without a `Range` header means Cloud Storage kept nothing of that chunk, and `continueUpload` asks it again rather than guessing. Three chunks in a row that move nothing forward fail the attempt, and `performUpload`'s retries take over. Up to 2.8.5 a bare `308` was read as the whole chunk kept, so a session that kept nothing walked to the end of the file and returned as uploaded: no object, no integrity check, and the take crossed off as sent. Progress is computed as chunk-base offset plus bytes sent from the `urlSession(_:task:didSendBodyData:...)` delegate, so `uploadProgress` stays monotonic across chunk boundaries and resumes.

**Integrity (strategy A + B):** the CRC32C sent at initiation makes GCS refuse a corrupt finalize server-side — a `400 CrcMismatch`/`BadDigest` response surfaces as a non-retryable integrity failure, independent of any client-side bug. The finalize response's `x-goog-hash` is *also* compared client-side against the locally computed CRC32C: a chunk's 200 or 201, and also a finalize that a status query finds, whether on resuming an upload finalized on an earlier attempt or after a bare 308. Cloud Storage's status reply carries the object's hash too (checked against the bucket on 2026-12-16). Up to 2.11.10cr those two status-query paths took the server's check alone; since a confirmed upload deletes the Desktop copy, every path is now checked on the Mac. Either failure keeps the local file and never counts as success.

**The takes waiting** (`PendingUploads`): more than one take can wait to upload, since LATER and SKIP keep takes, so the record is a list in `UserDefaults` (`pendingUploads`), oldest first. Its first take is also written under the single record's own key (`pendingUploadURL`), which a version from before the list reads, so a rollback keeps at least that one; a 2.8.4 record under that key becomes the list. Each change goes through `PendingUploadStore`, under one lock: the upload writes its session from a background thread while the main thread adds a take, and neither change may be lost. Each take keeps its own record, as below.

**The pending record** (`PendingUpload`): before initiation, `{path}` is persisted to `UserDefaults` so a crash before init still restarts the upload next launch. The moment initiation succeeds, the record is upgraded to `{path, sessionURI, crc32c}` — from then on any retry, relaunch, or quit-and-reopen **resumes from GCS's committed offset instead of restarting**. A legacy bare-path value written by a pre-2.0 build decodes as "no session" and restarts.

Whatever starts an upload writes the record first, on the main thread (`rememberUpload`): the stop's completion, a retry, a resume at launch. `performUpload` used to be the only place it was written, from its background task, and a quit during a take answered Stop & Save ends the app in the same moment that task starts; a defaults write made from another thread as the process exits is lost. The record hands out its session only for the file it was opened for (`session(for:)`), since another file's session holds that file's bytes and checksum.

**A session that is gone.** Cloud Storage keeps a resumable session for a week. After that it answers 404, or 410 for one it dropped sooner, and its documentation says the upload has to be started again. On either status `performUpload` drops the session from the record (`PendingUpload.sessionIsGone`), and the next attempt opens a new one and sends the file again. Before this the stored session was reused for ever: an upload left unfinished for more than a week failed at every retry and at every launch, behind a faceplate that shows nothing but RETRY UPLOAD.

**A session that refused the checksum.** A session whose finished file did not match the CRC32C sent when it was opened is refused with 400 `CrcMismatch` (tested against the bucket on 2026-12-16), and Cloud Storage answers every later request to it with 400. `performUpload` drops such a session too, after an `integrityMismatch` or any 400 (`PendingUpload.sessionIsSpent`), so the next attempt, by the guest, the producer or by itself, opens a new session, works out the checksum again and sends the file from the start. Before this a take that failed its checksum once failed at every retry and at every launch, and the 400 added a misleading hint about the Mac's clock.

**Failure handling:** transient failures retry with exponential backoff [2s, 4s, 8s], staying in `.uploading` throughout — and each retry resumes, not restarts (`UploadRetry`). A failure that says the Mac has no connection (a `URLError` such as no connection, connection lost or timed out) while `CloudConnectivity.isReady` is false spends no retry: the upload waits for the connection to come back, looking once a second, for up to two minutes in all per upload, and then tries again; past that the retries are spent as before. The view model mirrors `isReady` into `NetworkReadiness`, a lock-protected flag, because the upload reads it off the main queue, which a modal dialog can hold. A closed lid or a lost Wi-Fi drops the connection mid-upload, and after a wake Wi-Fi can take longer to rejoin than the 14 s the retries wait: until 2026-11-18 all three could fail before it had, and the guest was told "Upload failed" for a take the automatic upload then sent anyway. LATER, or a quit, stops the wait like any other. Deterministic failures (integrity mismatch, missing/malformed credential, signing failure) are non-retryable and fail immediately without burning retries. After retries are exhausted: `state = .uploadFailed(fileURL)`, `UploadConfirmation.present(success: false)`. The faceplate then shows a card in place of the recorder, saying the recording is on the Desktop, with a **RETRY UPLOAD** button: `retryUpload()` goes back to `.uploading` and runs `performUpload()` again, which resumes from the committed offset. Beside it, **LATER** (`uploadLater`) goes back to the recorder with the take kept, so a dropped connection between takes no longer stops the next one. On success the take leaves the list (others may wait behind it), `state = .ready`, `UploadConfirmation.present(success: true)`.

**Uploads that start by themselves** (`considerAutomaticUpload`, `AutomaticUpload`). A take waiting (one whose upload failed, one put off with LATER, or the ones behind an upload) uploads by itself when the connection comes back (`CloudConnectivity.isReady` turning true) or once another upload succeeds. Only while the recorder is idle (ready, or showing a failed upload's card; no take, no take about to start), no dialog is up and cloud upload is on; oldest first, skipping takes put off until the next launch (below); at most three automatic attempts per take per run, and a minute apart, so a failure that will not go away (a clock Cloud Storage refuses) does not upload again at every flicker of the Wi-Fi. An upload that started by itself says nothing if it fails: the take goes on waiting and the app goes back to what it showed. Its uploading card says "Uploading an earlier recording…" and has a LATER that stops it (`uploadTask` is cancelled), so it never stands between a guest and RECORD. A take just stopped uploads as it always did, without one. While takes wait, the faceplate's warning line counts them ("1 recording waiting to upload"). A take stays on the Desktop until its upload is done, and then goes (below).

**After an upload, the Desktop copy is deleted** (`UploadedTake`). An upload is done only once Cloud Storage has finalized the object and the CRC32C matched on both sides, so the cloud holds the same bytes. `performUpload` then takes the take off the list of takes waiting and deletes the file outright, in that order: a take left on the list with its file gone would be reported missing at the next launch. It is deleted, not moved to the Trash, since the point is the space, and the Trash would keep it. The upload's lock on the file (`InUseLock`) is still held, which a delete doesn't need, so no other copy of the app can start uploading it meanwhile. The confirmation says "Uploaded, and removed from this Mac." A file that can't be deleted stays, the Service Monitor logs it as a warning, and the confirmation says "Saved to Desktop and uploaded." as before. A failed or put-off upload never deletes anything, and local-only mode never uploads, so its takes always stay. The "recording saved" notification posted when the take was saved still offers Reveal in Finder, which then finds nothing. Up to 2.11.8 every take stayed on the Desktop for good, and a host's copies piled up there. Those older copies are left alone: a take carries no mark of its own, named as it is by whatever the guest typed, so nothing could tell one from other audio the host keeps on the Desktop, and the bucket can't vouch for them either, since takes are deleted from it once the producer has them.

**Upload diagnostics (FR-004):** failures are logged as sanitized summaries only — a fixed category label, the numeric HTTP status, the attempt number, and elapsed time. The signed URL, session URI, key material, response body, file path, and guest name are never logged. A 400/403 failure additionally logs a clock-skew hint (a Mac clock off by more than ~15 minutes breaks V4 signatures). This discipline is an invariant: any logging added to the upload path must preserve it.

The GCS object key is `{prefix}/{uuid}/{filename}`. The prefix is derived from the bundle ID tail: `io.github.sevmorris.DoublEnderCloud` → `DoublEnderCloud`. The UUID prevents filename collisions — two takes with the same filename (possible when `requiresRecordingNameAtStart` is active and a guest records twice) get distinct object keys.

### Pending-upload recovery

`offerWaitingUploads` (after crash recovery, when the recorder is up) asks one question for every take waiting: uploads an earlier run left unfinished, takes put off with LATER or with SKIP last time, and takes the crash-recovery scan (§7) has just put back together, which join the list first (`waitToUpload`). Takes whose files are gone (moved off the Desktop, deleted) are forgotten, and the guest is told first, in one alert before the question: "A recording waiting to upload is missing", naming it (or the first and how many more) and saying to send it another way if it was moved (`forgetMissingTakes`, `MissingTakesNotice`). Until 2026-11-18 they were forgotten without a word, and a guest who had tidied the Desktop believed the producer would still get them. A take another copy of the app is uploading is kept but not offered, nor uploaded by itself or counted as waiting (`AutomaticUpload.isUploadingElsewhere`): each copy locks a take for as long as its upload runs (`InUseLock`, from `startUpload` until `performUpload` returns), and a copy that finds one locked leaves it to the other. Two copies share the list (the installed one and one opened from the disk image, say). Until 2026-11-15 the second asked about a take the first was uploading, and with no session stored yet each uploaded it under a UUID of its own, so the producer got it twice. `PendingUploadPrompt.present` says "A recording wasn't uploaded last session. Upload it now? Skip keeps it for next time." (or "N recordings…", with the first file's name and "and N−1 more"). **UPLOAD** (`uploadWaitingTakes`) sends them one after another, each resuming from GCS's committed offset when its record carries a session. **SKIP** (`putOffWaitingTakesUntilNextLaunch`) keeps them: they are offered again at the next launch, and do not upload by themselves before it. Until the question is answered, no take from an earlier run uploads by itself. In local-only mode nothing is asked and everything is kept. Up to 2.8.4, SKIP forgot an interrupted upload for good, a recovered take that was skipped was never offered again, and up to 2.5.6 a take recovered at launch was never offered at all.

### CloudConnectivity and the blue LED

`CloudConnectivity` (singleton, `@MainActor`) publishes a single `isReady` flag: `credentialsOK && networkSatisfied`.

- `credentialsOK`: checked once at init by parsing the service-account JSON for `private_key` and `client_email`. A bundle stripped of the key file (corrupted build) shows `isReady = false` forever.
- `networkSatisfied`: tracked live by `NWPathMonitor`, which reports each path change (Wi-Fi drop, VPN flip, airplane mode) as it happens. The monitor runs on a `.utility` background queue; updates hop to the main actor via `Task { @MainActor }` for the `@Published` mutation.

`CloudContentView` lights the blue LED only when the local-only switch is on *and* `connectivity.isReady` — see the switch's two indicators above. `ContentView` (Local) has no blue LED — the blue LED art lives in `CloudAssets.xcassets` and is not in the Local target, and `CloudConnectivity` is not imported. The red `RECORDING` LED is present in both variants (its art is in `SharedAssets.xcassets`) and is **solid** while `state == .recording`, dark otherwise.

Neither light blinks. The red LED did blink on a 0.75 s timer until 2.2.0; the blink existed to signal "something is happening" while the light was unlabelled, and once the plate carried an engraved `RECORDING` label beside it the label carried that meaning instead. Solid also matches field-recorder convention, where a blinking light means armed or paused and a solid one means rolling — and liveness is already evident from the incrementing counter and the moving meter. Removing it deleted the timer from both content views.

### Session heartbeat (dashboard)

`SessionHeartbeat` (singleton, compiled only into Cloud builds) lets a producer watch live sessions on a dashboard as Recording / Idle / Stale. From the moment the recorder opens with cloud upload on, it POSTs `{sessionId, guestName, state, version}` to a Cloudflare Worker `/ingest` endpoint every 5 seconds (30 until 2026-12); `sessionId` is a per-launch UUID, so each running Cloud instance is one dashboard row, and `version` is the build's own (`2.5.6cr`), so the dashboard shows which release each guest runs. A copy from before `version` was added sends no such field; the Worker then shows the build number from the request's default User-Agent (`DoublEnder%20Cloud/47 CFNetwork/…`).

**Diagnostics:** each beat also carries what a producer needs to troubleshoot a guest's session from afar, gathered by `RecorderViewModel.sessionDiagnostics()` with the rules in `SessionDiagnostics`:

- `system`: macOS version and build, the Mac's model identifier (`Mac14,2`), its chip, the process's architecture and whether it runs under Rosetta, and its memory in GB.
- `input`: the bound input's transport (`usb`, `builtIn`, `bluetooth`, …) and manufacturer, and from the last capture buffer its sample rate, channel count, sample format and channel layout, with `meterMatchesFile`: whether the meter's mix is the writer's for that layout (§3, "The mono mix").
- `inputs`: the inputs the faceplate's picker lists (`AudioEngine.inputChoices`, hardware only, twelve at most), each with its transport, manufacturer, name under the same rule as `input`, whether it is the bound one (`current`), and a `ref` in place of its UID: `InputRefs` numbers them "1", "2", … in the order this launch first reports them and keeps each with its device for the life of the launch, so only the app can tell which device a ref is. A `switch` command names an input by its ref.
- `take`, while recording: a random ID for the take, seconds so far, whether audio is being written, whether an interruption is under way and how many there have been, dropped frames, the crash backup's state (`ok`, `unavailable`, `failed`, or `dropped` when it was deleted to make room), the levels below, and, while the no-voice watch is warning (§5), how long since a voice was heard.
- Levels (`RecentLevels`, `TakeLevels`), from the 5 s intervals the Service Monitor already keeps (§5): `recentPeakDb` and `recentRmsDb` over the last 30 s, and for the take so far `peakDb` and the counts `clippedIntervals`, `silentIntervals` and `shortIntervals`. dBFS of the mono mix, to one decimal, no lower than -120. They reach the dashboard with a beat, every 5 s, so the newest is a few seconds old (up to about 35 s with a beat every 30 s, before 2026-12).
- `lastTake`: how the last take ended (`saved`, `recovered`, `recoverAtLaunch`, `noAudio`, `failed`), why (`user`, `remote`, `diskSpace`, or the engine's `CaptureFailure`: `inputLost`, `interrupted`, `restartFailed`, `dataStalled`, `noFirstBuffer`, `runtimeError`, `writerFailed`, `audioDropped`), its length, dropped frames, interruptions and crash backup, whether a voice was heard, and how long it had been without one if it ended with the watch warning, and the take's `peakDb` and interval counts.
- `lastName`, only before the first take of a launch: the name last typed on this Mac.
- `appState`, the output `format`, the Desktop's free space in MB, during an upload its progress and the latest attempt's error, as the FR-004 category and HTTP status, how the latest upload ended (`lastUpload`: `done`, `failed`, or `deferred` for LATER; cleared when the next upload or take starts), and how many takes are waiting besides the one uploading (`waitingUploads`).

**Privacy:** facts about the hardware and software, never about the person. The beat carries no computer or account name, serial number, hardware UUID, device UID, file name or path, and no error text, which can carry a device's name: failures go as categories, and states without their payload. An input's name goes only when its transport means the hardware supplies it (built-in, USB, Thunderbolt, PCI, FireWire, HDMI, DisplayPort). A Bluetooth headset, an iPhone, or an aggregate or virtual device is often named after its owner, so for those the dashboard gets the transport and manufacturer alone. Two kinds of fact come from the audio itself, whether a voice is being heard and how loud the input is: the decision and the numbers leave the Mac, and the audio doesn't. `SessionDiagnostics` compiles into the Local build as well, so every CI run holds it to these rules; only the Cloud heartbeat sends it. The diagnostics never replace the beat's own fields, and if they held a value JSON can't carry they would be left off, not the beat. They are additive: the Worker has to store and show them for the dashboard to use them. Cloud Help tells the guest what the dashboard sees.

The model is **pull-based staleness**: the app only ever beats its current state; the Worker derives "Stale" from the *absence* of beats and TTL-expires dead sessions. A crash therefore needs no "I died" message — the beats simply stop, and the dashboard reads Recording → Stale. A clean stop beats "idle" explicitly, reading Recording → Idle. That distinction — did the guest's app stop cleanly or die mid-take — is the whole point of the dashboard.

**When it beats (`HeartbeatSchedule`):** it starts when the recorder opens with cloud upload on, or when upload is switched back on, so the producer can check the guest's Mac and input before a take (pre-flight). Before the first take `guestName` is empty and `lastName` carries the name last typed on this Mac. While a take records or a file uploads it beats without limit. Otherwise it beats for an hour from the last thing that happened, two hours while a take still has to be uploaded (`uploadFailed`, or `waitingUploads` above zero), and then goes silent, with no final beat; the Worker's TTL clears the row. Coming back to the app (`applicationDidBecomeActive`) starts the window again, as does any change of state. The bound exists because each beat is a write the Worker pays for. Nothing is sent during Cloud's launch update, which runs before the recorder exists. The faceplate says nothing of it; Help does, and so does the first-launch setup card (`firstLaunchVisibilityNotice`), before anything is reported.

Until 2.10.7 nothing was sent before the first take, and until 2.10.6 the window ran from the end of the take whatever came after. The beat's `state` is `idle` during an upload; `appState` says `uploading`.

**Wiring:** `startRecording` calls `SessionHeartbeat.shared.recordingStarted(guestName:)`; every subsequent transition flows from a `$state` Combine sink (`appStateChanged`), so any exit from `.recording` (stop, upload, error, disconnect, first-buffer failure) flips the beat to "idle", and every upload's start and end is beaten at once, with no per-transition hook to keep in sync. `RecorderViewModel` calls `opened` once it has wired the heartbeat up. Local-only mode silences it: switching upload off calls `deactivate`, after which nothing is sent until it is switched back on.

**App Nap:** while the timer runs, `AppNapHold` holds a `ProcessInfo` activity (`.userInitiatedAllowingIdleSystemSleep`), so macOS doesn't nap a recorder the guest has minimized or covered. The activity doesn't keep the Mac awake. It is taken when the timer starts and released when the timer stops, at the end of the idle window or on `deactivate`. It is a precaution: on 2026-12-05 a minimized recorder never napped, because coreaudiod keeps an `audio-in` sleep assertion for the app while its capture session runs (Activity Monitor: App Nap No, Preventing Sleep Yes). A test app with no audio did nap, about 2½ minutes after it was minimized, and its 5 s timer still kept time, on AC power. The activity covers what that left open: a Mac on battery, and a recorder with no input open. `AppNapHold` compiles into Local too, so every CI run tests it; only the heartbeat holds it. 2.11.7 and earlier hold nothing.

**Remote stop:** the dashboard's Stop button ends a take on the guest's Mac, for a host who forgets. The app opens no port and holds no connection. The Worker keeps the request on the connection's row, and the response to the next beat carries it (`{"ok": true, "stopTake": "<take ID>"}`), so it arrives within about 5 seconds and costs no extra KV writes. `RecorderViewModel.stopForProducer` then runs the same `stopRecording` as the button: the file is finalized, saved and uploaded, and nothing is discarded. The confirmation tells the guest the producer stopped it, and `lastTake.cause` says `remote`.

A stop names a take, not a session, because one session can hold several takes and a request must never end the one after the one the producer was looking at. The ID is a random UUID made at each start, sent as `take.id`; the Worker tells a beat to stop only if the beat reports that take, the app acts only if it is still recording that take and no stop is under way, and an idle beat clears the request. The response may be lost, so each beat repeats it until the take ends. An app from before this sends no `take.id`, and the dashboard shows it no button. Anyone who can open the dashboard can press it, after a confirmation there; that page sits behind Cloudflare Access.

**Commands (`RemoteCommand`):** each beat lists the commands this app takes (`can`), and the response may carry some (`commands`: an id and a kind). They travel as the stop does, so within about 5 seconds, and the response repeats one until the app's answer (`acks`) reaches the Worker; `CommandLedger` gives each to the recorder once. Nothing is taken while cloud upload is off, when no beats go. `retry` does what RETRY UPLOAD does, and only while the state is `uploadFailed`, answered `started`, else `refused`: once a guest has chosen LATER there is no card, and the producer can't retry it, though it may still upload by itself (§8, Uploads that start by themselves). The "Upload failed" confirmation may still be up; the upload doesn't wait for it, and its result is shown once it is closed. `log` asks the guest (`ProducerLogRequest`, the same kind of panel, SEND or DON'T SEND), and only SEND sends anything: what `dump` would copy (§5), at most 400,000 characters, its middle cut if longer, POSTed to the same endpoint as `{sessionId, log: {id, text}}`. It is answered `shown`, then `sent`, `declined`, or `refused` if the send failed. The log is the one thing that can carry file and device names off the Mac, which is why the guest decides. `remind` is for a guest the producer can see hasn't started recording: only while the state is `ready` (`RemoteCommand.answer(toReminderIn:)`) it shows `ProducerRecordReminder`, the same kind of panel, RECORD or NOT YET, answered `shown`; a take already under way answers it `started`, and any other state `refused`. It never starts a take by itself. RECORD brings the faceplate forward and, once the click is over, sends `recordRequests`, which the faceplate takes as a press of PRESS TO RECORD, name prompt and all; it does nothing while another dialog is up or RECORD is disabled, so the guest sees the faceplate and why. The next take to start, from the panel or the faceplate, answers it `started` and closes the panel if it is still up; NOT YET answers `declined`. A newer reminder replaces the panel, and switching cloud upload off closes it. `switch` suggests one of the inputs the beat listed, by its `ref` (`RemoteCommand.input`; a switch without a ref is passed over). Only while the state is `ready`, and only for an input this launch gave that ref to and that is still connected (`RemoteCommand.answer(toSwitchTo:current:in:)`), it shows `ProducerInputSuggestion`, the same kind of panel, naming the suggested input and the one in use, SWITCH or KEEP CURRENT, answered `shown`; the input already in use answers it `started`, and anything else `refused`. Nothing changes by itself. SWITCH checks again, since the panel waits: during a take, while one is being saved or RECORD waits for the input, or with the input gone, it answers `refused` and changes nothing; otherwise it brings the faceplate forward and calls `chooseInput`, the same as a pick in the picker, so the input is the guest's choice and comes back by itself (§6), answered `started`. KEEP CURRENT answers `declined`. A take starting first closes the panel and answers `refused`. A newer suggestion replaces the panel, and switching cloud upload off closes it.

**Auth and configuration:** each POST carries a Cloudflare Access service token (`CF-Access-Client-Id` / `CF-Access-Client-Secret`), validated by Access at the edge. The ingest URL and both token halves come from three Info.plist keys injected at build time from a gitignored env file by the Cloud release pipeline — never literals in source. If any is absent or empty (dev builds without the injection, and — via the compile gate — every Local build), the heartbeat is fully inert. Sends are detached fire-and-forget URLSession tasks; a dead dashboard produces one log line and never blocks or delays recording. Logging follows the FR-004 discipline: HTTP status or error category only — never the secret, the URL, or the guest name.

### UpdateChecker — Cloud vs. Local

**Local:** Queries `https://api.github.com/repos/sevmorris/DoublEnder/releases/latest`. Compares `tag_name` (stripped of suffix and pre-release markers) against the installed version. The update comes from the GCS permalink (`doublender-downloads/DoublEnder.dmg`) rather than a version-pinned GitHub asset — the permalink always resolves to the current build.

**Cloud:** Queries the `UpdateManifestURL` from the bundle's `Info.plist`, falling back to `doublender-downloads/cloud-latest.json` for a build without the key. The manifest is a small JSON `{ "version": "X.Y.Zcr", "url": "https://…", "minimumSystemVersion": "15.0" }` written by the Cloud release pipeline (`scripts/release-cloud-lib.sh`) on every release. Manifests published before 2.5.10cr have no `minimumSystemVersion`. A paused rollout adds `"paused": true` and `heldVersion` (see Releasing and pausing, below).

**A release this Mac can't run is not an update.** A newer version is offered only when this Mac meets its minimum macOS: for Local, the `<!-- minimum-macos: X -->` marker that `release.sh` ends every release's notes with (§9, step 17), which GitHub doesn't render; for Cloud, the manifest's `minimumSystemVersion`. Both are read from the built app's `LSMinimumSystemVersion`. Offering one the Mac doesn't meet would replace a working app with one that won't open, so the check returns `needsNewerMacOS` instead: the launch check says nothing, and **Check for Updates…** says which macOS the new version needs and that the installed one is the newest this Mac can run. A release without the marker, from before it existed, counts as running on any macOS this build does. `release.sh` never prunes the newest release for each older minimum macOS (step 20), so that last version stays downloadable.

### SelfUpdater — installing an update

**Update and Relaunch** replaces the running app in place, with no feed or key beyond what a release already publishes: trust rests on the Developer ID signature that the DMG and the app inside it already carry. The DMG's signature is checked before `hdiutil` mounts it. The app inside must then have this build's bundle identifier, a valid signature from team `T9RLNAXPWU`, a version newer than the installed one, a minimum macOS this Mac meets, and a slice for this processor. The version is read from the app that arrived, not from the check that offered it: a release is public moments before its DMG reaches the permalink, which is also cached for a minute, so a download in that gap is an older build and is refused as not yet published.

**One flow, in one place.** `UpdateCoordinator` runs every update, from the check to the relaunch: **Check for Updates…**, the silent check after launch, and Cloud's install at launch. It runs on `SelfUpdater`'s steps (stage, vet, swap), so a release is vetted exactly as the sibling apps vet one; DoublEnder does not use the shared prompt, `SelfUpdateFlow`. It has one phase at a time (idle, checking, downloading, staging, waiting, confirming, committing, relaunching), and asking again while one runs brings its window forward instead of starting a second download.

**Work in progress comes first.** What the app is in the middle of is kept in one place, `AppActivity`: a take until its file is closed, a take about to begin (RECORD pressed while the capture session is being rebuilt), an upload, a crash recovery converting a sidecar, and any dialog of the app's (all of them open through `ModalGate`, so a dialog counts, and an offer that can wait, such as the USB prompt, waits while another dialog is up, §6). The quit intercept reads it too, so whenever a quit would ask, an update is blocked, and an update's own quit never meets the question. The download, the disk image and the copy run only while no take, upload or recovery does, so they never compete with one for the disk or the network; a take that starts meanwhile stops them, and they start again when it is over. Tools run at utility priority, with a deadline and a way to stop them, and the update refuses to start without room for the copy plus the space a WAV take needs to start. The new version replaces the app only when nothing at all is under way, and if the update had to wait for that, it asks first, because a relaunch would clear the confirmation on screen. No updater dialog opens over work in progress: a failure that happens during a take is told once the take is over, once.

**Modals and the main queue.** A modal run loop started inside a main actor task, or inside any block of the main dispatch queue, does not service that queue until it closes: every `DispatchQueue.main.async`, `MainActor.run` and main actor continuation waits. Started from the run loop itself (an event, a timer, `RunLoop.main.perform`), the same modal leaves the queue live. So the updater's dialogs open from the run loop (`ModalGate.runFromRunLoop`), Cloud's launch hands over to the recorder from the run loop (`MainRunLoop`), and the upload never waits for the main queue mid-transfer: progress and bookkeeping are sent there without waiting. Before this, the crash-recovery dialog after Cloud's launch check never heard that its conversion had finished, and "Microphone disconnected" during an upload held the upload until someone clicked OK. The progress window is not modal, for the same reason.

The other side of that: what is sent from the run loop also runs under a modal already up (`MainRunLoop.perform` uses the common modes), so a dialog it opens lands on top of that one. An upload's result ("Uploaded" or "Upload failed") therefore opens through `ModalGate.afterDialogs`, which runs it at once when no dialog is up, and otherwise on a pass of the run loop after the last one closes (and after any that opened meanwhile). The upload's state changes still land at once; only the dialog, and what follows it (the quit that waited for it, the next waiting take), wait. Until 2026-11-18 an upload that ended while "Microphone disconnected" was up, the alert from the very stop that started it, put its result on top of the alert, to be answered before the alert under it.

The recorder's own dialogs follow the same rule. The audio engine tells the recorder that a take has been closed, or that the input has gone, and the recorder answers with a dialog: the saved confirmation, "Microphone disconnected". Those callbacks, and the last step of an upload, go through `MainRunLoop.deliver`, which takes `DispatchQueue.main.async`'s place for a callback that may open a dialog: it runs after everything already on the main queue, from the run loop. The USB offer opens from the run loop too (§6). No audio was ever at risk from the old way, since none of these dialogs can open during a take. What waited, for as long as a guest left one unanswered, was the dashboard, which went on saying "recording" after a microphone disconnect because the state change reaches the heartbeat through the main queue; a take's own hand-off, when "Microphone disconnected" or the USB offer opened between STOP and the file closing; and an upload's result, with the faceplate left on "Uploading…".

One thing leaned on the old behaviour. The check after launch says nothing while the app is busy, and a dialog counts as busy; the USB offer, up at most launches with a USB microphone, used to hold the queue until it was answered, so the check's answer simply arrived afterwards. Now it would arrive under the offer, so the silent offer waits for a dialog to close (`UpdateCoordinator.handle`), and still stays away from a take.

**The install is one step.** `UpdateCommit` is synchronous, so from its first check to the quit there is no suspension and nothing else gets the main thread. In order: nothing is under way; from here no take or dialog may start; the staged copy is vetted again, strict signature included, because it may have waited through a long take in a temporary folder any process of this user can write to; the app at the target path is still the running one (same file, by device and inode), so a copy moved or replaced meanwhile is never swapped out; the previous version is put on probation, and if its record cannot be saved (a full disk, say) nothing is replaced, since a swap with no probation would leave nothing to go back to; the relaunch helper is started; then `renamex_np(RENAME_SWAP)` exchanges the staged copy and the installed app, in one step; the previous version, now where the staged copy was, moves out of the temporary folder (below); and the app quits. The exchange happens in the app's own process, because macOS lets an app change one signed by its own team without the App Management permission. If the helper cannot be started, nothing is replaced; if the swap fails, the helper and probation are undone. Any failure leaves the installed app whole and offers the DMG.

**The relaunch helper** is a small `sh` process. It waits for the app's PID to go, so two recorders never hold the input at once, and ends it after ten seconds if it is stuck quitting. Then it opens the new copy. It never touches the bundle: after the app has quit, macOS would no longer hold the app responsible for a change to it. For a copy moved to Applications it also ejects the disk image the old copy ran from, once the new one is open.

**A new version is on probation until it stays up.** Before it replaces anything, a staged copy whose `Info.plist` has `UpdateSelfTest` is run with `--selftest`, which exits 0 from the first line of `main`, before AppKit: a library, symbol, slice or signature the Mac rejects fails the update while the old version is still installed. After the swap, the previous version is moved beside `update-state.json` in Application Support, into a folder of its own under `Previous Version.noindex` (`UpdateRollback.keepPrevious`), and the state file says where it is. The swap leaves it in the staging folder, under the per-user temporary folder, which macOS empties of what has gone unused for a few days, and after an install at quit the next launch can be later than that: until 2026-11-18 it stayed there, so a guest who records weekly could start a version that could not stay up with nothing left to go back to. The move is a rename on the same volume, never a copy; an app on another volume, which cannot be renamed into Application Support, keeps its previous version where the swap left it, as does any copy whose record cannot be updated after the move (it is moved back). `.noindex` keeps Spotlight, and so Launch Services, from listing the old copy as an app to open. Until 2026-11-18, too, a record that could not be saved (a full disk) let the swap go ahead without probation. The new version counts its starts at the top of `main`; once its recorder has been on screen for five seconds, or it quits cleanly with the recorder open, it is healthy, and the previous copy is deleted. While it is on probation the helper reopens it each time it dies, up to three times. The third start with no healthy one before it swaps the previous version back in, marks the bad version as skipped (never installed unasked again), and relaunches. A clean quit before the recorder has opened (during Cloud's "Checking for updates…") shows nothing either way: that start is not counted, and the marker the helper watches is removed, so the helper leaves the app closed (`noteCleanQuitBeforeHealthy`). Counted, two such quits cost a good version, and the helper reopened an app the guest had just quit. Health and quits are the copy's own: a second copy of the same version, on a disk image or in another folder, shares the state file and is ignored. Two failed automatic installs of one version rest the automatic attempt for a day, counting only failures that would repeat (a disk image that will not open, a copy that does not start, no room, a refused swap, a download that is not newer than the installed version); a connection that stalled or dropped, or a 5xx from the download server, says nothing about the next launch (`UpdateCoordinator.mayPassByItself`). A run of the app counts a version at most once (`countFailure`), so the rest takes two launches. A failed install at launch is followed within seconds by the attempt behind the recorder, and up to 2.8.5 both counted: one launch in the minute after a release, while the download link still served the version before, rested the automatic install for a day, and every launch in that day showed the guest a prompt. All of this fails open: whatever goes wrong with it, the app starts. A build from before probation existed installs its successor without it, so the protection starts one release after it ships.

**Leftovers.** A quit during a download or a copy stops it and waits up to two seconds for the disk image to come off. A quit while a staged copy waits for its turn deletes the copy. The folders the app stages into are recorded as they are made (a journal beside the update state), and each launch deletes those on it that no running copy holds: a copy locks its staging folder (`InUseLock`, an flock taken with `O_EXLOCK` and `O_CLOEXEC`, which the kernel drops when the process ends) from before it goes on the journal until the folder is deleted or the update is installed, and `UpdateSweep.takeLeftovers` passes over a locked folder and keeps it on the journal for its owner to take off. Two copies share the journal: the installed one and one opened from the disk image, say, which sweeps at launch before it hands off. Until 2026-11-15 the sweep took every folder on the journal, so that second copy deleted the running copy's staged or half-downloaded update, and a download cut short that way counted as a failed install. Scratch folders in the shared temporary folder, where the sibling apps make theirs under the same name, are deleted (their image detached first) only once they are older than this run and older than an hour. So is a copy under `Previous Version.noindex` that no probation names, left by an install that stopped between moving the previous version there and saving the record that says so, once it is an hour old: a copy moved a moment ago by another copy of the app, which has yet to save its record, is left to it.

The prompt offers the DMG from the start when the copy cannot replace itself: a build not signed with the Developer ID (any development build), a read-only or translocated location, a volume that cannot exchange two items in one step (exFAT, a network share), or a copy this user cannot write to. Copies from before this feature still offer the DMG, once. `SelfUpdater.swift` is shared verbatim with the sibling apps, so a fix there is made in every copy.

**Cloud updates before the recorder opens.** A guest usually opens DoublEnder Cloud minutes before a session, so Cloud installs an update without a prompt. This and the rest of the updating below are a host copy's; a guest copy installs nothing by itself ("Host and guest copies", below). `LaunchUpdate` runs from `applicationWillFinishLaunching` in place of `showMainWindow`. Its small window (a line, a bar and **Skip**, with no close button, since closing the only window would quit the app) is on screen before SwiftUI's launch pass. It gives the manifest check 5 seconds and the download, copy and install 45 more, and a connection that goes quiet for 15 seconds is given up. When a newer version is there, this copy can replace itself, and it has not rolled back from that version or failed it twice in the last day for a reason that would repeat, it installs and relaunches with the same coordinator **Check for Updates…** uses. Anything else opens the recorder: up to date, on hold, a Mac below the new version's minimum macOS, a check that failed or ran out of time, a copy that can't replace itself, a failed or slow install, or Skip. After a check that failed or timed out, or an install that failed or ran out of time, the update is finished **behind the recorder**, and installed when the app quits (below). Only what this copy cannot install by itself is still offered in a prompt after launch: a copy that has to be replaced by hand (the DMG), and a version whose automatic install is resting after two real failures. Nothing runs after Skip or when the launch check found nothing. Crash recovery and the pending-upload prompt wait for the recorder, so after a relaunch the new version handles them. Before the recorder is built, the window turns transparent and the recorder waits one idle turn of the run loop, so the change reaches the screen: building the recorder can block the main thread on the microphone prompt, and the launch window shouldn't sit behind it. It turns transparent rather than ordering out, because with no window on screen AppKit counts the last window as closed and this app quits. It is closed once the recorder is up. With no recorder yet, `AppActivity` has nothing to ask the view model, so the quit before a relaunch doesn't build it. Local keeps the prompt.

**Updates behind the recorder** (Cloud). `UpdateCoordinator.startBackgroundUpdate` checks, then downloads and stages while no take, upload, recovery or take about to start is under way (a take that starts stops it, and it starts again afterwards), and keeps the staged copy for the quit (phase `readyAtQuit`). It opens no window and no dialog and never relaunches; a failure says nothing, and only one that would repeat counts towards the day's rest. `applicationWillTerminate` calls `installAtQuit`, which installs the copy as the app quits through `UpdateCommit.liveAtQuit`, whenever a copy waits (`stagedForQuit`) and is not being installed already, whatever the phase: the check every few hours sets `checking` with the copy still held, and until 2026-11-18 a quit during it installed nothing and `cleanUpForQuit` deleted the copy, so the update waited a launch longer. The install is the staged copy vetted again, the app at the path still this one, the previous version on probation, the swap. It asks nothing about work in progress (the quit has asked, and is ending it) and arranges no relaunch (the guest quit). The next launch runs the new version, on probation as after any update; with no relaunch helper, a version that cannot stay up is rolled back on the guest's own third start. A newer version found while one waits replaces it; the same one is not fetched again. **Check for Updates…** with a copy waiting offers to install it now (Not Now keeps it for the quit); asked for while the quiet flow downloads, the quiet flow gives way.

It runs after a launch that could not install (above), and **while the app is open** (`BackgroundUpdateSchedule`): every four hours, and an hour or more after the last check when the Mac wakes (thirty seconds after the wake, once the network is back), checked every fifteen minutes since timers stop while the Mac sleeps. A check that got no answer does not count. A guest who left the app open for days was never updated before.

**A copy that cannot update itself is moved to Applications.** A guest who opens Cloud from its disk image, or from Downloads where Gatekeeper runs it from a read-only copy of its own (App Translocation), has a copy that can never replace itself, and nothing changed until they moved it, which they were never going to do. So before the check, `LaunchUpdate` asks `MoveToApplications` about this copy (a signed release whose obstacle is `readOnlyLocation`):

- **A copy as new already installed** (in `/Applications` or `~/Applications`, a signed release of this app, at this version or newer): it is opened instead, without a question, and this copy quits. It is the same app, and the one that keeps up to date.
- **Otherwise it asks**, once per launch: "Move DoublEnder Cloud to Applications?", saying where it is running from and that in Applications it updates by itself, with **Move to Applications** and **Not Now**. The copy goes to `/Applications` when this user can write there, and to `~/Applications` otherwise, which is made if need be, so no password is ever asked for. An older release already at the destination is replaced. Anything else by that name (a development build, someone else's file) is left alone, and nothing is offered.
- **Moving** copies the app with `ditto` into a folder on the destination's volume, removes the quarantine mark from the copy (it is a copy of the app that is running, which Gatekeeper has already let open; with the mark it would be translocated again), checks it is a signed release of this app at this version, and puts it in place, beside nothing or exchanged in one step with the older copy. None of it touches the running copy, and any failure leaves the destination as it was and says so, and the recorder opens from where it is. A translocated download then goes to the Trash, when macOS says where it is (`SecTranslocateCreateOriginalPathForURL`, looked up at run time because no public header declares it). The relaunch helper opens the new copy once this one has quit, and ejects the disk image after it. Skip is off while the files are copied.
- **Not Now** opens the recorder at once: the check could install nothing from here, and the prompt after launch could only offer a download, which the guest would open from the disk image again.

A move a moment ago (two minutes, `lastMoveToApplications` in defaults) is not offered or handed over again, so a new copy that somehow came up stuck as well cannot hand over in a loop. Local does not ask: its prompt still says to move the copy when an update needs it.

### Host and guest copies

Cloud is used two ways: by a regular host, whose copy should stay installed and up to date, and by a guest who records once and should be left with nothing behind. Since 2.9.0 each copy is one or the other (`CloudSessionMode`, `cloudSessionMode` in defaults), and everything about updates and uninstalling in this chapter follows from it. The code is `GuestUninstall` (in the public tree and built into both apps, though only Cloud ever stores a mode, so Local always reads Host) and `LaunchUpdate.settleWhereItRuns`.

**Choosing.** The first launch asks, before the update check, with a themed card (`CloudSetupPrompt`, run through `ModalGate`): **Guest** (one session; the default, which Return picks) or **Host** (keep and update). Guest comes first and is tinted, because almost everyone who sees the card is a guest seeing it once; the Host card's line says whether the app moves to Applications or stays where it is. Above the question, the card says what the producer can see (`firstLaunchVisibilityNotice`). Host from a disk image or Downloads goes straight into the move to Applications, without the move's own question; Guest opens the recorder where it is, with no check. While the card, or the move's own question, is up, the "Checking for updates…" window is out of sight (`UpdatePanel.setHidden`), though still on screen for SwiftUI's sake, and it comes back only when there is something to check or a move to show. Until 2026-11-19 it animated beside the card, checking nothing, until the guest chose. A copy that hands over to one already installed (above) is a host's without asking. The choice can be changed at any time in Settings, except during a take or an upload. Defaults are per bundle identifier, so every Cloud copy on a Mac shares the one mode.

**An existing host is not asked.** A copy upgrading from before 2.9.0 has no mode stored; it is inferred as Host when it is in an Applications folder and has history there: a move to Applications, a guest name, or an update it has been through (the update state file exists). Only a copy with none of those is asked, as a new one would be. Until 2026-11-19 the update state did not count, so a host who had installed by hand and never typed a name was asked after upgrading.

**What Host does.** Everything above: the install at launch, the updates behind the recorder and while open, Check for Updates…, and the move to Applications.

**What Guest does.**

- **No update is installed by itself.** There is no install at launch, no update behind the recorder, and no Check for Updates… in the menu.
- **A newer version is still told.** After the recorder opens, a guest copy runs the menu's check, silent (`checkForUpdates(silent: true)`): only a newer version says anything, offered once no dialog is up and never over a take, with **Install** where the copy can replace itself and the download where it cannot (a disk image, a translocated copy). A guest who chooses Keep & Quit and opens the app months later hears of the new version at once. Until 2026-11-19 a guest copy never read the manifest, so a kept one stayed on its version for good, and nothing (a new upload key, a changed backend) could reach it.
- **Quitting offers to uninstall** (`offerGuestUninstallIfNeeded`), once, on the last step of a quit the guest asked for: after Stop & Save has closed the file, after an "upload, then quit" has finished, or at once. It is never offered on a logout, restart or shutdown, before the recorder has opened, or while any take is still waiting to upload: that take must be there, with its record in defaults, for the next launch to upload. **Uninstall**, **Uninstall & Get DoublEnder** (which also opens the app page) and **Keep & Quit** (Escape). No button answers Return, so removing the app is never a reflex; until 2026-11-19 Return was Uninstall.

**What uninstalling removes** (`GuestUninstall.perform`), by where the copy runs (`Origin`):

| Where it runs | What goes |
|---|---|
| A folder (`installed`) | The app, to the Trash |
| App Translocation (`translocated`) | The downloaded original, to the Trash; macOS drops the translocated copy when the app exits |
| Its disk image (`diskImage`) | The `.dmg` file to the Trash when its folder is writable, and the volume ejected once the app has exited |

macOS translocates an app opened from a quarantined disk image as well as one in Downloads, so a translocated copy whose original is on a mounted image counts as `diskImage`: the original is on a read-only volume and cannot go to the Trash. `MoveToApplications` decides the same way, so its question says the copy runs from its disk image, the move ejects the image, and nothing is trashed. Until 2026-11-19 both took such a copy for a download: the uninstall tried to trash the app on the volume, told the guest it couldn't, and left the image mounted, and the move tried the same trash quietly and left the image mounted.

Then, once the app is in the Trash, the settings (the defaults domain) and the Application Support folder (the update state, and any version kept for going back) go too, unless another copy of the app is installed in an Applications folder: it shares both, so they stay for it. Recordings on the Desktop are never touched. A trash that fails (a copy in `/Applications` on a standard account) changes nothing else: the guest is told, with **Show in Finder**, and the settings stay, so the next launch is the same copy rather than a new one. Until 2026-11-19 a failed trash went unnoticed, the settings were wiped all the same, and the next launch asked Host or Guest again; and the Application Support folder was never removed.

The disk image is ejected by a small `sh` process started just before the quit, as the relaunch helper is: it waits for the app's PID to go, ends it after ten seconds if it is stuck quitting, and then runs `hdiutil detach`. The app moves its own files to the Trash before it exits, while macOS still holds it responsible for its bundle.

**Releasing and pausing.** The Cloud release checks the DMG that is live before it changes the manifest: it downloads it from its public link, checks it is byte for byte the build, and vets it with `vet-published-dmg`, which is compiled with `SelfUpdater.swift` itself (Developer ID, bundle identifier, newer than the newest version guests may have, both slices, the minimum macOS), and then checks what a client cannot know: the exact version, `LSMinimumSystemVersion` equal to the manifest's, the notarization ticket, and the self-test. A copy already installed vets a download with the `SelfUpdater.swift` it shipped with, not this tree's, so the tool is built and run once more for each different `SelfUpdater.swift` released since the oldest Cloud version guests are expected to have (2.8.4cr; copies before it update through an older flow that the release cannot run). Only then, and no sooner than 65 seconds after the upload finished, is the manifest written and read back: the DMG is served with `max-age=60`, so an edge cache that fetched the previous DMG just before the upload goes on serving it for up to a minute, whichever edge the check reached. The check usually takes most of that already, so the release waits only for the rest. The newest version guests may have is the manifest's `version`, or during a pause its `heldVersion` when that is higher, since copies that installed the paused build are on it and install only a higher one. The link is one object that each release overwrites, and every new guest and any copy one release behind downloads from it, so the release keeps the build it replaces beside it, never public, and a release that stops before the new DMG has passed every check, Ctrl-C included, puts that build back on the link. Until 2026-11-15 a failed check left the refused build there, with the manifest unchanged; the release checked the DMG only with this tree's `SelfUpdater.swift`; the manifest went out as soon as one fetch returned the new DMG, so a copy told about it in the next minute could download the old one, refuse it as not newer and count a failed install; and a release after a pause compared against the manifest's `version`, so a fix numbered at or below the paused build passed and never reached the copies on it. `scripts/cloud-rollout.sh pause` sets `"paused": true`, which copies from 2.8.4cr on read as nothing to install unasked (**Check for Updates…** says the update is on hold); it requires `--previous`, a version lower than the paused build, which it writes as `version` for older copies, since they ignore the key, and it keeps the paused build as `heldVersion`. Until 2026-11-15 `--previous` was optional, and a pause without it left every copy from before 2.8.4cr installing the paused build while the script said "Paused.". `resume` puts the held version back. A pause changes only the manifest: the link still serves the paused build, to new guests and to any copy older than `--previous`. The client never installs an older version, so the way out of a bad release is to pause and ship a higher one.

---

## 9. App Lifecycle and Release Model

### XcodeGen overlay pattern

The public repo contains `project.yml`, which builds the Local (`DoublEnder`) and `DoublEnderTests` targets. The private Cloud overlay (`project.cloud.yml`, gitignored) adds `DoublEnderCloud` and `DoublEnderCloudTests` targets and pulls in Cloud-only source paths and the service-account JSON.

Before any Cloud build, `release_cloud_merged_spec` runs a Ruby one-liner that merges the two YAMLs (`base["targets"].merge(cloud["targets"])`), writes a temporary `.project.merged.yml`, and runs `xcodegen generate`. The merged file is immediately deleted after `xcodegen` exits. The `.xcodeproj` in the repo is always generated from the public `project.yml` only; Cloud-specific project files are never committed.

### Version and build number conventions

```
MARKETING_VERSION: "X.Y.Zlr"     ← user-visible; in CFBundleShortVersionString
CURRENT_PROJECT_VERSION: "N"     ← build number; in CFBundleVersion
```

Version suffix conventions:
- `lr` — Local release
- `cr` — Cloud release

`VersionFormatting.numericVersion` strips the suffix for version comparisons: `"X.Y.Zlr"` → `"X.Y.Z"`. `splitSuffix` splits `"X.Y.Zlr"` → `("X.Y.Z", "lr")` for the on-screen version overlay, where the suffix is displayed in uppercase.

### `release.sh` pipeline

1. **Preflight:** check tools (xcodebuild, xcodegen, hdiutil, gh, git, codesign, xcrun, python3, gcloud), and that `python3` can import `dmgbuild` and also start a subprocess — a Python built against an SDK newer than the running macOS imports dmgbuild, then segfaults on its first subprocess, which is dmgbuild's call to `hdiutil`. Check that the notarytool keychain profile works (`xcrun notarytool history --keychain-profile notarytool`; `NOTARY_PROFILE` overrides the name), so a Mac without it finds out before the build rather than after; if the check fails while the screen is locked, it says so, because notarytool keeps its credentials in the data-protection keychain, which locks with the screen. Check that gcloud can reach the `gs://doublender-downloads` bucket (`gcloud storage buckets describe`): the permalink is written only after the GitHub release is public, and a signed-out gcloud failing there would leave every copy of the app told to update while the update still fetched the previous build. Then the repository: working tree clean; HEAD on `main`, and the branch the push lands on `main` too, since work reaches `main` only when the owner merges it, and a release from a session branch would publish unmerged code as latest (a session branch that tracks `main` would otherwise push its own commits straight onto it); `git fetch --tags` from the tracked remote (the branch's upstream, else `origin`), since the remote's tags are the record and a clone that has not seen a release would otherwise pass (a local tag that disagrees with the remote fails the fetch); tag `vX.Y.Zlr` not already taken; and HEAD contains everything on the remote branch, because the push after the build is a fast-forward or nothing. With the private Cloud overlay present, the overlay's own repo (`decloud`) must also be clean in its tracked files, on `main`, and level with its remote, neither behind nor ahead: the Cloud release builds from those files, and the checks above can't see them. A stale overlay would ship stale Cloud code, and uncommitted or unpushed changes would ship code the overlay's remote doesn't have.
2. **Version ordering:** the new version must not sort below the highest `v*` tag. Publishing a lower version on top of a higher one would leave GitHub serving the older build as latest, and clients already on the newer version, comparing numerically, would read it as older and report themselves up to date. `ALLOW_DOWNGRADE=1` overrides.
3. **Shared files:** `scripts/check-shared.sh` compares every file whose header comment marks it as shared verbatim with the sibling app repos — `tools/dmg/dmg-settings.py`, `tools/dmg/make-background.py`, `DoublEnder/Services/SelfUpdater.swift` and the script itself — with its copies in the sibling app repos checked out beside this one, and a content mismatch fails the release. A sibling that is not checked out is skipped, so a fresh clone passes.
4. **Release notes:** `release-notes/vX.Y.Zlr.md` must exist, unless `--generated-notes` is passed to release without one, so generated notes are a decision rather than a silent default. The notes are read only at the GitHub-release step, after the branch and tag are pushed, and failing there would strand a pushed tag with no release behind it; a missing file is caught here instead, while nothing has been committed, built or pushed. When the private Cloud overlay is present, the Cloud release that follows needs notes too: `DoublEnderCloud/release-notes/vX.Y.Zcr.md` in the overlay, at the same numeric version, holding what differs for Cloud and a pointer to the Local notes. Nothing publishes them, since a Cloud release is only a DMG and a version manifest, so they are the record of what each Cloud build changed; they're checked here because the Cloud step runs after this release is public. `--generated-notes` waives both.
5. **CI:** the run of `.github/workflows/ci.yml` on HEAD must not have failed, read from the GitHub API (`actions/runs?head_sha=`), the newest one if a push and a pull request both ran. A failed run stops the release here, before the tests, the bumps and notarization, so a red CI costs an API call or two rather than a notarization round trip. So does a failed job in a run that is unfinished or was cancelled, and so does GitHub not answering. The release never waits for CI, which can spend hours in GitHub's queue: a run that is queued, in progress, cancelled with nothing failed, or missing gets a warning and the release goes on. So does a run GitHub marked as failed only because it had no runner for a job. A failure that only CI can see, on macOS 15, macOS 26 or Intel, can therefore show up after the release, so the run on `main` is worth a look then. The lookup is by the workflow's path, not its name, because an unfiltered query also returns the Pages deployment run, which can be green on a commit where CI is red. It vouches for the code CI tested, not for the bump commits made later, which CI sees only after the push. `--allow-red-ci` releases past a failure, with a warning that names the commit, the reason and the run.
6. **Tests:** `xcodegen generate`, then `xcodebuild test` on the `DoublEnder` scheme (`-destination 'platform=macOS,arch=arm64'`), with the Xcode on this Mac: the one that builds the release, which CI never runs. A failure prints the test log, restores `DoublEnder.xcodeproj/project.pbxproj` (preflight proved the tree clean, so that discards only what this generate wrote) and stops before the version bump, with nothing committed. `--skip-tests` skips it, for an emergency release only. These are the public tests; the Cloud overlay runs its own in `scripts/verify-cloud.sh`.
7. **Version bump:** rewrite `MARKETING_VERSION` in `project.yml` unless it already matches. Then, always — so a `project.yml` bumped by hand can't leave the docs pointing at the previous release — rewrite the version line in `README.md` and in this document, the DMG filename in `README.md` and `docs/index.html`, and the Download label in `docs/index.html`, failing if a stale DMG filename survives. `xcodegen generate` regenerates `DoublEnder.xcodeproj`, and the changes, if any, are committed as `Bump version to X.Y.Zlr`.
8. **Build number bump:** increment `CURRENT_PROJECT_VERSION` in `project.yml`, regenerate the project, and commit `Bump build number to N`. Both bumps are committed before the build, so a failure at any later step leaves nothing uncommitted to revert; the commits stay local until the tag-and-push step.
9. **Build:** `xcodebuild -configuration Release -derivedDataPath /tmp/doublender_build_{version} -destination 'generic/platform=macOS'`. The `-destination` flag is **load-bearing**: without it xcodebuild auto-selects the first matching destination — `{platform:macOS, arch:arm64}` on an Apple Silicon Mac — and narrows the build to that single arch, silently overriding `ARCHS = "arm64 x86_64"`. That shipped an arm64-only binary for several releases while the README promised Intel support; an Intel Mac cannot launch such a build at all, because Rosetta translates x86_64 to arm64 and never the reverse. `generic` means "Any Mac" and produces the universal binary the build settings already ask for. Both release scripts assert `lipo -archs` contains arm64 **and** x86_64 after building, and fail the release if not.
10. **Codesign:** `codesign --force --options runtime --entitlements … --sign "Developer ID Application: Seven Morris (T9RLNAXPWU)"`, then `codesign --verify --deep --strict`.
11. **Verify version:** `defaults read {APP_PATH}/Contents/Info.plist CFBundleShortVersionString` must match. The built app's `LSMinimumSystemVersion` is read here too, for the notes' footer (step 17); a build without a usable one stops the release before anything leaves the machine.
12. **Notarize app:** zip the app with `ditto -c -k --keepParent`, submit the zip with `xcrun notarytool submit --wait --keychain-profile notarytool`, then run `xcrun stapler staple` and `xcrun stapler validate` on the app itself. Stapling only the DMG would leave the app unstapled once it is dragged out, which is the only form anyone runs, and Gatekeeper would then have to ask Apple on first launch, which needs a network. The ticket covers the app's exact cdhash, so this runs after codesigning and before the app goes into the DMG.
13. **Create DMG:** `dmgbuild -s tools/dmg/dmg-settings.py`, with the background art `tools/dmg/dmg-background-doublender.png`, builds `DoublEnder-vX.Y.Zlr.dmg`: a UDZO image with the volume name "Install DoublEnder" and its installer window laid out — background art with an arrow, the app and an `/Applications` symlink at either end of it, window chrome hidden. dmgbuild writes the `.DS_Store` directly, so a release needs no Finder, no GUI session and no automation permission. It runs under the `python3` that preflight checked, with `/bin` first on its `PATH` so its bare `sync` call can't be shadowed by a personal `~/bin/sync`. A missing background (regenerate it with `tools/dmg/make-background.py`) or a dmgbuild failure fails the release. There is deliberately no fallback to bare `hdiutil`: one added on 2026-09-16 shipped that day's DMGs without their installer window while still reporting a styled one, and a DMG without its window is a failed release, not a degraded one.
14. **Sign and notarize DMG:** `codesign --force --timestamp --sign …` the image itself, then `xcrun notarytool submit --wait --keychain-profile notarytool` + `xcrun stapler staple` on the DMG. An unsigned image reports "no usable signature" to `spctl` even with a valid ticket stapled, so Gatekeeper could never assess the download, however well notarized the app inside it; signing precedes submission, and stapling afterwards leaves the signature intact.
15. **Verify DMG:** mount it (`hdiutil attach -nobrowse`), read the version from the enclosed app, run `xcrun stapler validate` on that copy of the app — the one that ships, not the build product stapled earlier — and look for the `.DS_Store` and `.background.*` that make up the installer window, then unmount. A version mismatch, a missing ticket or a missing layout fails the release.
16. **Tag and push:** `git tag vX.Y.Zlr`, then a single `git push --atomic -u` of branch and tag to the remote resolved in preflight, so they land together or not at all; as two pushes, a refused tag left the release commit on the branch with nothing tagging it. If the push fails, nothing has been published: the local tag is deleted, so a re-run starts clean.
17. **GitHub release:** `gh release create` with the DMG as the release asset and `release-notes/vX.Y.Zlr.md` as the notes. Without that file — possible only under `--generated-notes` — the notes are generated from the subjects of commits since the previous `v*` tag, filtering out version-bump, build-bump and `docs:` commits. Either way the notes end with a footer from step 11: a "Requires macOS X or later." line for people, and `<!-- minimum-macos: X -->`, which GitHub doesn't render and the update check reads (§8), so a Mac below it is told rather than offered a DMG whose app won't open.
18. **GCS permalink:** `gcloud storage cp` to `gs://doublender-downloads/DoublEnder.dmg` with `Cache-Control: public, max-age=60`, then re-assert public-read. The permalink always resolves to the latest build; the in-app update and its Download fallback use this rather than a version-pinned GitHub URL. (Distinct from the Cloud *update manifest* `cloud-latest.json`, which is uploaded with `Cache-Control: no-cache` — update checks must read fresh; the 60-second cap on the DMG merely keeps a just-published build from being masked by an older cached copy.)
19. **Cloud release:** if `project.cloud.yml` is present, run `scripts/release-cloud-from-local.sh`. This publishes DoublEnder Cloud at the same numeric version.
20. **Prune old releases:** keep the 5 most recent GitHub releases tagged `v*`; delete the older release pages and their DMGs with `gh release delete`, but never their git tags. Nor the newest release for each minimum macOS that a later release left behind, read from each release's `minimum-macos` marker: it is the last version a Mac on that macOS can run, and the update check stops there. A release from before the marker carries none and is pruned as before. A release page is a convenience; a tag is the record, and without it a version can't be rebuilt from a clean clone.
21. **Prune old Pages deployments:** run `prune-deployments --keep 10` (mrk's `bin/`), which keeps the ten newest `github-pages` deployments and always the one serving the site, and marks the rest inactive and deletes them via the GitHub API, so the docs site's deployment list doesn't grow unboundedly. Keeping only the newest, as this step once did, deletes the live deployment whenever the one the release's push has just started is still building or has failed. The release is published by then, so a missing tool or a failed prune is reported rather than failing the run.
22. **Clean up:** remove temp build dirs and the DMG, then open the new release page. An `EXIT` trap does the same cleanup when the script stops early, detaching the verification mount first if a failure left it attached; `INT` and `TERM` are trapped too, since zsh does not run an `EXIT` trap on a signal, so Ctrl-C or a closed terminal during the long notarization wait gets the same cleanup.

---

## 10. Known Constraints and Design Decisions

### No sandbox

DoublEnder is unsandboxed. This is a deliberate choice: sandboxing would require either a security-scoped bookmark (complex, requires user interaction to establish) or a save panel to select the output directory. Both would add friction for guests who are asked to "just record and send the file." Unsandboxed, the app writes to the Desktop path (`FileManager.urls(for: .desktopDirectory)`) directly, with no bookmark or panel. macOS still guards the Desktop folder for every app, sandboxed or not (a Files and Folders privacy permission since macOS 10.15), so the first access, normally the launch-time crash-recovery scan, asks the user once. The prompt's explanation is the `NSDesktopFolderUsageDescription` key in Info.plist: "DoublEnder saves recordings to your Desktop and checks it for recordings left by a crash." Up to 2.5.6 the app supplied none, so the prompt gave no reason. `DoublEnder.entitlements` holds two entitlements: `com.apple.security.device.audio-input`, which the hardened runtime requires for microphone access, and `com.apple.security.network.client`, which only a sandboxed app needs. The microphone prompt's text is the `NSMicrophoneUsageDescription` key in Info.plist, not an entitlement. `ENABLE_HARDENED_RUNTIME: YES` is set, so the binary is notarization-eligible.

### No save panel

Files are written to `~/Desktop/DoublEnder_<timestamp>.<ext>` with no user interaction. The timestamp is formatted with `DateFormatter` in `en_US_POSIX` locale (prevents locale-specific AM/PM markers, RTL text, non-Gregorian calendar digits) at millisecond precision (format: `yyyy-MM-dd_HH-mm-ss-SSS`). Millisecond precision shrinks the same-timestamp collision window from 1 second to 1 millisecond; collisions still get `_2`, `_3`, … de-duplication.

The filename prefix is overridable from the settings popover (`filenameBase`), persisted to `UserDefaults` with key `filenameBase`. It is cleared at both `applicationWillTerminate` (clean quit) and `applicationWillFinishLaunching` (next launch, in case the previous session crashed before termination ran). This means the custom prefix is session-scoped: it persists only for the duration of an app session and resets on every launch.

### Mono output

All output is mono. The main file's mix is AVAssetWriter's own: the output settings ask for one channel and the writer downmixes whatever arrives, weighting each channel by its label (§3, "The mono mix"). For a two-channel source with no channel layout or a stereo one, it scales each channel by 0.707 (−3 dB) and sums them. A tone on one channel only lands 3 dB lower in the file, and the same signal on both channels lands 3 dB higher, so a device that duplicates a mono mic onto two channels clips the main file at any peak above −3 dBFS. A device whose channels are labelled discrete gives the file its first channel only. The sidecar and the meter apply the same weights, so the meter shows what the file records; only a channel layout the tests haven't measured can still differ. The rationale for mono: podcast production almost universally uses mono guest stems. Stereo doubles the file size for guests sharing via email or a consumer file service, and a podcast editor will sum to mono anyway. A future format option would not be hard to add, but it is not a current requirement.

### AAC as default format

256 kbps AAC over M4A is transparent quality for voice at a practical file size (~1.9 MB/min at its nominal rate). A 1-hour guest recording is ~115 MB — far above the 20–25 MB attachment limit of most email providers, so it travels by a file-sharing link, but a fraction of the ~520 MB the same hour takes as 24-bit WAV at 48 kHz. The encoder runs inside `AVAssetWriter`; for one mono voice channel its CPU cost is small.

WAV is provided for guests who are instructed specifically to record lossless (producers running a high-quality mix), but it defaults to off because naive guests will record 90-minute WAVs and then struggle to send them. The settings popover shows a format description that explains the tradeoff.

### Why the meter floor is −36 dB

`LevelMeter.dbFloor = -36`. The choice is deliberate: the meter is an activity indicator, not a precision metering tool. The 36 dB range from floor to 0 covers the range that matters for "is audio coming in?": speech at a sensible gain peaks in the top 12 dB or so. Extending the floor to −60 would add 24 dB that shows mostly room noise — lit segments at idle that say nothing useful about the voice. The 1 dB deadzone above `dbMin` in the meter rendering prevents the leftmost segment from staying lit at idle due to ambient noise resting just above the clamped floor.

### The main window is the app's, not SwiftUI's

The recorder window is a `FaceplateWindow`, an `NSWindow` subclass that `AppDelegate` builds and shows in `applicationWillFinishLaunching`, with the faceplate in an `NSHostingView`. SwiftUI keeps the Help window and the menus: the app's body is an empty `Settings` scene that carries the `.commands`, then the Help `Window`.

The window has to be borderless and still become key, so that a click from another app activates the recorder and the keyboard reaches it. SwiftUI can't provide that. Its window class, `SwiftUI.AppKitWindow`, answers false to `canBecomeKey` once the window is borderless, and so does the `.plain` window style added in macOS 15. In a `.plain` window a click makes a text field first responder but typing goes nowhere, and the window has no shadow. No SwiftUI API changes either. `FaceplateWindow` overrides `canBecomeKey` and `canBecomeMain`, as `RecoveryWindow` and `UploadConfirmationWindow` already do.

Up to 2.5.x the recorder was SwiftUI's `WindowGroup` window, made borderless in `applicationDidFinishLaunching` and then re-classed with `object_setClass` to an `NSWindow` subclass that could become key. This section called that safe. It wasn't. The window is a `SwiftUI.AppKitWindow`, not a stock `NSWindow`, and by `applicationDidFinishLaunching` it is already observed: its class is `NSKVONotifying_SwiftUI.AppKitWindow`, with observers from SwiftUI and from AppKit's views on `movableByWindowBackground`, `opaque`, `firstResponder`, `backgroundColor` and more. The swap dropped SwiftUI's overrides (`canBecomeKeyWindow`, `saveFrameUsingName:`, `constrainFrameRect:toScreen:` and `supplementalTargetForAction:sender:` among them) and the notifying setters. An observer registered before the swap heard nothing afterwards, and removing one threw `NSRangeException` ("Cannot remove an observer … because it is not registered as an observer"), the crash dbb549e hit when the swap ran first. The same code replaced SwiftUI's own window delegate, `SwiftUI.AppKitWindowController`, with `AppDelegate`. It also left three bugs. ⌘W did nothing, because AppKit disables File ▸ Close for a window with no close button. File ▸ New Window (⌘N) opened a second faceplate, titled and unconfigured. A Dock click while the recorder was hidden did the same.

Three details keep the app's own window working:

- **SwiftUI's launch pass.** At launch SwiftUI presents the app's first scene if no window is on screen by then. On macOS 26 that includes a `Settings` scene, which shows up as an empty Settings window. So `AppDelegate` puts the recorder on screen in `applicationWillFinishLaunching`: before that pass, and after `eraseSessionDefaults`, since the content view brings up the view model. A window created there but kept hidden doesn't count. Cloud puts `LaunchUpdate`'s window there instead, and the recorder follows once the update check lets it (§8). The empty `Settings` scene comes first so that Help never is, and `CommandGroup(replacing: .appSettings)` removes its Settings… item. `applicationShouldHandleReopen` returns false, so a Dock click brings back the recorder rather than a SwiftUI scene.
- **⌘W.** With no `WindowGroup`, SwiftUI builds no File menu. `CommandGroup(replacing: .saveItem)` supplies Close (⌘W), which sends `performClose` to the key window. Help closes as usual. The recorder overrides `performClose`, since AppKit's version asks the delegate only when the window has a close button, so ⌘W reaches `windowShouldClose`. That calls `NSApp.terminate`, so ⌘W meets the same recording and upload checks as ⌘Q (§5).
- **Frame autosave.** The frame is saved as `NSWindow Frame Faceplate`. SwiftUI saved it under a name made from the root view's type, such as `DoublEnder.ContentView-1-AppWindow-1` or `DoublEnder_Cloud.CloudContentView-1-AppWindow-1`. `FaceplateWindow` reads that name once, when its own is missing, so the first launch after the update opens where the last one left off. Because the window can't be resized, only the position is taken from a saved frame, never the size. A drag moves the window with `setFrameOrigin`, which saves like any other move (see "Moving the window").

The window is `[.borderless, .miniaturizable]`, clear and non-opaque from `init`, so there is no title bar to strip and nothing to flash on first paint. The layer-clearing pass over `NSThemeFrame` that the old code needed goes with it: a borderless window's frame view is `NSNextStepFrame`, with nothing beside the hosting view. The test host (`TestHostApp`) has no app delegate, so a test run never builds the window.

### Close and Minimize

A borderless window has no traffic lights, so the faceplate draws its own Close and Minimize buttons in the plate's top-left corner, where a title bar would put them. `FaceplateWindowControls` sits on top of the `ZStack`, above the plate art, and is shared by the Local and Cloud faceplates. The art is two images in `SharedAssets.xcassets`, `de_close_button` and `de_minimize_button`, cropped to the button's ring so that `windowControlSize` is the button as seen; each image carries its own recessed well, as the LEDs carry their sockets.

- **Close** sends `performClose` to the button's window, as ⌘W does, so it reaches `windowShouldClose` and the same recording and upload checks as ⌘Q (§5). Closing the recorder quits the app.
- **Minimize** sends `performMiniaturize`. AppKit's version flashes the window's minimize button first and beeps when there is none, so `FaceplateWindow` overrides it to call `miniaturize` directly, and Window ▸ Minimize (⌘M) takes the same path. A borderless window ignores `miniaturize` unless its style mask includes `.miniaturizable`, which draws nothing: only `.titled` brings a title bar. A Dock click brings it back: `applicationShouldHandleReopen` calls `FaceplateWindow.bringToFront`, which deminiaturizes the window first, since `makeKeyAndOrderFront` alone leaves a minimized window in the Dock, and since the delegate answers false AppKit restores nothing by itself. So do the floating notices' buttons that open the recorder (OPEN DOUBLENDER on the no-voice notice, and on Cloud the record reminder's RECORD and the input suggestion's SWITCH), through `showRecorder`, and the quit path that keeps a Cloud take uploading, so the guest sees why the app is still open.

While a button is held, its style pushes the cap into the well: a copy of the cap, masked to `windowControlCapFraction` of the diameter, shrinks a little and darkens, with an inner shadow from above that hides the highlight along its top edge. The ring does not move. The art is lit from above, and the shadow follows it. Like the traffic lights, and unlike the rest of the faceplate's buttons, both accept the click that activates the window.

### Moving the window

The faceplate moves its own window. `WindowDragArea`, the layer under the whole `ZStack`, carries a SwiftUI `DragGesture` that calls `setFrameOrigin` to keep the grabbed point under the pointer, reading the pointer from `NSEvent.mouseLocation` in screen coordinates, since the gesture's own translation collapses once the window follows the pointer. The faceplate art, the glow and the screen surface take no clicks, so a drag on the bezel or on the screen between the controls reaches it; the buttons sit above it and keep their clicks. `setFrameOrigin` posts `windowDidMove`, so the frame autosave keeps the position across launches. On macOS 15 and later the layer also accepts the click that activates the window, so a drag works on the first try from another app, as it does on a title bar. The themed dialogs (crash recovery, the save and upload confirmations, and the pending-upload prompt) carry the same layer between their content and their opaque fill, so each can be dragged by its empty area.

`isMovableByWindowBackground` is deliberately off. On macOS 27, AppKit no longer starts a background drag when the view under the click is SwiftUI's `NSHostingView`, which is all AppKit can see of the faceplate. Up to 2.5.5 the window relied on it, so on macOS 27 it could not be moved from where it first opened, the centre of the screen. Other apps hit the same change, and overriding `mouseDownCanMoveWindow` on the hosting view does not bring it back. Where AppKit's drag does still work, the flag is moot once the layer is in: on macOS 26, SwiftUI counts a view with a gesture as solid and leaves AppKit no background to drag. Switching it off leaves one mechanism on every macOS version, which means a drag tested on an older system exercises the same code a macOS 27 user runs.

### Notes metadata not stored in WAV

`AVMutableMetadataItem` with `.commonIdentifierDescription` is written to the `AVAssetWriter.metadata` array. M4A keeps it in the moov atom's metadata. `AVAssetWriter` writing to a WAV container silently drops it — there is no RIFF LIST INFO support in Apple's writer. (Both checked on macOS 26.7: the note's text is in a finished M4A and absent from a finished WAV.) The settings popover shows a warning ("Notes are not stored in WAV files.") when WAV is selected.

### The write-flow indicator

The `WRITING` label in the bottom-right of the viewport goes bright amber when buffers are actively flowing and dims when they stop. It does not track "is the capture session running" (the session's own `isRunning`, which AudioEngine keeps private) — it tracks "did `AVAssetWriterInput.append` return true in the last 150 ms." A capture session that is running but delivering no data (before the first real buffer after a device switch, during an interruption recovery window) correctly shows a dim WRITING label. This makes it a useful diagnostic: if the button is red-orange (recording state) but WRITING is dim for more than a second, something upstream is stalled.

### Session defaults (custom filename) cleared at every launch

`RecorderViewModel.eraseSessionDefaults()` is called from `applicationWillFinishLaunching`, which runs before the VM is initialized. This is earlier than `applicationWillTerminate` (which also clears it on clean quit) and critically runs even after a crash or force-quit where `applicationWillTerminate` never fires. The result: the custom filename prefix from a previous session cannot bleed into the next launch regardless of how the previous session ended.

### What persists across launches

Not everything the app remembers is session-scoped. Each setting was decided on its own:

| Setting | Across launches |
|---|---|
| Output format (`outputFormat`) | Kept, so a guest told to record WAV stays on WAV |
| Filename prefix (`filenameBase`) | Cleared at every launch (above) |
| Notes | Never stored: memory only, so a stale note never reaches a new take |
| Input device | Never stored: each launch picks one (§6) |
| Guest name (Cloud, `lastGuestName`) | Kept, and pre-filled in the name prompt (§8) |
| Cloud switch (Cloud, `cloudUploadEnabled`) | Never stored: on at every launch (§8) |
| Pending upload (Cloud, `pendingUploadURL`) | Kept until the upload succeeds or is skipped (§8) |
| Host or guest (Cloud, `cloudSessionMode`) | Kept; removed with the other settings when a guest copy uninstalls itself (§8) |
| USB first-seen map (`usbDeviceFirstSeenAt`) | Kept, never pruned (§6) |
| Window position | Kept, as `NSWindow Frame Faceplate` |
| Service Monitor log | Never stored: the last 500 lines and the pinned ones, in memory only (§5) |
| Service Monitor text size (`serviceMonitorTextSize`) | Kept (§5); removed with the rest of the domain when a guest copy uninstalls itself |
