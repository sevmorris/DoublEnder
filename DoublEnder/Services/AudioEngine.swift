import Foundation
import AppKit
import AVFoundation
import Combine
import IOKit
import OSLog

private let logger = Logger(subsystem: "io.github.sevmorris.DoublEnder", category: "AudioEngine")

enum RecordingError: LocalizedError {
    case engineNotRunning
    case cannotAddInput
    case writerFailedToStart(String)
    case noActiveRecording
    case writerFinishedWithError(String)

    var errorDescription: String? {
        switch self {
        case .engineNotRunning:
            return "Audio engine is not running. Select an input and try again."
        case .cannotAddInput:
            return "Cannot add audio input to asset writer."
        case .writerFailedToStart(let reason):
            return "AVAssetWriter failed to start: \(reason)"
        case .noActiveRecording:
            return "Stop called without an active recording."
        case .writerFinishedWithError(let reason):
            return "Recording could not be finalized: \(reason)"
        }
    }
}

/// Why the engine ended a take on its own, as a category for diagnostics.
/// The reason text that goes to the user can carry a device's name; this
/// never does, so the Cloud heartbeat reports this instead.
enum CaptureFailure: String {
    /// The input was unplugged or vanished from the device list.
    case inputLost
    /// An interruption lasted past the interruption watchdog's 5 s.
    case interrupted
    /// An interruption ended, but the session did not start again.
    case restartFailed
    /// Buffers stopped arriving for the data-flow watchdog's 3 s.
    case dataStalled
    /// Not one buffer arrived within 5 s of record start.
    case noFirstBuffer
    /// AVCaptureSession reported a runtime error.
    case runtimeError
    /// The writer refused its input, failed to start, or failed appends.
    case writerFailed
    /// The writer fell behind and buffers were dropped.
    case audioDropped
}

extension CaptureFailure {
    /// What happened, in words, for the Service Monitor.
    var serviceDescription: String {
        switch self {
        case .inputLost: return "the input was unplugged or vanished"
        case .interrupted: return "capture was interrupted for more than 5 s"
        case .restartFailed: return "capture did not restart after an interruption"
        case .dataStalled: return "no audio arrived for 3 s"
        case .noFirstBuffer: return "no audio arrived within 5 s of the start"
        case .runtimeError: return "the capture session reported an error"
        case .writerFailed: return "the file writer failed"
        case .audioDropped: return "the file writer fell behind and audio was dropped"
        }
    }
}

/// Hardware mic vs. aggregate/virtual device, decided by CoreAudio
/// transport type rather than fragile name matching.
private enum InputDeviceKind {
    case microphone
    case virtual
}

class AudioEngine: NSObject, ObservableObject {
    @Published var availableInputDevices: [AVCaptureDevice] = []

    @Published var lastError: String?
    /// Current input level in dBFS (`LevelMeter.dbFloor`…0). Peak-hold,
    /// smoothed on writerQueue and published to the UI. Display-only — never
    /// affects recording.
    @Published var meterLevel: Float = LevelMeter.dbFloor
    /// True when the PCM sidecar could not be opened for this recording —
    /// crash recovery is unavailable for the current take. (M4)
    @Published var sidecarUnavailable: Bool = false
    /// True when the active input is delivering a sample rate ≤ 16 kHz,
    /// which typically indicates Bluetooth SCO (8 kHz narrowband) or another
    /// low-quality path. Does not stop recording — surfaces a UI warning. (M5)
    @Published var lowQualityInput: Bool = false

    /// True when the most recent `rebuildSession` call reached a running
    /// AVCaptureSession successfully. The RecorderViewModel derives the
    /// on-screen device label from this — when true, the label shows the
    /// localized name of `selectedInputDeviceID`; when false, it shows
    /// "(no input)" because the session couldn't bind / the device input
    /// couldn't be constructed / startRunning threw.
    ///
    /// Starts `true` so the initial UI (before requestPermissions has
    /// driven the first rebuild) doesn't flash "(no input)". The first
    /// rebuild flips it accordingly.
    @Published var engineHealthy: Bool = true

    /// False when `setDevice` rejected the most recent user pick because
    /// the CoreAudio device has no input streams (output-only device,
    /// disabled aggregate sub-device, etc.). We don't change the system
    /// default and don't rebuild — the previously-bound device stays
    /// active — but the UI label reads "(no input)" so the user knows
    /// their pick can't actually record. `engineHealthy` remains true
    /// because the engine itself is fine; the issue is the user's choice.
    @Published var selectedDeviceUsable: Bool = true

    /// True while `rebuildSession` is executing. The RecorderViewModel
    /// gates RECORD on `!isRebuilding` so a tap during this transient
    /// window can't race a half-built session. Set true at the top of
    /// rebuildSession; set false on every exit path so it accurately
    /// tracks "is the capture session in flux right now."
    @Published var isRebuilding: Bool = false
    /// True when buffers are actively being appended to the writer (within
    /// the last ~150 ms). Drives the on-screen write-flow indicator dot.
    /// Distinct from `isRecording` (record-button state) — this only goes
    /// true when AVAssetWriterInput.append actually returns true.
    @Published var isWritingData: Bool = false
    /// True while AVCaptureSession is interrupted mid-recording — another
    /// app has grabbed the audio hardware. The interruption watchdog will
    /// fail the take if the session doesn't recover within 5 s. Published
    /// so the VM can surface a non-modal warning without stopping the clock.
    @Published var sessionInterrupted: Bool = false
    /// True after the first dropped frame this take — `isReadyForMoreMediaData`
    /// returned false and at least one buffer was discarded. Cleared on
    /// recording start and on stop. Published for the VM warning display.
    @Published var droppedFrameWarning: Bool = false
    /// True after the first sidecar write failure this take, meaning crash
    /// recovery is no longer mirroring audio. Distinct from `sidecarUnavailable`
    /// (which fires when the sidecar can't be opened at record start).
    @Published var sidecarFailedDuringRecording: Bool = false
    /// True once this take's crash backup was deleted to make room on a
    /// nearly full disk (`dropCrashBackup`). Not a fault: nothing is shown
    /// for it. Reset at record start.
    @Published var crashBackupDropped: Bool = false
    /// True while this take is written in fragments, with no sidecar
    /// (`CrashBackup.Kind.fragments`: AAC in DoublEnder Cloud). Set at
    /// record start.
    @Published var writesInFragments: Bool = false
    /// Whether the current or last take has a voice in it. Reset in
    /// `startRecording` and kept after stop, so the VM can report how the take
    /// ended. Updated at most once a second.
    @Published var voiceStatus = VoiceDetector.Status()

    private let aacBitRate: Int = 256_000

    // ── AVCaptureSession capture front end ───────────────────────────────
    // CMSampleBuffers flow straight from AVCaptureAudioDataOutput's delegate
    // into AVAssetWriterInput.append — the same signal path QuickTime uses.
    // No AVAudioEngine, no tap, no AU graph, no per-buffer PCM conversion.
    private var captureSession: AVCaptureSession?
    private var currentInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var isRecording = false

    // ── Writer state ─────────────────────────────────────────────────────
    // The AVAssetWriter is built upfront in startRecording. The
    // AVAssetWriterInput is built on the FIRST CMSampleBuffer arrival in the
    // delegate, using that sample's CMFormatDescription as the
    // `sourceFormatHint`. The hint tells the writer the exact shape of PCM
    // to expect (sample rate, channel count, interleaving, bit depth) and
    // lets it configure any internal transcoding it needs without us doing
    // format guesswork. The first sample's PTS becomes the session's start
    // time, so timestamps are exact CoreMedia values rather than synthesised
    // from a frame counter.
    private var assetWriter: AVAssetWriter?
    private var assetWriterInput: AVAssetWriterInput?
    private var pcmSidecar: PCMSidecar?
    /// The running take's marker, when it is written in fragments
    /// (`TakeInProgress`). Under writerLock.
    private var takeMarker: TakeInProgress?
    /// Output settings (AAC or WAV) chosen at startRecording and consumed
    /// by the delegate when it builds the writer input on first sample.
    /// Cleared on stop / cancel.
    private var pendingOutputSettings: [String: Any]?
    /// Destination URL for the take, set with the writer in startRecording
    /// and cleared with it. Nothing reads it now: the sidecar is created in
    /// startRecording, before the first buffer, not by the delegate.
    private var pendingFileURL: URL?
    private let writerLock = NSLock()
    /// uniqueID → kind, rebuilt on each device refresh so the picker
    /// doesn't re-query CoreAudio on every SwiftUI render.
    private var deviceKindCache: [String: InputDeviceKind] = [:]
    private var consecutiveWriteErrors = 0
    // 3 consecutive drops before failing the take: tens of milliseconds of
    // lost audio, depending on the device's buffer size (30 ms at 10 ms
    // buffers). Lowered from 5 — that much is already audible on a word
    // boundary; failing sooner triggers the sidecar recovery path before more
    // audio is lost.
    private let writeErrorThreshold = 3
    /// Consecutive sample buffers dropped because the writer wasn't ready.
    /// Sustained backpressure means audio is being lost — treat like a
    /// write failure once the threshold is hit.
    private var consecutiveDropCount = 0
    /// True once a dropped-frame warning has been published for the current
    /// take. Prevents re-publishing the same warning on every subsequent drop
    /// in the same run. Protected by writerLock; reset in startRecording.
    private var hasWarnedDroppedFrame = false
    /// True once the delegate has appended at least one sample buffer to
    /// the writer in the current take. stopRecording uses this to
    /// distinguish "writer never started a session" (silent discard,
    /// .success(nil)) from "writer wrote something" (finalize as usual).
    private var didAppendAtLeastOneSample = false
    /// UID of the input device bound when the current take started. Used to
    /// detect unplug mid-recording when refreshDevices runs.
    private var recordingInputDeviceUID: String?
    /// Prevents firing onDisconnectedDuringRecording more than once per take.
    private var disconnectStopPending = false
    /// Prevents duplicate idle input-loss callbacks while CoreAudio churns
    /// through several device-list updates for a single physical unplug.
    private var idleInputLossNotified = false

    // Dedicated serial queue for AVCaptureSession configuration and control.
    // Apple documents startRunning() as blocking and recommends calling it
    // (and all session configuration: beginConfiguration, addInput/Output,
    // commitConfiguration, stopRunning) on a non-main serial queue so the
    // main thread is never blocked during device bring-up or tear-down.
    private let sessionQueue = DispatchQueue(
        label: "io.github.sevmorris.doublender.avcapture",
        qos: .userInitiated
    )
    // Serial queue for all AVAssetWriter / PCMSidecar work. Set as the
    // delegate queue on AVCaptureAudioDataOutput, so every CMSampleBuffer
    // arrives here in serial order — no extra dispatch needed between the
    // delegate, the writer append, and the sidecar mirror.
    private let writerQueue = DispatchQueue(
        label: "io.github.sevmorris.DoublEnder.writer",
        qos: .userInitiated
    )
    /// Exponential smoother for the live peak-hold meter; read/written only on writerQueue.
    private var smoothedPeakLevel: Float = LevelMeter.dbFloor
    /// Listens to the take for a voice; read/written only on writerQueue, like
    /// the status last published from it.
    private var voiceDetector = VoiceDetector()
    private var publishedVoiceStatus = VoiceDetector.Status()
    /// Scheduled "clear write indicator" task; cancelled and re-scheduled on
    /// every successful writer append so isWritingData only flips to false
    /// when buffers stop arriving for 150 ms.
    private var writeIndicatorClearWork: DispatchWorkItem?
    /// Watchdog fired when `AVCaptureSession.wasInterruptedNotification` is not resolved
    /// within 5 s by either `InterruptionEnded` or an incoming sample buffer.
    /// Cancellation points: `captureSessionInterruptionEnded`, first successful
    /// sample in `markDataFlowing`, and all recording-stop/cancel paths.
    private var interruptionWatchdog: DispatchWorkItem?
    /// Watchdog fired when no successful sample buffer arrives within 3 s of
    /// the previous one. Catches "session running but driver stopped
    /// delivering" failures that AVCaptureSession does not surface as an
    /// interruption (USB hub starvation, driver firmware hang, Bluetooth
    /// profile transitions without an interruption notification). Armed by
    /// `armDataFlowWatchdog` on every `markDataFlowing` call and when an
    /// interruption ends with the session running again. Cancelled when an
    /// interruption begins, so the interruption watchdog's 5 s governs, and
    /// in every recording-stop / cancel / teardown path alongside
    /// `interruptionWatchdog`.
    private var dataFlowWatchdog: DispatchWorkItem?
    /// 3 s: how long a running take may go without a successful append.
    private static let dataFlowTimeoutSeconds: TimeInterval = 3
    /// Watchdog fired when the FIRST sample buffer never arrives after record
    /// start (FR-001). The data-flow watchdog above is armed only by a
    /// successful append or by an interruption ending — so a device that
    /// enumerates and reports connected but never delivers a single buffer
    /// (wedged driver, hub power starvation present at start) previously
    /// "recorded" silently forever. Armed once in `startRecording`;
    /// cancelled by the first `markDataFlowing` and by every recording-stop /
    /// cancel / teardown path. Deliberately NOT cancelled on
    /// `captureSessionInterruptionEnded` — a take whose first buffer never
    /// came keeps this deadline whatever the interruption did, and a healthy
    /// restart cancels it via `markDataFlowing` within milliseconds anyway.
    private var firstBufferWatchdog: DispatchWorkItem?
    /// 5 s: the capture session is already running and feeding the level meter
    /// before RECORD is even tappable (`canStartRecording` requires the rebuild
    /// to have completed), so a healthy first buffer lands ~10–20 ms after
    /// `isRecording` flips. The slowest observed cold-USB bring-up is >1 s but
    /// well under 5; this matches the interruption watchdog's hard-failure
    /// patience.
    private static let firstBufferTimeoutSeconds: TimeInterval = 5
    /// Latch preventing duplicate `onDisconnectedDuringRecording` dispatches
    /// when the interruption watchdog, data-flow watchdog, and writer
    /// tear-down race close together. The VM would otherwise see a stacked
    /// stopRecording / alert pair. Reset in `startRecording` for each new take.
    private var didDispatchDisconnect = false
    /// Why the engine ended the current or last take on its own, or nil if
    /// it didn't. Set by the path that wins `dispatchDisconnectIfNeeded`,
    /// reset in `startRecording`. Main thread.
    private(set) var lastCaptureFailure: CaptureFailure?
    /// Interruptions begun during the current or last take. Reset in
    /// `startRecording`. Main thread.
    private(set) var interruptionsThisTake = 0
    /// Format description of the most recent capture buffer, for
    /// diagnostics. Written on `writerQueue`, read on main, both under
    /// `inputFormatLock`; writerQueue's own unlocked comparison is safe
    /// because only writerQueue writes it.
    private var lastInputFormat: CMFormatDescription?
    private let inputFormatLock = NSLock()

    /// Called on the main thread when a device disconnects mid-recording.
    /// The string is a user-facing reason (device name + "disconnected").
    /// RecorderViewModel runs stop / save / fallback from this callback.
    var onDisconnectedDuringRecording: ((String) -> Void)?

    /// Called on the main thread when the bound input vanishes while idle.
    var onActiveInputLostWhileIdle: (() -> Void)?

    /// Called on the main thread when a USB input device appears in the
    /// system while the app is running, during a take as well: the recorder
    /// decides when to offer it. Fires only for genuinely new UIDs;
    /// the engine seeds its known-UID set on its first device refresh, so
    /// the launch-time population does NOT trigger this callback.
    /// RecorderViewModel sets this to offer a "switch input?" prompt.
    var onNewUSBDeviceDetected: ((AVCaptureDevice) -> Void)?

    /// Snapshot of every input device UID present at last `refreshDevices`,
    /// used to diff against the next refresh and detect newly-arrived USB
    /// devices for the hot-plug prompt.
    private var knownInputDeviceUIDs: Set<String> = []
    /// First `refreshDevices` seeds `knownInputDeviceUIDs` without firing
    /// any "new device" callbacks — the launch-time device population is
    /// not a "new" arrival from the user's perspective.
    private var hasSeededKnownDevices = false
    /// Held strong reference to the CoreAudio device-list listener block so
    /// it can be removed in deinit. `AudioObjectAddPropertyListenerBlock`
    /// retains the block too, but we need to pass the same reference back
    /// to `AudioObjectRemovePropertyListenerBlock`.
    private var deviceListBlock: AudioObjectPropertyListenerBlock?

    // ── Service Monitor telemetry ────────────────────────────────────────
    // Added to per buffer on writerQueue, taken whole by `drainTelemetry` on
    // main every few seconds. Both under `telemetryLock`, which nothing else
    // takes and which is held only to add or swap.
    private let telemetryLock = NSLock()
    private var telemetry = TelemetryWindow()

    override init() {
        super.init()
        DiagnosticLogger.shared.log("ENGINE INIT // AVCaptureSession → AVAssetWriter front end", level: .event)
        refreshDevices()
        // Refresh the device list whenever the system wakes or the app comes
        // to front, in case a device that changed while DoublEnder was asleep
        // or in the background went unreported. These overlap the CoreAudio
        // listener below on purpose.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRefreshTrigger),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleRefreshTrigger),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        // Live device-add/remove notifications. Without this, USB devices
        // that appear while the app is foregrounded — and while the engine
        // is running on an unrelated input — go undetected until the next
        // app-activation or wake notification, missing the moment the user
        // expects the new mic to be picked up.
        installDeviceListListener()
    }

    deinit {
        removeDeviceListListener()
    }

    /// Register a CoreAudio listener on the system-wide device list so that
    /// `refreshDevices` runs whenever any audio device is added or removed
    /// anywhere on the system. The listener block dispatches to the main
    /// queue before touching engine state, matching every other entry into
    /// `refreshDevices` (the wake and app-activation observers, and the view
    /// model's own calls).
    private func installDeviceListListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshDevices() }
        }
        deviceListBlock = block
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    private func removeDeviceListListener() {
        guard let block = deviceListBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        deviceListBlock = nil
    }

    @objc private func handleRefreshTrigger() {
        guard !isRecording else { return }
        refreshDevices()
    }

    // MARK: - Capture session lifecycle

    /// The input last asked for with `setDevice`, by UID. Main thread only.
    private var requestedDeviceUID: String?

    /// Builds the session if none is running: on the input last asked for with
    /// `setDevice` while it is connected, otherwise on the system default (no
    /// pick yet, or the pick is gone). TRY AGAIN (`finishReset`) comes here.
    func start() {
        if captureSession?.isRunning == true { return }
        let connected = availableInputDevices.filter(\.isConnected)
        let uid = Self.restartInputUID(requested: requestedDeviceUID,
                                       connected: connected.map(\.uniqueID))
        let device = connected.first { $0.uniqueID == uid }
        rebuildSession(with: device,
                       intendedDeviceID: device.flatMap { audioDeviceID(forUID: $0.uniqueID) })
    }

    /// The input `start()` builds the session on: the one last asked for, when
    /// it is among the connected inputs, or nil for the system default.
    ///
    /// Until 2026-11-15 `setDevice` also made its pick the Mac's system
    /// default input, and `start()` always took the system default, which was
    /// therefore the pick. Moving the system default took a guest already in a
    /// call on a USB mic, with the call app following the default, onto the
    /// built-in mic at every launch. With the default left alone, the pick
    /// has to be remembered here, or TRY AGAIN would rebuild on whatever the
    /// default is while the faceplate still names the pick.
    static func restartInputUID(requested: String?, connected: [String]) -> String? {
        guard let requested, connected.contains(requested) else { return nil }
        return requested
    }

    /// Build (or rebuild) the AVCaptureSession for audio-only capture and
    /// start it running. All AVCaptureSession configuration work (inputs,
    /// outputs, startRunning) runs on `sessionQueue` — Apple documents
    /// startRunning() as blocking and recommends a dedicated serial queue.
    /// @Published state updates always hop back to main.
    ///
    /// `device` nil → use the system default input device (which is what
    /// AVCaptureDevice.default(for: .audio) returns). The app never changes
    /// the system default; it binds the device it is given directly.
    ///
    /// Once the session is running, `intendedDeviceID` (when given) is
    /// resolved back to an AVCaptureDevice and compared with the bound input;
    /// a mismatch publishes `selectedDeviceUsable` false.
    ///
    /// Always called from main; callers rely on `isRebuilding` (set
    /// synchronously before dispatch) and `canStartRecording` to gate
    /// recording attempts while the session is in flux — nothing expects
    /// the session to be running synchronously on return.
    private func rebuildSession(
        with device: AVCaptureDevice? = nil,
        intendedDeviceID: AudioDeviceID? = nil
    ) {
        guard !isRecording else {
            logger.info("Refusing capture session rebuild during active recording")
            return
        }
        // The tests run inside this app. A capture session bound to an input
        // asks for the microphone, and every test build is a new app to
        // privacy settings, so the question came up in front of whoever was
        // working, on every run (RecorderViewModelTests' reset() starts the
        // engine). No test needs a session: none is built.
        guard !AppLauncher.isHostingTests else { return }
        // Set synchronously (called from main) so the UI reflects rebuilding
        // state before the first sessionQueue item runs.
        isRebuilding = true

        sessionQueue.async { [weak self] in
            guard let self else { return }

            // Tear down the prior session before building the new one.
            // setSampleBufferDelegate(nil, ...) first so any in-flight
            // delegate callbacks complete before we drop refs.
            if let prior = self.captureSession {
                self.removeSessionObservers(for: prior)
                prior.stopRunning()
                if let out = self.audioOutput {
                    out.setSampleBufferDelegate(nil, queue: nil)
                }
            }
            self.captureSession = nil
            self.currentInput = nil
            self.audioOutput = nil
            self.writerQueue.sync {
                self.smoothedPeakLevel = LevelMeter.dbFloor
                self.inputFormatLock.lock()
                self.lastInputFormat = nil
                self.inputFormatLock.unlock()
            }
            DispatchQueue.main.async {
                self.meterLevel = LevelMeter.dbFloor
            }

            let target: AVCaptureDevice
            if let device = device {
                target = device
            } else if let def = AVCaptureDevice.default(for: .audio) {
                target = def
            } else {
                let message = "No audio input device available."
                DispatchQueue.main.async {
                    self.lastError = message
                    self.engineHealthy = false
                    self.isRebuilding = false
                }
                return
            }

            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: target)
            } catch {
                logger.error("AVCaptureDeviceInput init failed: \(error.localizedDescription, privacy: .public)")
                DiagnosticLogger.shared.log("HANDSHAKE FAILED // \(target.localizedName): \(error.localizedDescription)", level: .warn, pin: .input)
                DiagnosticLogger.shared.unpin(.inputWarning)
                let message = "Could not bind to the selected input: \(error.localizedDescription)"
                DispatchQueue.main.async {
                    self.lastError = message
                    self.engineHealthy = false
                    self.isRebuilding = false
                }
                return
            }

            let session = AVCaptureSession()
            session.beginConfiguration()

            guard session.canAddInput(input) else {
                session.commitConfiguration()
                let message = "Selected input device could not be added to the session."
                DispatchQueue.main.async {
                    self.lastError = message
                    self.engineHealthy = false
                    self.isRebuilding = false
                }
                return
            }
            session.addInput(input)

            let output = AVCaptureAudioDataOutput()
            // No audioSettings — capture output delivers buffers in the device's
            // native format. The writer accepts whatever the device produces via
            // sourceFormatHint at writer-input creation time (see captureOutput
            // delegate); no per-buffer PCM conversion happens anywhere in the
            // path. Format forcing here was the source of click artifacts in
            // every prior attempt to set audioSettings, regardless of whether
            // interleaved or non-interleaved was specified — the writer's
            // internal transcoder handles any container/codec conversion needed
            // more reliably than a capture-stage conversion ever did.
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                let message = "Could not add audio output to the session."
                DispatchQueue.main.async {
                    self.lastError = message
                    self.engineHealthy = false
                    self.isRebuilding = false
                }
                return
            }
            session.addOutput(output)
            // Delegate runs on writerQueue — the same serial queue stopRecording
            // uses with .sync to drain in-flight callbacks. The writerLock
            // mediates shared state with main-thread callers of startRecording /
            // stopRecording / cancelRecording.
            output.setSampleBufferDelegate(self, queue: self.writerQueue)

            session.commitConfiguration()
            session.startRunning()
            self.installSessionObservers(for: session)

            self.captureSession = session
            self.currentInput = input
            self.audioOutput = output

            // Surface the low-quality-input warning from the device's activeFormat
            // (best guess — the actual CMSampleBuffer rate could differ, but in
            // practice activeFormat reflects what AVCaptureSession will deliver).
            let nativeASBD = CMAudioFormatDescriptionGetStreamBasicDescription(
                target.activeFormat.formatDescription
            )?.pointee
            let nativeSampleRate = nativeASBD?.mSampleRate ?? 48_000
            let isLowQuality = nativeSampleRate <= 16_000
            let bufferFrames = self.audioDeviceID(forUID: target.uniqueID).flatMap { self.bufferFrameSize(for: $0) }
            DiagnosticLogger.shared.log(
                "HANDSHAKE // \(target.localizedName) · \(Int(nativeSampleRate)) Hz · "
                + "\(nativeASBD.map { "\($0.mChannelsPerFrame) ch" } ?? "? ch") · "
                + "buffer \(bufferFrames.map { String(format: "%d fr (%.1f ms)", $0, Double($0) / nativeSampleRate * 1000) } ?? "?")"
                + (session.isRunning ? " · running" : " · SESSION NOT RUNNING"),
                level: session.isRunning ? .event : .warn, pin: .input)
            if isLowQuality {
                DiagnosticLogger.shared.log("LOW-QUALITY INPUT (≤16 kHz, BT SCO?)", level: .warn, pin: .inputWarning)
            } else {
                DiagnosticLogger.shared.unpin(.inputWarning)
            }

            // Verify the session is on the intended device by comparing
            // input.device.uniqueID to the intent. If the caller passed
            // `intendedDeviceID` (the CoreAudio AudioDeviceID), resolve it
            // back to an AVCaptureDevice and compare.
            let silentFallback: Bool
            if let intended = intendedDeviceID,
               let intendedDevice = self.audioCaptureDevice(forCoreAudioID: intended) {
                silentFallback = input.device.uniqueID != intendedDevice.uniqueID
                if silentFallback {
                    logger.warning(
                        "Capture session bound to \(input.device.uniqueID, privacy: .public) but caller wanted \(intendedDevice.uniqueID, privacy: .public)"
                    )
                }
            } else {
                silentFallback = false
            }

            DispatchQueue.main.async {
                self.lowQualityInput = isLowQuality
                self.engineHealthy = true
                self.isRebuilding = false
                if silentFallback {
                    self.selectedDeviceUsable = false
                }
                self.idleInputLossNotified = false
            }
        }
    }

    /// Resolve a CoreAudio AudioDeviceID back to an AVCaptureDevice. Used by
    /// rebuildSession to verify the user's intended pick was honored.
    private func audioCaptureDevice(forCoreAudioID id: AudioDeviceID) -> AVCaptureDevice? {
        var uid: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &uid)
        guard status == noErr, let cf = uid?.takeRetainedValue() else { return nil }
        let uidString = cf as String
        return availableInputDevices.first { $0.uniqueID == uidString }
    }


    /// Called on every successful AVAssetWriterInput.append. Bumps
    /// isWritingData true (if needed) and reschedules the "clear after
    /// 150 ms" task so the indicator stays lit while buffers keep arriving
    /// and goes dark only when the flow actually stops.
    ///
    /// Also cancels the interruption watchdog — a successfully appended
    /// sample proves the session recovered, regardless of whether
    /// `AVCaptureSession.interruptionEndedNotification` fired. Doing this here avoids
    /// scheduling a dedicated main-thread dispatch on every buffer.
    private func markDataFlowing() {
        if interruptionWatchdog != nil {
            interruptionWatchdog?.cancel()
            interruptionWatchdog = nil
            sessionInterrupted = false
        }
        // First successful append — the first-buffer deadline (FR-001) is
        // satisfied for this take.
        if firstBufferWatchdog != nil {
            firstBufferWatchdog?.cancel()
            firstBufferWatchdog = nil
        }
        // Re-arm the data-flow watchdog on every successful buffer.
        armDataFlowWatchdog()
        if !isWritingData { isWritingData = true }
        writeIndicatorClearWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.isWritingData = false
        }
        writeIndicatorClearWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: item)
    }

    /// Give the take a fresh data-flow deadline, replacing any pending one:
    /// if no buffer appends within `dataFlowTimeoutSeconds`, fail the take.
    /// If the driver silently stops delivering (USB hub starvation, firmware
    /// hang, BT profile transition with no interruption signal), this routes
    /// through the same failure path as the interruption watchdog. Main queue
    /// only, like all watchdog state. Armed by every successful append, and
    /// when an interruption ends with the session running again, so a restart
    /// that delivers nothing fails the take too.
    private func armDataFlowWatchdog() {
        dataFlowWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording, !self.disconnectStopPending else { return }
            logger.warning("Data-flow watchdog fired — no buffers for \(Int(Self.dataFlowTimeoutSeconds), privacy: .public) s")
            self.dataFlowWatchdog = nil
            self.disconnectStopPending = true
            self.handleRecordingCaptureFailure(
                reason: "Microphone stopped delivering audio", kind: .dataStalled
            )
        }
        dataFlowWatchdog = watchdog
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.dataFlowTimeoutSeconds,
            execute: watchdog
        )
    }

    func refreshDevices() {
        // Enumerate every audio input device: built-in mics, USB interfaces,
        // aggregates, virtuals. They feed the CADefaultDeviceAggregate
        // filtering and transport-type classification below.
        let discoveredDevices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices
        // Filter out macOS's internal "CADefaultDeviceAggregate-*" devices.
        // These are wrapper aggregates CoreAudio auto-creates around the
        // current system default whenever AUHAL needs to bind via the
        // default-device path. They have user-visible names like
        // "CADefaultDeviceAggregate-84517-1" that mean nothing to the user;
        // picking one is functionally a no-op (it re-points at whatever the
        // real default already is) but visually confusing in the picker.
        let visibleDevices = discoveredDevices.filter {
            !$0.localizedName.hasPrefix("CADefaultDeviceAggregate")
        }
        let previousDevices = self.availableInputDevices
        self.availableInputDevices = visibleDevices
        deviceKindCache = Dictionary(
            uniqueKeysWithValues: visibleDevices.map { ($0.uniqueID, classify($0)) }
        )

        // Diff against the previous device list to detect hot-plug arrivals.
        // The first pass after init seeds the known-set without firing any
        // callbacks — launch-time device population is not a "new arrival"
        // from the user's perspective and is handled by the VM's USB-on-
        // launch policy separately. Subsequent refreshes (from the CoreAudio
        // listener, app activation, system wake, or the view model's own
        // calls) fire onNewUSBDeviceDetected for any USB UID that wasn't there
        // before.
        //
        // Order matters: update `knownInputDeviceUIDs` BEFORE firing the
        // callback. The VM's handler runs an app-modal NSAlert which spins a
        // nested event loop, and any re-entrant refreshDevices that lands
        // during that loop (app activation, another hot-plug) would otherwise
        // see the same UID as "new" again and stack duplicate prompts.
        // Diff against the filtered list — we don't want to fire the
        // hot-plug callback for macOS-internal aggregates appearing
        // (which happens every time CoreAudio rebuilds them under us).
        let currentUIDs = Set(visibleDevices.map { $0.uniqueID })
        if hasSeededKnownDevices {
            let newUIDs = currentUIDs.subtracting(knownInputDeviceUIDs)
            for device in visibleDevices where newUIDs.contains(device.uniqueID) {
                DiagnosticLogger.shared.log("INPUT ARRIVED // \(device.localizedName) (\(deviceKindCache[device.uniqueID].map { "\($0)" } ?? "?"))")
            }
            for device in previousDevices where knownInputDeviceUIDs.contains(device.uniqueID) && !currentUIDs.contains(device.uniqueID) {
                DiagnosticLogger.shared.log("INPUT GONE // \(device.localizedName)", level: .warn)
            }
            knownInputDeviceUIDs = currentUIDs
            // During a take too: the recorder keeps the offer until the take
            // is over. This used to stay quiet during a take, and the device,
            // known from then on, was never offered.
            for uid in newUIDs {
                if let device = visibleDevices.first(where: { $0.uniqueID == uid }),
                   isUSBDevice(device) {
                    onNewUSBDeviceDetected?(device)
                }
            }
        } else {
            hasSeededKnownDevices = true
            knownInputDeviceUIDs = currentUIDs
            DiagnosticLogger.shared.log("INPUTS // \(visibleDevices.count) present: "
                                        + visibleDevices.map(\.localizedName).joined(separator: ", "))
        }

        notifyIfRecordingInputDisconnected()
        notifyIfActiveInputLostWhileIdle()
    }

    /// Poll the bound capture device while recording — CoreAudio device-list
    /// updates can lag behind a physical unplug, but `isConnected` flips promptly.
    func checkRecordingInputHealth() {
        guard isRecording, !disconnectStopPending else { return }
        guard let device = currentInput?.device else {
            triggerRecordingInputDisconnect(reason: "The selected microphone is no longer available")
            return
        }
        let activeUID = recordingInputDeviceUID ?? device.uniqueID
        let name = device.localizedName
        if !device.isConnected {
            triggerRecordingInputDisconnect(reason: "\(name) was disconnected")
            return
        }
        if !availableInputDevices.contains(where: { $0.uniqueID == activeUID && $0.isConnected }) {
            triggerRecordingInputDisconnect(reason: "\(name) was disconnected")
        }
    }

    /// If the active take's input device vanished from the system device
    /// list, ask RecorderViewModel to stop and finalize. Called from
    /// refreshDevices (CoreAudio listener, app activation, wake).
    private func notifyIfRecordingInputDisconnected() {
        guard isRecording, !disconnectStopPending else { return }
        guard let activeUID = recordingInputDeviceUID ?? currentInput?.device.uniqueID else {
            return
        }
        let bound = currentInput?.device
        let name = bound?.localizedName
            ?? availableInputDevices.first(where: { $0.uniqueID == activeUID })?.localizedName
            ?? "The selected microphone"
        let listedAndConnected = availableInputDevices.contains(where: {
            $0.uniqueID == activeUID && $0.isConnected
        })
        let hardwareConnected = bound?.isConnected ?? false
        guard !listedAndConnected || (bound?.uniqueID == activeUID && !hardwareConnected) else {
            return
        }
        triggerRecordingInputDisconnect(reason: "\(name) was disconnected")
    }

    private func triggerRecordingInputDisconnect(reason: String) {
        guard isRecording, !disconnectStopPending else { return }
        disconnectStopPending = true
        logger.warning("Recording input disconnected: \(reason, privacy: .public)")
        handleRecordingCaptureFailure(reason: reason, kind: .inputLost)
    }

    /// How the bound input stands while no take is in progress.
    enum IdleInputCheck: Equatable {
        case usable
        /// It has gone, and the recorder has not been told yet.
        case lost
        /// It has gone, and the recorder knows.
        case stillLost
        /// It went and is back: the session is bound to a device that will
        /// never deliver again, and the one to bind is in the list.
        case returned
    }

    /// `boundConnected` is the bound device object's own word, which never
    /// turns true again once it has been false: a device that is plugged back
    /// in is a new object with the same UID. `listedConnected` says whether
    /// such an object is in the list now.
    static func idleInputCheck(boundConnected: Bool, listedConnected: Bool,
                               lossNotified: Bool, rebuilding: Bool) -> IdleInputCheck {
        if boundConnected && listedConnected { return .usable }
        // A rebuild under way is about to replace the bound input anyway, and
        // whoever asked for it decides what the session ends up on.
        if !boundConnected && listedConnected && !rebuilding { return .returned }
        return lossNotified ? .stillLost : .lost
    }

    /// When idle, rebuild if the bound input is gone so the user isn't left
    /// on a ghost device that can't actually capture.
    private func notifyIfActiveInputLostWhileIdle() {
        guard !isRecording else { return }
        guard let bound = currentInput?.device else { return }
        let uid = bound.uniqueID
        let listed = availableInputDevices.first(where: { $0.uniqueID == uid && $0.isConnected })
        switch Self.idleInputCheck(boundConnected: bound.isConnected, listedConnected: listed != nil,
                                   lossNotified: idleInputLossNotified, rebuilding: isRebuilding) {
        case .usable:
            idleInputLossNotified = false
            return
        case .stillLost:
            return
        case .returned:
            // On a Mac with no other input (a Mac mini, a laptop closed on a
            // display) the recorder had nothing to fall back to, so the
            // selection still names this device. Plugged back in, it showed
            // by name over a session that could not capture, and RECORD
            // failed five seconds in with "The microphone delivered no audio".
            guard let listed else { return }
            logger.info("Bound input is back: rebuilding the session on it")
            setDevice(listed)
            return
        case .lost:
            break
        }
        idleInputLossNotified = true
        logger.warning("Active input lost while idle: \(bound.localizedName, privacy: .public)")
        // From the run loop: the recorder answers with a dialog, which must
        // not hold the main queue while it waits for a click (`MainRunLoop`).
        MainRunLoop.deliver { self.onActiveInputLostWhileIdle?() }
    }

    /// Unified path for disconnect, runtime error, and unrecoverable interruption
    /// during an active take — delegates stop/finalize to RecorderViewModel.
    private func handleRecordingCaptureFailure(reason: String, kind: CaptureFailure) {
        guard isRecording, disconnectStopPending else { return }
        logger.warning("Recording capture failure: \(reason, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            self?.dispatchDisconnectIfNeeded(reason, kind: kind)
        }
    }

    /// Main-thread gate that prevents `onDisconnectedDuringRecording` from
    /// firing twice when the interruption watchdog, data-flow watchdog, and
    /// writer tear-down race close together. Whoever lands here first wins;
    /// later callers see the latch set and bail. The latch is reset in
    /// `startRecording` for each new take. The winner's `kind` is kept in
    /// `lastCaptureFailure`.
    private func dispatchDisconnectIfNeeded(_ reason: String, kind: CaptureFailure) {
        guard !didDispatchDisconnect else { return }
        didDispatchDisconnect = true
        lastCaptureFailure = kind
        DiagnosticLogger.shared.log("CAPTURE FAULT // \(kind.serviceDescription) [\(kind.rawValue)]: \(reason)", level: .warn)
        onDisconnectedDuringRecording?(reason)
    }

    private func installSessionObservers(for session: AVCaptureSession) {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(captureSessionRuntimeError(_:)),
                           name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.addObserver(self, selector: #selector(captureSessionWasInterrupted(_:)),
                           name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(captureSessionInterruptionEnded(_:)),
                           name: AVCaptureSession.interruptionEndedNotification, object: session)
    }

    private func removeSessionObservers(for session: AVCaptureSession) {
        let center = NotificationCenter.default
        center.removeObserver(self, name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.removeObserver(self, name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.removeObserver(self, name: AVCaptureSession.interruptionEndedNotification, object: session)
    }

    @objc private func captureSessionRuntimeError(_ notification: Notification) {
        let err = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
        logger.error("AVCaptureSession runtime error: \(err?.localizedDescription ?? "unknown", privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.isRecording, !self.disconnectStopPending else { return }
            self.disconnectStopPending = true
            self.handleRecordingCaptureFailure(
                reason: err?.localizedDescription ?? "runtime error", kind: .runtimeError
            )
        }
    }

    @objc private func captureSessionWasInterrupted(_ notification: Notification) {
        logger.warning("AVCaptureSession interrupted")
        DiagnosticLogger.shared.log("SESSION INTERRUPTED — watchdog armed (5 s)", level: .warn)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Cancel any stale watchdog from a previous interruption, then arm a
            // new one. If neither InterruptionEnded nor an incoming sample buffer
            // clears the watchdog within 5 s, treat this as a hard device failure —
            // the session is permanently interrupted and the recording would be
            // silent. Brief interruptions (phone call overlay, Siri, etc.) recover
            // before the watchdog fires; only permanent losses trigger the teardown.
            self.interruptionWatchdog?.cancel()
            self.interruptionWatchdog = nil
            guard self.isRecording else { return }
            // This watchdog governs the interruption. No buffers flow during
            // one, so the data-flow watchdog, left armed by the last buffer,
            // would fail the take 3 s after it, before the 5 s allowance is
            // up. It is armed again by the next buffer, or when the
            // interruption ends with the session running.
            self.dataFlowWatchdog?.cancel()
            self.dataFlowWatchdog = nil
            self.sessionInterrupted = true
            self.interruptionsThisTake += 1
            let watchdog = DispatchWorkItem { [weak self] in
                guard let self, self.isRecording, !self.disconnectStopPending else { return }
                logger.warning("Interruption watchdog fired — no recovery after 5 s")
                self.interruptionWatchdog = nil
                self.sessionInterrupted = false
                self.disconnectStopPending = true
                self.handleRecordingCaptureFailure(
                    reason: "Recording stopped: microphone access was interrupted",
                    kind: .interrupted
                )
            }
            self.interruptionWatchdog = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: watchdog)
        }
    }

    @objc private func captureSessionInterruptionEnded(_ notification: Notification) {
        DiagnosticLogger.shared.log("SESSION INTERRUPTION ENDED — watchdog disarmed", level: .event)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Disarm the watchdog before any other work — the interruption resolved.
            self.interruptionWatchdog?.cancel()
            self.interruptionWatchdog = nil
            self.dataFlowWatchdog?.cancel()
            self.dataFlowWatchdog = nil
            self.sessionInterrupted = false
            guard self.isRecording else { return }
            // startRunning() is blocking — dispatch to sessionQueue.
            // Check the result on sessionQueue and hop back to main for
            // any state mutation or failure path call.
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.captureSession?.isRunning == false {
                    self.captureSession?.startRunning()
                }
                let stillDown = self.captureSession?.isRunning == false
                DispatchQueue.main.async {
                    guard !self.disconnectStopPending else { return }
                    if stillDown {
                        self.disconnectStopPending = true
                        self.handleRecordingCaptureFailure(
                            reason: "interruption ended but session did not restart",
                            kind: .restartFailed
                        )
                    } else if self.isRecording {
                        // Running again, but running is not delivering: give
                        // the restart the same deadline as any buffer gets.
                        // Nothing else re-arms the data-flow watchdog until
                        // the next append, and a silent restart has none.
                        self.armDataFlowWatchdog()
                    }
                }
            }
        }
    }

    /// True if `device` is connected via USB transport per CoreAudio.
    /// Hardware mics built into the Mac, Bluetooth headsets, Thunderbolt
    /// interfaces, and aggregate/virtual devices all return false.
    func isUSBDevice(_ device: AVCaptureDevice) -> Bool {
        guard let id = audioDeviceID(forUID: device.uniqueID),
              let transport = transportType(for: id) else {
            return false
        }
        return transport == kAudioDeviceTransportTypeUSB
    }

    /// Currently-present USB input devices, in discovery order.
    func usbInputDevices() -> [AVCaptureDevice] {
        availableInputDevices.filter { isUSBDevice($0) }
    }

    /// `device` as `InputRanking` sees it.
    func inputCandidate(for device: AVCaptureDevice) -> InputCandidate {
        let transport = audioDeviceID(forUID: device.uniqueID).flatMap { transportType(for: $0) }
        return InputCandidate(
            uniqueID: device.uniqueID,
            name: device.localizedName,
            manufacturer: device.manufacturer,
            isUSB: transport == kAudioDeviceTransportTypeUSB,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
        )
    }

    /// True if `device` is the Mac's built-in hardware input per CoreAudio
    /// transport. MacBook built-in mics return true; USB / Bluetooth /
    /// aggregate / virtual devices return false. RecorderViewModel uses
    /// this to know the built-in mic among the inputs a launch may start on
    /// (`InputRanking.startingInput`).
    func isBuiltInDevice(_ device: AVCaptureDevice) -> Bool {
        guard let id = audioDeviceID(forUID: device.uniqueID),
              let transport = transportType(for: id) else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBuiltIn
    }

    /// First built-in hardware input device, or nil on Macs that have none
    /// (Mac mini, Mac Studio, etc.). Returns in discovery order — there is
    /// almost never more than one on a single machine.
    func builtInInputDevice() -> AVCaptureDevice? {
        availableInputDevices.first { isBuiltInDevice($0) }
    }

    /// The Mac's system default input, which its other apps use: read, never
    /// set (`SystemDefaultInputTests`). Nil when there is none.
    func systemDefaultInputUID() -> String? {
        AVCaptureDevice.default(for: .audio)?.uniqueID
    }

    /// True when a laptop's lid is closed, running on external displays. Its
    /// built-in mic is then cut off and records silence, though CoreAudio
    /// still lists it. A Mac with no lid has no `AppleClamshellState`: false.
    static func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                                    kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? Bool) ?? false
    }

    /// Hardware-only input devices in discovery order. Aggregate and virtual
    /// devices (BlackHole, Loopback, etc.) are filtered out — they are never
    /// surfaced in the picker or used as auto-selection fallbacks. Driven by
    /// the cache built in `refreshDevices()`, with a lazy fallback for safety.
    func hardwareInputDevices() -> [AVCaptureDevice] {
        availableInputDevices.filter { device in
            let kind: InputDeviceKind
            if let cached = deviceKindCache[device.uniqueID] {
                kind = cached
            } else {
                kind = classify(device)
                deviceKindCache[device.uniqueID] = kind
            }
            return kind == .microphone
        }
    }

    /// The bound input, as the Cloud heartbeat reports it: transport,
    /// manufacturer, format and channel layout, and a name only where
    /// `SessionDiagnostics` allows one. Nil with no input bound. Main thread.
    func inputDiagnostics() -> SessionDiagnostics.InputInfo? {
        guard let device = currentInput?.device else { return nil }
        let transport = audioDeviceID(forUID: device.uniqueID).flatMap { transportType(for: $0) }
        inputFormatLock.lock()
        let format = lastInputFormat
        inputFormatLock.unlock()
        return SessionDiagnostics.InputInfo(
            transport: transport,
            manufacturer: device.manufacturer,
            name: device.localizedName,
            format: format
        )
    }

    /// The inputs the guest's picker lists, as the Cloud heartbeat reports
    /// them: the bound one marked, and each named by `ref` rather than its
    /// UID. Main thread.
    func inputChoices(ref: (String) -> String) -> [SessionDiagnostics.InputChoice] {
        let bound = currentInput?.device.uniqueID
        return hardwareInputDevices().prefix(SessionDiagnostics.maxInputChoices).map { device in
            SessionDiagnostics.InputChoice(
                ref: ref(device.uniqueID),
                transport: audioDeviceID(forUID: device.uniqueID).flatMap { transportType(for: $0) },
                manufacturer: device.manufacturer,
                name: device.localizedName,
                current: device.uniqueID == bound
            )
        }
    }

    // MARK: - Recording lifecycle

    /// Begin a recording. The AVAssetWriter streams samples directly to
    /// `fileURL` — there is no temp file, no move step on stop. A raw-PCM
    /// crash-recovery sidecar is mirrored alongside it (see `PCMSidecar`).
    /// `format` selects the container/codec; `notes` is written as the
    /// file's description metadata tag.
    ///
    /// The AVAssetWriterInput is NOT created here. It's created in the
    /// captureOutput delegate the moment the first CMSampleBuffer arrives —
    /// that buffer's CMFormatDescription becomes the writer's
    /// `sourceFormatHint`, and its PTS becomes the session's start time.
    /// Deferring input creation eliminates all guessing about what format
    /// the capture session will deliver.
    func startRecording(to fileURL: URL, format: OutputFormat = .aac, notes: String = "") throws {
        guard captureSession?.isRunning == true else {
            throw RecordingError.engineNotRunning
        }

        DispatchQueue.main.async {
            self.droppedFrameWarning = false
        }

        // AVAssetWriter refuses to start if the file already exists.
        if FileManager.default.fileExists(atPath: fileURL.path) {
            logger.warning("Output file already exists — removing: \(fileURL.lastPathComponent, privacy: .public)")
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                throw RecordingError.writerFailedToStart(
                    "Could not remove existing file '\(fileURL.lastPathComponent)': \(error.localizedDescription)"
                )
            }
        }

        let fileType: AVFileType = (format == .aac) ? .m4a : .wav

        // outputSettings — encode/container parameters stored here at record
        // start and consumed in the captureOutput delegate on the first buffer.
        //
        // AAC: mono at 48 kHz, 256 kbps — podcast-grade. Writer downmixes
        //   multi-channel input and resamples to 48 kHz internally. Fixed
        //   rate is intentional: AAC is a delivery format.
        //
        // WAV (LPCM): mono int24. AVSampleRateKey: 48_000 is a placeholder
        //   only: the value used is patched in the first-buffer delegate path
        //   once the device's real rate is known from the CMSampleBuffer
        //   format description. This ensures the WAV is written at the
        //   hardware's native rate rather than always resampling to 48 kHz.
        //   The writer doesn't need the placeholder — on macOS 26.7 it
        //   accepted these settings without a rate — but it is harmless.
        let outputSettings: [String: Any]
        switch format {
        case .aac:
            outputSettings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: aacBitRate,
            ]
        case .wav:
            outputSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,   // placeholder — replaced in captureOutput
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        }

        let writer = try AVAssetWriter(outputURL: fileURL, fileType: fileType)
        let crashBackup = CrashBackup.kind(for: format)
        if crashBackup == .fragments {
            // A fragment every couple of seconds: a crash leaves a file that
            // reads up to the last one (`TakeInProgress`).
            writer.movieFragmentInterval = CrashBackup.fragmentInterval
        }

        // Description metadata (Notes field). M4A honors this in the moov
        // atom; for WAV the writer may drop it depending on the container.
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierDescription
            item.value = trimmedNotes as NSString
            writer.metadata = [item]
        }

        writerLock.lock()
        assetWriter = writer
        assetWriterInput = nil               // built in delegate on first sample
        pendingOutputSettings = outputSettings
        pendingFileURL = fileURL
        consecutiveWriteErrors = 0
        consecutiveDropCount = 0
        didAppendAtLeastOneSample = false
        hasWarnedDroppedFrame = false
        writerLock.unlock()

        // Open the crash-recovery sidecar immediately so even a crash before
        // the first CMSampleBuffer leaves a recoverable artifact on disk. A
        // take written in fragments gets its marker instead (`CrashBackup`).
        let sidecar = crashBackup == .sidecar
            ? PCMSidecar(mainOutput: fileURL, sampleRate: provisionalSidecarSampleRate(), channels: 1)
            : nil
        let marker = crashBackup == .fragments ? TakeInProgress(take: fileURL) : nil
        writerLock.lock()
        pcmSidecar = sidecar
        takeMarker?.finish()
        takeMarker = marker
        writerLock.unlock()

        if crashBackup == .fragments {
            // Without its marker the take still reads after a crash, but
            // nothing would find it at the next launch: no crash recovery.
            if marker == nil {
                logger.warning("TakeInProgress marker failed — a crash would not be recovered at the next launch.")
            }
            DispatchQueue.main.async { self.sidecarUnavailable = marker == nil }
        } else if sidecar == nil {
            logger.warning("PCMSidecar init failed — this recording has no crash-recovery safety net.")
            DispatchQueue.main.async { self.sidecarUnavailable = true }
        } else {
            sidecar?.onFirstWriteFailure = { [weak self] in
                DispatchQueue.main.async { self?.sidecarFailedDuringRecording = true }
            }
            DispatchQueue.main.async { self.sidecarUnavailable = false }
        }

        recordingInputDeviceUID = currentInput?.device.uniqueID
        disconnectStopPending = false
        didDispatchDisconnect = false
        lastCaptureFailure = nil
        interruptionsThisTake = 0
        // A markDataFlowing queued behind the previous take's stopRecording can
        // re-arm the data-flow watchdog after stop cancelled it; cancel all
        // three here so a stale item can never fire into this take.
        dataFlowWatchdog?.cancel()
        dataFlowWatchdog = nil
        interruptionWatchdog?.cancel()
        interruptionWatchdog = nil
        firstBufferWatchdog?.cancel()
        firstBufferWatchdog = nil
        sidecarFailedDuringRecording = false
        crashBackupDropped = false
        writesInFragments = crashBackup == .fragments
        voiceStatus = VoiceDetector.Status()
        writerQueue.async {
            self.voiceDetector = VoiceDetector()
            self.publishedVoiceStatus = VoiceDetector.Status()
        }
        // Nothing adds to it until isRecording is set, just below.
        _ = drainTelemetry()
        isRecording = true

        // FR-001: arm the first-buffer deadline. The data-flow watchdog is
        // armed only by an append or an interruption ending — never at
        // record start — so a device that never delivers buffer one
        // previously "recorded" silence forever with no failure surface.
        // Fires through the same disconnect latch chain as the other two
        // watchdogs; cancelled by the first successful append and by every
        // stop / cancel / teardown path.
        let fbWatchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording, !self.disconnectStopPending,
                  !self.didAppendAtLeastOneSample else { return }
            logger.warning("First-buffer watchdog fired — no audio buffer within \(Int(Self.firstBufferTimeoutSeconds), privacy: .public) s of record start")
            self.firstBufferWatchdog = nil
            self.disconnectStopPending = true
            self.handleRecordingCaptureFailure(
                reason: "The microphone delivered no audio", kind: .noFirstBuffer
            )
        }
        firstBufferWatchdog = fbWatchdog
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.firstBufferTimeoutSeconds,
            execute: fbWatchdog
        )
    }

    /// Delete the running take's crash backup and record on without it, to
    /// make room on a nearly full disk (`DiskSpaceChecker.shouldDropCrashBackup`).
    /// The take's own file is untouched. From here on a crash, or a file that
    /// can't be finished, loses the take: there is nothing to recover it from.
    /// Main thread.
    func dropCrashBackup() {
        guard isRecording, !crashBackupDropped, !writesInFragments else { return }
        crashBackupDropped = true
        logger.info("Disk nearly full: deleting the crash backup and recording on without it.")
        // On writerQueue, so no delegate call still holds the sidecar when it
        // goes: each takes it under writerLock and hands it its buffer before
        // returning. A stop drains writerQueue first, so it finds it gone.
        writerQueue.async {
            self.writerLock.lock()
            let sidecar = self.pcmSidecar
            self.pcmSidecar = nil
            self.writerLock.unlock()
            guard let sidecar else { return }
            // `discard` waits for the writes already queued to it; off
            // writerQueue, so the take's own file never waits on that.
            DispatchQueue.global(qos: .utility).async {
                sidecar.discard()
            }
        }
    }

    /// True while a take is in progress — used by RecorderViewModel.reset()
    /// to abandon stale engine state without deleting recovery files.
    var isRecordingActive: Bool { isRecording }

    /// Drop stale recording state when the UI resets after an error. Closes
    /// the sidecar without deleting it so launch-time recovery still works.
    func abandonStaleRecordingState() {
        guard isRecording else { return }
        isRecording = false
        recordingInputDeviceUID = nil
        disconnectStopPending = false
        interruptionWatchdog?.cancel()
        interruptionWatchdog = nil
        dataFlowWatchdog?.cancel()
        dataFlowWatchdog = nil
        firstBufferWatchdog?.cancel()
        firstBufferWatchdog = nil
        DispatchQueue.main.async {
            self.sessionInterrupted = false
            self.writeIndicatorClearWork?.cancel()
            self.isWritingData = false
            self.sidecarUnavailable = false
            self.droppedFrameWarning = false
        }
        writerQueue.sync {}
        writerLock.lock()
        pcmSidecar?.close()
        assetWriterInput?.markAsFinished()
        if let marker = takeMarker {
            // Written in fragments: the file holds the take, and cancelWriting
            // would delete it. Left as it is, with its marker, for launch-time
            // recovery, as a sidecar is.
            marker.leaveForRecovery()
        } else {
            assetWriter?.cancelWriting()
        }
        takeMarker = nil
        assetWriter = nil
        assetWriterInput = nil
        pcmSidecar = nil
        pendingOutputSettings = nil
        pendingFileURL = nil
        writerLock.unlock()
    }

    /// Best-guess sample rate for the provisional sidecar header, taken from
    /// the bound capture device's active format before the first buffer arrives.
    private func provisionalSidecarSampleRate() -> Double {
        guard let desc = currentInput?.device.activeFormat.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else {
            return 48_000
        }
        return asbd.mSampleRate
    }

    /// Abort the in-progress recording without finalizing. cancelWriting()
    /// deletes the partial output file. Used by the "Quit Without Saving"
    /// confirmation path.
    func cancelRecording(completion: @escaping () -> Void) {
        isRecording = false
        recordingInputDeviceUID = nil
        disconnectStopPending = false
        interruptionWatchdog?.cancel()
        interruptionWatchdog = nil
        dataFlowWatchdog?.cancel()
        dataFlowWatchdog = nil
        firstBufferWatchdog?.cancel()
        firstBufferWatchdog = nil
        DispatchQueue.main.async {
            self.sessionInterrupted = false
            self.sidecarUnavailable = false
            self.writeIndicatorClearWork?.cancel()
            self.isWritingData = false
            self.droppedFrameWarning = false
        }
        // Drain any delegate calls already in flight on writerQueue before
        // isRecording was cleared.
        writerQueue.sync {}

        writerLock.lock()
        let writer = assetWriter
        let input = assetWriterInput
        let sidecar = pcmSidecar
        let marker = takeMarker
        assetWriter = nil
        assetWriterInput = nil
        pcmSidecar = nil
        takeMarker = nil
        pendingOutputSettings = nil
        pendingFileURL = nil
        writerLock.unlock()

        // If the writer never got a session started, calling cancelWriting()
        // is still safe — it just discards the (empty) output file.
        input?.markAsFinished()
        writer?.cancelWriting()
        sidecar?.discard()
        marker?.finish()

        DispatchQueue.main.async {
            completion()
        }
    }

    /// Stop the recording, finalize the writer, and report the resulting
    /// file URL via the completion. Three outcomes are possible:
    ///   • Writer wrote at least one sample → finishWriting, success
    ///   • First sample never arrived → silent discard, success(nil)
    ///   • Writer is in an error state    → failure with reason
    func stopRecording(completion: @escaping (Result<URL?, Error>) -> Void) {
        isRecording = false
        recordingInputDeviceUID = nil
        disconnectStopPending = false
        interruptionWatchdog?.cancel()
        interruptionWatchdog = nil
        dataFlowWatchdog?.cancel()
        dataFlowWatchdog = nil
        firstBufferWatchdog?.cancel()
        firstBufferWatchdog = nil
        DispatchQueue.main.async {
            self.sessionInterrupted = false
            self.sidecarUnavailable = false
            self.writeIndicatorClearWork?.cancel()
            self.isWritingData = false
            self.droppedFrameWarning = false
        }
        // Drain any delegate calls already in flight on writerQueue before
        // isRecording was cleared, so the snapshot we take below sees
        // the writer in its final state.
        writerQueue.sync {}

        writerLock.lock()
        let writer = assetWriter
        let input = assetWriterInput
        let sidecar = pcmSidecar
        let marker = takeMarker
        let didAppend = didAppendAtLeastOneSample
        assetWriter = nil
        assetWriterInput = nil
        pcmSidecar = nil
        takeMarker = nil
        pendingOutputSettings = nil
        pendingFileURL = nil
        writerLock.unlock()

        // Every completion below goes through `MainRunLoop.deliver`, not
        // `DispatchQueue.main.async`: the recorder answers a finished take with
        // a dialog (the saved confirmation, "Microphone disconnected"), and
        // one opened from a block of the main queue holds that queue until
        // someone clicks. It still arrives after everything queued before it.
        guard let writer = writer else {
            sidecar?.close()
            marker?.finish()
            MainRunLoop.deliver {
                completion(.failure(RecordingError.noActiveRecording))
            }
            return
        }

        // No samples ever arrived — first-sample path never ran, no input
        // was added to the writer, no session was started. Cancel the
        // writer (it's still in .unknown), discard the sidecar (if any),
        // return .success(nil) so the VM treats it as "nothing to do".
        if !didAppend || input == nil {
            logger.info("stopRecording with zero samples appended — silently discarding")
            sidecar?.discard()
            writer.cancelWriting()
            marker?.finish()
            MainRunLoop.deliver { completion(.success(nil)) }
            return
        }

        // We have at least one appended sample — finalize normally.
        input?.markAsFinished()
        writer.finishWriting {
            // Read here, where the writer has just finished: only what it
            // said goes to the main thread, not the writer itself.
            let completed = writer.status == .completed
            let outputURL = writer.outputURL
            let reason = writer.error?.localizedDescription ?? "status \(writer.status.rawValue)"
            MainRunLoop.deliver {
                if completed {
                    sidecar?.discard()
                    marker?.finish()
                    completion(.success(outputURL))
                } else if let marker {
                    // Written in fragments: what reached the file reads, all but
                    // the last fragment at most, so that is the take. If none
                    // of it reads, the marker stays for the next launch, which
                    // deletes an empty shell and keeps anything else.
                    if let seconds = TakeInProgress.readableSeconds(of: outputURL), seconds > 0 {
                        marker.finish()
                        DiagnosticLogger.shared.log(
                            "WRITER // could not finish (\(reason)); kept the \(Int(seconds)) s its fragments hold",
                            level: .warn)
                        completion(.success(outputURL))
                    } else {
                        marker.leaveForRecovery()
                        completion(.failure(RecordingError.writerFinishedWithError(reason)))
                    }
                } else {
                    // Kept open, and so locked, for the recovery that follows
                    // (`takeSidecarOfFailedTake`).
                    sidecar?.flush()
                    self.holdSidecarOfFailedTake(sidecar)
                    completion(.failure(RecordingError.writerFinishedWithError(reason)))
                }
            }
        }
    }

    /// The sidecar of the take whose main file just failed to finalize, still
    /// open and so still locked (`PCMSidecar.flush`). Main thread only.
    private var sidecarOfFailedTake: PCMSidecar?

    private func holdSidecarOfFailedTake(_ sidecar: PCMSidecar?) {
        sidecarOfFailedTake?.close()
        sidecarOfFailedTake = sidecar
    }

    /// The failed take's sidecar, for the recorder to recover the take from and
    /// `close` when it is done. Until 2026-11-18 the sidecar was closed here,
    /// which let go of its lock just before the recorder converted it, so
    /// another copy of the app scanning the Desktop could take it for a crash
    /// and recover it as well. Main thread only.
    func takeSidecarOfFailedTake() -> PCMSidecar? {
        defer { sidecarOfFailedTake = nil }
        return sidecarOfFailedTake
    }

    /// Drop a stuck `isRecording` flag when the writer is already gone. After
    /// a writer tear-down the UI may leave `.recording` before the engine flag
    /// clears, which would otherwise block input changes via `setDevice`.
    func clearStaleRecordingSessionIfNeeded() {
        guard isRecording else { return }
        writerLock.lock()
        let writerGone = assetWriter == nil
        writerLock.unlock()
        guard writerGone else { return }
        logger.warning("Clearing stale isRecording flag — writer already gone")
        isRecording = false
        recordingInputDeviceUID = nil
        disconnectStopPending = false
        interruptionWatchdog?.cancel()
        interruptionWatchdog = nil
        dataFlowWatchdog?.cancel()
        dataFlowWatchdog = nil
        firstBufferWatchdog?.cancel()
        firstBufferWatchdog = nil
        DispatchQueue.main.async {
            self.sessionInterrupted = false
            self.writeIndicatorClearWork?.cancel()
            self.isWritingData = false
            self.sidecarUnavailable = false
            self.droppedFrameWarning = false
        }
    }

    func setDevice(_ device: AVCaptureDevice) {
        clearStaleRecordingSessionIfNeeded()
        guard !isRecording else {
            logger.info("Refusing device switch during active recording")
            return
        }
        guard let id = audioDeviceID(forUID: device.uniqueID) else {
            logger.error("Failed to translate device UID to AudioDeviceID: \(device.uniqueID, privacy: .public)")
            return
        }

        // Pre-check: does this device actually have input streams?
        //
        // The old AVAudioEngine code path had AUHAL silently fall back to a
        // previously-bound device when asked to bind to one with no input
        // streams (output-only devices, aggregate devices whose sub-devices
        // have no input, broken virtuals). AVCaptureSession surfaces this
        // more honestly (init AVCaptureDeviceInput throws), but the
        // pre-check is still worth keeping because the error path here is
        // cheaper than tearing down the session to discover the same fact.
        if !deviceHasInputStreams(id) {
            logger.info("Selected device has no input streams — refusing switch: \(device.localizedName, privacy: .public)")
            DiagnosticLogger.shared.log("INPUT REJECTED // \(device.localizedName) has no input streams", level: .warn)
            DispatchQueue.main.async { self.selectedDeviceUsable = false }
            return
        }
        DiagnosticLogger.shared.log("INPUT SELECT // \(device.localizedName) — rebuilding session")
        DispatchQueue.main.async { self.selectedDeviceUsable = true }

        // Rebuild the session bound to the explicit AVCaptureDevice, and
        // remember the pick for `start()`. The Mac's system default input is
        // left alone: it belongs to the guest and to their other apps (a call
        // app following it would otherwise move with every pick, and with the
        // built-in mic chosen at every launch). Until 2026-11-15 this moved it,
        // a leftover of the AVAudioEngine path, which captured through the
        // default. No AUHAL race here — AVCaptureSession's device-binding does
        // not share the AVAudioEngine.connect format-mismatch surface that
        // made the old code path require multi-retry warm-up.
        requestedDeviceUID = device.uniqueID
        rebuildSession(with: device, intendedDeviceID: id)
    }

    /// Resolve an `AVCaptureDevice.uniqueID` to its CoreAudio device ID.
    private func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: CFString = uid as CFString
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                ptr,
                &size,
                &deviceID
            )
        }
        return status == noErr ? deviceID : nil
    }

    /// True when the CoreAudio device has at least one input stream.
    /// Output-only devices, aggregate devices with no input sub-devices,
    /// and broken virtuals return false. Returns true on query failure to
    /// avoid false rejections — better to let AVCaptureSession try and
    /// surface its own error than to block a device because we couldn't
    /// enumerate.
    private func deviceHasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr else {
            logger.warning("Could not query input streams for device \(deviceID, privacy: .public): status \(status, privacy: .public) — assuming usable")
            return true
        }
        let streamCount = Int(dataSize) / MemoryLayout<AudioStreamID>.size
        return streamCount > 0
    }


    /// The device's nominal sample rate, for the Service Monitor.
    private func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    /// The device's input channels, across its input streams, for the
    /// Service Monitor.
    private func inputChannelCount(for deviceID: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// The `inputs` command: every input CoreAudio lists, with its transport,
    /// rate and channels, marking the one bound and the Mac's default. Main
    /// thread.
    func serviceInputLines() -> [DiagnosticLogger.Answer] {
        let devices = availableInputDevices
        let bound = currentInput?.device.uniqueID
        let systemDefault = AVCaptureDevice.default(for: .audio)?.uniqueID
        let lidClosed = Self.isLidClosed()
        var answers = [DiagnosticLogger.Answer.heading("INPUTS · \(devices.count) present")]
        if devices.isEmpty {
            answers.append(.init(text: "none: no input is connected, or microphone access is denied", level: .warn))
        }
        for device in devices {
            let id = audioDeviceID(forUID: device.uniqueID)
            let transport = SessionDiagnostics.transportName(id.flatMap { transportType(for: $0) })
            let rate = id.flatMap { nominalSampleRate(for: $0) }
            let channels = id.flatMap { inputChannelCount(for: $0) }
            let mark = device.uniqueID == bound ? "▶" : " "
            var details = [ServiceFormat.transport(transport),
                           rate.map { String(format: "%g kHz", $0 / 1000) } ?? "? kHz",
                           channels.map { "\($0) ch" } ?? "? ch"]
            if device.uniqueID == systemDefault { details.append("Mac's default") }
            if device.uniqueID == bound { details.append("IN USE") }
            var level = DiagnosticLogger.Level.info
            if let rate, rate <= 16_000 {
                details.append("LOW RATE (Bluetooth call profile?)")
                level = .warn
            }
            if lidClosed, transport == "builtIn" {
                details.append("LID CLOSED, hears nothing")
                level = .warn
            }
            answers.append(.init(text: "\(mark) " + DiagnosticLogger.dotted(device.localizedName, width: 28) + " "
                                 + details.joined(separator: " · "), level: level))
        }
        answers.append(.init(text: "▶ marks the input recording now", level: .system))
        return answers
    }

    /// The device's IO buffer size in frames, for the Service Monitor.
    private func bufferFrameSize(for deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &frames)
        return status == noErr ? frames : nil
    }

    private func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : nil
    }

    /// Only an explicit Aggregate or Virtual transport demotes a device —
    /// anything else (incl. Unknown) stays a microphone so real hardware is
    /// never hidden in the de-emphasized section.
    private func classify(_ device: AVCaptureDevice) -> InputDeviceKind {
        guard let id = audioDeviceID(forUID: device.uniqueID),
              let transport = transportType(for: id) else {
            return .microphone
        }
        switch transport {
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual:
            return .virtual
        default:
            return .microphone
        }
    }
}


// MARK: - AVCaptureAudioDataOutputSampleBufferDelegate


extension AudioEngine: AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Called on `writerQueue` (set via setSampleBufferDelegate). One call
    /// per audio packet from AVCaptureAudioDataOutput. CMSampleBuffers flow
    /// directly into AVAssetWriterInput.append — no PCM conversion, no
    /// AVAudioPCMBuffer intermediate, no AVAudioConverter.
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let mono = PCMSidecar.normalizedMonoFloatSamples(from: sampleBuffer)
        // Live peak-hold meter, always — independent of recording state.
        let peakLinear = updateMeterLevels(from: mono)
        // Keep the input's format for diagnostics. Capture reuses one format
        // description while the format holds, so this locks only on a change.
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer), format !== lastInputFormat {
            inputFormatLock.lock()
            lastInputFormat = format
            inputFormatLock.unlock()
        }

        guard isRecording else { return }

        listenForVoice(in: mono, from: sampleBuffer)
        recordTelemetry(mono, peak: peakLinear, sampleBuffer: sampleBuffer)

        writerLock.lock()
        guard let writer = assetWriter else {
            writerLock.unlock()
            return
        }

        // Read this buffer's sample rate for the sidecar header on every
        // buffer (not just the first). Without this, a mid-session rate
        // change (Bluetooth A2DP↔SCO transition, or another CoreAudio
        // client forcing a rate change) leaves the sidecar header at the
        // original rate while subsequent samples are written at the new
        // rate — the recovered WAV plays at the wrong speed from the
        // transition onward. `PCMSidecar.updateSampleRateIfNeeded` early-
        // exits when the rate is unchanged, so the per-buffer cost is one
        // float compare.
        var sidecarRateUpdate: Double?
        if let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            sidecarRateUpdate = asbd.pointee.mSampleRate
        }

        // First-sample path: now that we know the source format, build the
        // AVAssetWriterInput with `sourceFormatHint`, add it to the writer,
        // and start the writing session. The sidecar rate update above
        // already captured this buffer's rate.
        if assetWriterInput == nil {
            guard let outputSettings = pendingOutputSettings,
                  let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                writerLock.unlock()
                return
            }
            // For WAV (LPCM) output, replace the 48 kHz placeholder with the
            // device's actual sample rate. sidecarRateUpdate already extracted
            // this from the same formatDesc above; fall back to the stored
            // value if the extraction failed (device delivers an exotic format
            // the sidecar normalizer doesn't handle). AAC is untouched — its
            // fixed 48 kHz is intentional for delivery.
            var resolvedSettings = outputSettings
            if let formatID = outputSettings[AVFormatIDKey] as? UInt32,
               formatID == kAudioFormatLinearPCM,
               let actualRate = sidecarRateUpdate {
                resolvedSettings[AVSampleRateKey] = actualRate
            }
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: resolvedSettings,
                sourceFormatHint: formatDesc
            )
            input.expectsMediaDataInRealTime = true

            guard writer.canAdd(input) else {
                tearDownWriterLocked(reason: "AVAssetWriter rejected the configured input", kind: .writerFailed)
                return
            }
            writer.add(input)

            guard writer.startWriting() else {
                let reason = writer.error?.localizedDescription ?? "startWriting failed"
                tearDownWriterLocked(reason: reason, kind: .writerFailed)
                return
            }
            let startTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            writer.startSession(atSourceTime: startTime)
            assetWriterInput = input
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee {
                DiagnosticLogger.shared.log(
                    "WRITER OPEN // first buffer \(Int(asbd.mSampleRate)) Hz · \(asbd.mChannelsPerFrame) ch · "
                    + "\(SessionDiagnostics.sampleFormat(asbd)) · \(CMSampleBufferGetNumSamples(sampleBuffer)) fr/buf",
                    level: .event, pin: .writer)
            }
        }

        guard let input = assetWriterInput else {
            writerLock.unlock()
            return
        }

        guard writer.status == .writing else {
            let reason = writer.error?.localizedDescription ?? "AVAssetWriter status \(writer.status.rawValue)"
            tearDownWriterLocked(reason: reason, kind: .writerFailed)
            return
        }

        // Drop sample on backpressure when the writer ring is briefly
        // closed — but sustained drops mean audio is being lost, so fail
        // the take once the threshold is hit (same as consecutive writes).
        guard input.isReadyForMoreMediaData else {
            consecutiveDropCount += 1
            // Warn the user on the first drop of this take. The latch
            // prevents re-publishing on every subsequent drop in the same run;
            // it is reset in startRecording for the next take.
            telemetryLock.lock()
            telemetry.noteDroppedBuffer()
            telemetryLock.unlock()
            if !hasWarnedDroppedFrame {
                hasWarnedDroppedFrame = true
                DiagnosticLogger.shared.log("WRITER BACKPRESSURE — buffer dropped", level: .warn)
                DispatchQueue.main.async { [weak self] in self?.droppedFrameWarning = true }
            }
            if consecutiveDropCount >= writeErrorThreshold {
                tearDownWriterLocked(
                    reason: "Recording stopped: disk or encoder could not keep up (audio was being dropped)",
                    kind: .audioDropped
                )
            } else {
                writerLock.unlock()
            }
            return
        }

        if input.append(sampleBuffer) {
            didAppendAtLeastOneSample = true
            consecutiveWriteErrors = 0
            consecutiveDropCount = 0
            let sidecar = pcmSidecar
            let rateUpdate = sidecarRateUpdate
            writerLock.unlock()
            if let rate = rateUpdate {
                sidecar?.updateSampleRateIfNeeded(rate)
            }
            sidecar?.append(sampleBuffer: sampleBuffer)
            DispatchQueue.main.async { [weak self] in
                self?.markDataFlowing()
            }
        } else {
            consecutiveWriteErrors += 1
            telemetryLock.lock()
            telemetry.noteFailedWrite()
            telemetryLock.unlock()
            if consecutiveWriteErrors >= writeErrorThreshold {
                let reason = writer.error?.localizedDescription
                    ?? "AVAssetWriter status \(writer.status.rawValue)"
                tearDownWriterLocked(reason: reason, kind: .writerFailed)
            } else {
                writerLock.unlock()
            }
        }
    }

    /// Caller MUST hold writerLock. Clears writer state, cancels the
    /// partial main file, closes the sidecar so the recovery path can pick
    /// it up, ends the recording session, and delegates stop/finalize to
    /// RecorderViewModel (same path as device disconnect). Does not set
    /// lastError — the VM owns the user-facing message via stopRecording.
    private func tearDownWriterLocked(reason: String, kind: CaptureFailure) {
        let writer = assetWriter
        let abortedSidecar = pcmSidecar
        let hadSamples = didAppendAtLeastOneSample
        let plan = WriterTearDown.plan(recording: isRecording, hadSamples: hadSamples, hasWriter: writer != nil)

        if plan == .leaveToStopUnderWay {
            // A stop, a discard or an abandon cleared isRecording after this
            // buffer passed the check at the top of captureOutput, and waits
            // on writerQueue to take the writer as it is. Left to it: it
            // finishes the take, or keeps what the file or sidecar holds.
            // Until 2026-12-16 this cancelled the writer, which deletes the
            // file, and a take written in fragments, with no sidecar, was lost.
            logger.error("AVAssetWriter error as the take stopped — left to the stop: \(reason, privacy: .public)")
            writerLock.unlock()
            return
        }

        isRecording = false
        recordingInputDeviceUID = nil
        disconnectStopPending = true

        // Writer still has captured samples — leave refs intact so
        // stopRecording can finalize rather than losing the main file.
        if plan == .finishInStop {
            consecutiveWriteErrors = 0
            consecutiveDropCount = 0
            writerLock.unlock()
            logger.error("AVAssetWriter error — deferring finalize to stopRecording: \(reason, privacy: .public)")
            DispatchQueue.main.async {
                self.interruptionWatchdog?.cancel()
                self.interruptionWatchdog = nil
                self.dataFlowWatchdog?.cancel()
                self.dataFlowWatchdog = nil
                self.firstBufferWatchdog?.cancel()
                self.firstBufferWatchdog = nil
                self.sessionInterrupted = false
                self.droppedFrameWarning = false
                self.writeIndicatorClearWork?.cancel()
                self.isWritingData = false
                self.dispatchDisconnectIfNeeded("Recording stopped: \(reason)", kind: kind)
            }
            return
        }

        let abortedMarker = takeMarker
        assetWriter = nil
        assetWriterInput = nil
        pcmSidecar = nil
        takeMarker = nil
        pendingOutputSettings = nil
        pendingFileURL = nil
        consecutiveWriteErrors = 0
        consecutiveDropCount = 0
        hasWarnedDroppedFrame = false
        writerLock.unlock()

        logger.error("AVAssetWriter tear-down: \(reason, privacy: .public)")
        abortedSidecar?.close()
        writer?.cancelWriting()
        // No audio reached the file (a take with some waits for stopRecording,
        // above), and cancelWriting has deleted it.
        abortedMarker?.finish()
        DispatchQueue.main.async {
            self.interruptionWatchdog?.cancel()
            self.interruptionWatchdog = nil
            self.dataFlowWatchdog?.cancel()
            self.dataFlowWatchdog = nil
            self.firstBufferWatchdog?.cancel()
            self.firstBufferWatchdog = nil
            self.sessionInterrupted = false
            self.droppedFrameWarning = false
            self.writeIndicatorClearWork?.cancel()
            self.isWritingData = false
            self.dispatchDisconnectIfNeeded("Recording stopped: \(reason)", kind: kind)
        }
    }

    /// Clear a published engine error without touching capture state.
    func clearLastError() {
        DispatchQueue.main.async { self.lastError = nil }
    }

    /// Peak-hold level from a buffer's mono mix, published to the UI.
    ///
    /// The mix is `PCMSidecar.normalizedMonoFloatSamples`, the mix the sidecar
    /// records, which is the writer's own mix of the main file for every channel
    /// layout whose writer mix has been measured, so the meter shows the level
    /// the file records. Other layouts can differ (see that function). Nil, for
    /// an unsupported PCM format, reads as silence.
    /// Returns the buffer's peak, linear, for the Service Monitor.
    @discardableResult
    private func updateMeterLevels(from mono: [Float]?) -> Float {
        let peakLinear = mono.map { LevelMeter.peakLinear(in: $0) } ?? 0
        let instantDb = LevelMeter.clampedDisplayDB(fromLinear: peakLinear)
        let coef = instantDb > smoothedPeakLevel ? LevelMeter.peakAttack : LevelMeter.peakRelease
        smoothedPeakLevel += coef * (instantDb - smoothedPeakLevel)
        let level = smoothedPeakLevel
        DispatchQueue.main.async { [weak self] in
            self?.meterLevel = level
        }
        return peakLinear
    }

    /// Service Monitor, per buffer on writerQueue: adds the buffer to
    /// `telemetry` (one vDSP pass, the peak being the meter's). The line is
    /// the view model's, every 5 s (`drainTelemetry`).
    private func recordTelemetry(_ mono: [Float]?, peak: Float, sampleBuffer: CMSampleBuffer) {
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let rate = CMSampleBufferGetFormatDescription(sampleBuffer)
            .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mSampleRate } ?? 0
        let seconds = rate > 0 ? Double(frames) / rate : 0
        telemetryLock.lock()
        telemetry.add(frames: frames, seconds: seconds, mono: mono, peak: peak)
        telemetryLock.unlock()
    }

    /// What the take's buffers held since the last call, and a fresh window
    /// for the next. Any thread; the view model calls it every 5 s.
    func drainTelemetry() -> TelemetryWindow {
        telemetryLock.lock()
        defer { telemetryLock.unlock() }
        let window = telemetry
        telemetry = TelemetryWindow()
        return window
    }

    /// Feeds the take's mono mix to the voice detector. Display-only, like the
    /// meter. An unsupported PCM format feeds it nothing, so its clock stops
    /// rather than reporting a voice missing from audio it never heard.
    private func listenForVoice(in mono: [Float]?, from sampleBuffer: CMSampleBuffer) {
        guard let mono,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return }
        voiceDetector.process(mono, sampleRate: asbd.pointee.mSampleRate)
        let status = voiceDetector.status
        guard status != publishedVoiceStatus else { return }
        publishedVoiceStatus = status
        DispatchQueue.main.async { [weak self] in
            self?.voiceStatus = status
        }
    }
}

/// What a failed writer does with the take (`AudioEngine.tearDownWriterLocked`),
/// decided apart from the engine so tests can check it.
enum WriterTearDown: Equatable {
    /// Nothing: a stop is under way and takes the writer as it is.
    case leaveToStopUnderWay
    /// The writer has audio: kept for the recorder's stop to finish.
    case finishInStop
    /// No audio reached the file: the writer is cancelled, which deletes it.
    case cancelNow

    /// `recording` is the engine's flag as the writer failed: false only when
    /// a stop, a discard or an abandon has just cleared it, since a buffer
    /// reaches the writer only while it is set.
    static func plan(recording: Bool, hadSamples: Bool, hasWriter: Bool) -> WriterTearDown {
        guard recording else { return .leaveToStopUnderWay }
        return hadSamples && hasWriter ? .finishInStop : .cancelNow
    }
}
