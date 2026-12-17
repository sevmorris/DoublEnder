import Foundation
import Combine
import AVFoundation
import AppKit
import OSLog

private let logger = Logger(subsystem: "io.github.sevmorris.DoublEnder", category: "RecorderViewModel")

enum AppState {
    case selectingMic
    case ready
    case recording
    #if GCS_ENABLED
    case uploading
    /// Terminal upload failure after automatic retries were exhausted.
    /// Carries the saved local file so the user can retry just the upload.
    case uploadFailed(URL)
    #endif
    case error(String)
}

extension AppState {
    /// The state's name without its payload, for diagnostics: an error's
    /// message can name a device, and a failed upload's file a guest.
    var diagnosticName: String {
        switch self {
        case .selectingMic: return "selectingMic"
        case .ready: return "ready"
        case .recording: return "recording"
        #if GCS_ENABLED
        case .uploading: return "uploading"
        case .uploadFailed: return "uploadFailed"
        #endif
        case .error: return "error"
        }
    }

    /// The state's name in words, for the Service Monitor. Not
    /// `diagnosticName`, which the heartbeat sends and the dashboard reads.
    var serviceName: String {
        switch self {
        case .selectingMic: return "SELECTING MIC"
        case .ready: return "READY"
        case .recording: return "RECORDING"
        #if GCS_ENABLED
        case .uploading: return "UPLOADING"
        case .uploadFailed: return "UPLOAD FAILED"
        #endif
        case .error: return "ERROR"
        }
    }
}

/// User-selectable output format. The picker in the settings popover binds
/// to this; AudioEngine consumes it when starting a recording.
enum OutputFormat: String, CaseIterable, Identifiable {
    case aac
    case wav

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .aac: return "m4a"
        case .wav: return "wav"
        }
    }

    var displayName: String {
        switch self {
        case .aac: return "AAC / M4A (256 kbps)"
        case .wav: return "WAV (Uncompressed)"
        }
    }
}

class RecorderViewModel: ObservableObject {
    /// Shared instance — AppDelegate needs access for quit-intercept and
    /// crash-recovery, and we want a single source of truth across the
    /// content view and the menubar commands.
    static let shared = RecorderViewModel()

    private static let filenameBaseKey = "filenameBase"
    private static let outputFormatKey = "outputFormat"
    private static let lastGuestNameKey = "lastGuestName"
    /// Legacy keys from the auto-record countdown shipped in 2.4.0–2.4.1 and
    /// withdrawn in 2.5.0. The guest name is migrated because it is the one
    /// piece worth keeping; the other two are only removed, so a stored value
    /// cannot linger on installs that set them.
    private static let legacyAutoRecordNameKey = "autoRecordGuestName"
    private static let legacyAutoRecordEnabledKey = "autoRecordEnabled"
    private static let legacyAutoRecordNoticeKey = "autoRecordNoticeShown"
    /// UID → first-seen timestamp (seconds since 1970) for every USB device
    /// the app has ever observed. Used at launch to break ties when multiple
    /// USB devices are present — the device with the most recent timestamp
    /// wins, capturing "I just plugged this in" intent. Entries are never
    /// pruned (UIDs are stable per physical device, so the map is bounded
    /// by the user's actual hardware history).
    private static let usbFirstSeenKey = "usbDeviceFirstSeenAt"
    #if GCS_ENABLED
    /// Legacy key: 2.1.0 persisted the cloud on/off preference here. Cloud is
    /// now always on at launch and the switch is session-scoped, so this key is
    /// never read — only removed, to clear it from installs that set it.
    private static let legacyCloudEnabledKey = "cloudUploadEnabled"
    #endif

    @Published var state: AppState = .selectingMic
    @Published var recordingTime: TimeInterval = 0
    /// Current input level in dBFS (peak-hold), forwarded from AudioEngine for the viewport meter.
    @Published var meterLevel: Float = LevelMeter.dbFloor
    /// True when buffers are actively being appended to the writer.
    /// Drives the on-screen write-flow indicator dot. Forwarded from
    /// AudioEngine.isWritingData.
    @Published var isWritingData: Bool = false

    /// Localized device name shown below the meter. Derived from
    /// `selectedInputDeviceID` (user intent — completely reliable text from
    /// AVCaptureDevice.localizedName) gated on `audioEngine.engineHealthy`
    /// (the engine reached .start without throwing). When the engine
    /// failed to bind / had no usable format / threw during connect, the
    /// label shows "(no input)" so the user knows their pick didn't take.
    ///
    /// Computed rather than stored because there is no single AudioEngine
    /// event that can reliably produce a name string — several rebuild paths
    /// exit early without ever reaching a "publish a name" line. Driving the
    /// label from intent + health makes it impossible for any code path to
    /// leave the label stale: any change to `selectedInputDeviceID`,
    /// `availableInputDevices`, or `audioEngine.engineHealthy` triggers
    /// `objectWillChange` and the view re-evaluates this property.
    var boundInputDeviceName: String? {
        guard let device = audioEngine.availableInputDevices
            .first(where: { $0.uniqueID == selectedInputDeviceID })
        else {
            return nil  // SwiftUI shows "—" via the ?? fallback
        }
        // Two independent reasons the label shows "(no input)":
        //   1. The picked device has no input streams — setDevice rejected
        //      it pre-switch so the session was never rebuilt for it. The
        //      previously-bound device is still active.
        //   2. The engine itself failed to build/start (rebuild error path).
        if !audioEngine.selectedDeviceUsable { return "(no input)" }
        return audioEngine.engineHealthy ? device.localizedName : "(no input)"
    }
    #if GCS_ENABLED
    @Published var uploadProgress: Double = 0
    /// Why the current or last upload's latest attempt failed, as its
    /// diagnostics category and HTTP status ("network:-1009", "server 403"),
    /// for the heartbeat. Cleared when an upload starts and when one succeeds.
    private var lastUploadError: String?
    /// How the latest upload ended, for the heartbeat; nil while one runs and
    /// from the next take on.
    private var lastUploadResult: SessionDiagnostics.UploadResult?
    /// The producer's reminder to record that the guest hasn't answered with a
    /// take or NOT YET: its command's id. The next take answers it, from the
    /// reminder's RECORD or the faceplate's.
    private var pendingReminder: String?
    /// RECORD on the producer's reminder, for the faceplate to start the take
    /// as PRESS TO RECORD does. Main thread.
    let recordRequests = PassthroughSubject<Void, Never>()
    /// What the dashboard calls each input this launch has reported.
    private var inputRefs = InputRefs()
    /// The producer's suggested input that the guest hasn't answered: its
    /// command's id. A take starting first answers it.
    private var pendingInputSuggestion: String?
    #endif

    @Published var selectedInputDeviceID: String = "" {
        didSet {
            if isCurrentlyRecording {
                if suppressDeviceSelectionRevert { return }
                if selectedInputDeviceID != oldValue {
                    suppressDeviceSelectionRevert = true
                    selectedInputDeviceID = oldValue
                    suppressDeviceSelectionRevert = false
                }
                return
            }
            audioEngine.clearStaleRecordingSessionIfNeeded()
            if let device = availableInputDevices.first(where: { $0.uniqueID == selectedInputDeviceID }) {
                audioEngine.setDevice(device)
            }
        }
    }

    // MARK: - Settings (driven by the gear popover)

    /// Optional override for the filename prefix. The timestamp is always
    /// appended; an empty string falls back to `defaultRecordingPrefix`.
    @Published var filenameBase: String = "" {
        didSet { defaults.set(filenameBase, forKey: Self.filenameBaseKey) }
    }

    /// Default filename prefix used when `filenameBase` is empty. Read from
    /// the bundle's `DefaultRecordingPrefix` Info.plist key (set per target
    /// via the `DEFAULT_RECORDING_PREFIX` build setting). Falls back to
    /// "DoublEnder" for any build that doesn't supply the key.
    static var defaultRecordingPrefix: String {
        guard let value = Bundle.main.infoDictionary?["DefaultRecordingPrefix"] as? String,
              !value.isEmpty else {
            return "DoublEnder"
        }
        return value
    }

    /// Whether the record button should present a pre-recording name prompt
    /// before starting. Cloud sets `REQUIRE_RECORDING_NAME_AT_START` to YES
    /// in project.cloud.yml. Public DoublEnder doesn't declare the Info.plist
    /// key at all, so it reads as falsy here and the prompt code path stays
    /// inert.
    static var requiresRecordingNameAtStart: Bool {
        guard let raw = Bundle.main.infoDictionary?["RequireRecordingNameAtStart"] as? String else {
            return false
        }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes", "true", "1": return true
        default: return false
        }
    }

    /// Whether the pre-recording name prompt should appear. Cloud builds drop
    /// it when cloud features are off: the prompt exists so the producer can
    /// identify the uploaded object, so with no upload it has no purpose and
    /// local-only mode matches DoublEnder Local exactly (timestamped names,
    /// with the Settings prefix still available).
    var shouldPromptForRecordingName: Bool {
        #if GCS_ENABLED
        return Self.requiresRecordingNameAtStart && cloudUploadEnabled
        #else
        return Self.requiresRecordingNameAtStart
        #endif
    }

    /// Sanitize a user-entered string for use as the entire recording
    /// filename (extension excluded). Caller must check the result for
    /// emptiness — sanitization can produce "" from inputs like "/ / /"
    /// or "...", and an empty string is the signal for the caller to keep
    /// the submit gate closed.
    static func sanitizedRecordingName(from raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = String(String.UnicodeScalarView(
            trimmed.unicodeScalars.map { illegal.contains($0) ? UnicodeScalar("_") : $0 }
        ))
        var collapsed = replaced
        while collapsed.contains("__") {
            collapsed = collapsed.replacingOccurrences(of: "__", with: "_")
        }
        while collapsed.hasPrefix(".") {
            collapsed.removeFirst()
        }
        if collapsed.count > 64 {
            collapsed = String(collapsed.prefix(64))
        }
        return collapsed
    }

    /// Free-form notes written as the file's description metadata tag.
    /// Intentionally not persisted — notes are session-only so stale entries
    /// from a previous session never bleed into a new take.
    @Published var notes: String = ""

    /// Output container/codec. Defaults to AAC.
    @Published var outputFormat: OutputFormat = .aac {
        didSet { defaults.set(outputFormat.rawValue, forKey: Self.outputFormatKey) }
    }

    // MARK: - Guest name

    /// Remembered across launches and offered back as the name prompt's
    /// default. DoublEnder runs on the guest's own machine, so this is "who am
    /// I", not "who is on today" — typed once, correct every session after.
    @Published var lastGuestName: String = "" {
        didSet {
            defaults.set(lastGuestName, forKey: Self.lastGuestNameKey)
        }
    }

    #if GCS_ENABLED
    /// How this copy of DoublEnder Cloud behaves: `.host` (keeps installed &
    /// auto-updated) or `.guest` (installs no update by itself, but says when a
    /// newer version is out, and offers to uninstall when quitting). Chosen once at first launch and adjustable in Settings.
    @Published var cloudSessionMode: CloudSessionMode = .host {
        didSet {
            guard cloudSessionMode != oldValue else { return }
            GuestUninstall.setMode(cloudSessionMode, in: defaults)
        }
    }

    /// Master switch for every cloud-side feature: GCS upload, the session
    /// heartbeat, the pre-recording name prompt, and the launch-time
    /// pending-upload prompt. Off makes this build behave like DoublEnder
    /// Local — the take still records and saves to the Desktop exactly as
    /// before, it simply never leaves the machine.
    ///
    /// Deliberately session-scoped and NEVER persisted: every launch starts
    /// with cloud ON, so disabling is a conscious act repeated each session.
    /// A guest who switches it off once must not have that silently carry into
    /// a later session — the producer would get no file and no dashboard, with
    /// nothing to explain why. Uploading is the safe default; the burden falls
    /// on turning it off, not on remembering to turn it back on.
    ///
    /// This is a *behaviour* switch, NOT a security boundary. The bundled
    /// service-account key and ingest token ship in this build regardless of
    /// the setting, so a Cloud build stays client-only and must never be
    /// distributed publicly. Only the compile-time `GCS_ENABLED` condition
    /// keeps credentials out of an app.
    @Published var cloudUploadEnabled: Bool = true {
        didSet {
            guard cloudUploadEnabled != oldValue else { return }
            guard !cloudUploadEnabled else {
                SessionHeartbeat.shared.opened()
                return
            }
            // Go quiet immediately — a producer watching the dashboard should
            // see this instance stop beating rather than keep reporting idle.
            SessionHeartbeat.shared.deactivate()
            ProducerLogRequest.dismiss()
            ProducerRecordReminder.dismiss()
            ProducerInputSuggestion.dismiss()
            pendingReminder = nil
            pendingInputSuggestion = nil
            // Never strand the user in a cloud-only terminal state. The file
            // is already safe on the Desktop and the pending-upload record is
            // deliberately preserved for whenever cloud is switched back on.
            if case .uploadFailed = state { state = .ready }
        }
    }
    #endif

    var isCurrentlyRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    #if GCS_ENABLED
    /// True while a finished take's upload is in flight. Read by the
    /// AppDelegate quit intercept (FR-002) so a guest quitting "because
    /// we're done" can't silently kill an upload they don't know is running.
    var isCurrentlyUploading: Bool {
        if case .uploading = state { return true }
        return false
    }
    #endif

    /// What the recorder is in the middle of, for `AppActivity`: what a quit
    /// asks about and an update waits for.
    var activityBlockers: Set<AppActivity.Blocker> {
        #if GCS_ENABLED
        let uploading = isCurrentlyUploading
        #else
        let uploading = false
        #endif
        return Self.activityBlockers(isRecording: isCurrentlyRecording,
                                     isFinalizing: isFinalizingRecording,
                                     isUploading: uploading)
    }

    /// A take counts until its file is closed, not only while the state says
    /// recording: the two end together today, and this keeps it so.
    static func activityBlockers(isRecording: Bool, isFinalizing: Bool, isUploading: Bool) -> Set<AppActivity.Blocker> {
        var blockers: Set<AppActivity.Blocker> = []
        if isRecording || isFinalizing { blockers.insert(.recording) }
        if isUploading { blockers.insert(.uploading) }
        return blockers
    }

    /// True when tapping RECORD will reliably produce a recording.
    /// Gates the RECORD button — STOP during an active recording is
    /// always allowed regardless, so the view should only consult this
    /// when transitioning from idle into recording.
    ///
    /// Combines every engine-side reason recording could be unsafe:
    ///   - The engine hasn't built successfully yet (engineHealthy)
    ///   - The most recent device pick had no input streams and was
    ///     rejected (selectedDeviceUsable) — even if the previous engine
    ///     is still running, starting a recording while the label says
    ///     "(no input)" would mislead the user about what's being captured
    ///   - The engine is mid-rebuild (isRebuilding)
    ///   - The microphone has not been granted yet (`.selectingMic`): the
    ///     engine has built nothing, though `engineHealthy` starts out true.
    ///     On a first launch that lasts as long as the system's question
    ///     goes unanswered, and RECORD then led to "Audio engine is not
    ///     running".
    ///   - A take is already waiting for a rebuild to finish
    ///     (`startRecordingWhenInputIsReady`).
    var canStartRecording: Bool {
        var askingForMicrophone = false
        if case .selectingMic = state { askingForMicrophone = true }
        return Self.canStart(askingForMicrophone: askingForMicrophone,
                             startPending: startWait != nil,
                             engineHealthy: audioEngine.engineHealthy,
                             deviceUsable: audioEngine.selectedDeviceUsable,
                             rebuilding: audioEngine.isRebuilding)
    }

    static func canStart(askingForMicrophone: Bool, startPending: Bool, engineHealthy: Bool,
                         deviceUsable: Bool, rebuilding: Bool) -> Bool {
        !askingForMicrophone && !startPending && engineHealthy && deviceUsable && !rebuilding
    }

    /// Non-fatal condition worth surfacing in the UI, or nil.
    /// Shown as a compact warning line below the counter in ContentView.
    var recordingWarning: String? {
        // Interruption is the most urgent condition — the session has gone
        // dark and audio may not be flowing. Show it prominently while the
        // watchdog countdown runs.
        if isCurrentlyRecording && audioEngine.sessionInterrupted {
            return "Input interrupted — reconnecting…"
        }
        // The app changed the input by itself: say so for a few seconds.
        if !isCurrentlyRecording, let inputNotice { return inputNotice }
        // SCO / low-quality input: show regardless of recording state so the
        // user can switch devices before pressing record.
        if audioEngine.lowQualityInput { return "Low-quality input (BT SCO?)" }
        // Sidecar failure: only relevant once recording has started.
        if isCurrentlyRecording && audioEngine.sidecarUnavailable { return "No crash recovery" }
        // Sidecar write failure mid-take: backup was running but stopped.
        // Not when the app deleted it itself to make room (`crashBackupDropped`).
        if isCurrentlyRecording && audioEngine.sidecarFailedDuringRecording && !audioEngine.crashBackupDropped {
            return "Crash backup unavailable"
        }
        // Dropped frames: at least one buffer was discarded this take.
        if isCurrentlyRecording && audioEngine.droppedFrameWarning { return "Dropped frames — check disk" }
        #if GCS_ENABLED
        // Takes the guest put off with LATER, or that wait for the next
        // launch: they are on the Desktop and have not reached the producer.
        if case .ready = state, cloudUploadEnabled, waitingUploads > 0 {
            return Self.waitingUploadsLine(waitingUploads)
        }
        #endif
        return nil
    }

    /// UIDs of USB devices the user explicitly dismissed during this app
    /// session ("Keep Current" in the hot-plug prompt). We never re-prompt
    /// for these for the rest of the session. Memory-only — cleared when
    /// the app quits, so a fresh launch will offer again if the device is
    /// still present (or has been re-plugged).
    private var dismissedUSBDevices: Set<String> = []
    /// The USB inputs this launch offers one after another (`LaunchUSBOffers`).
    private var launchUSBOffers = LaunchUSBOffers()
    /// Prevents re-entrancy when reverting a device pick during recording.
    private var suppressDeviceSelectionRevert = false
    /// True while any app-modal NSAlert runModal() is active. Guards against
    /// a CoreAudio hot-plug callback stacking a second runModal on top of an
    /// open disconnect/idle-loss alert. Set/cleared around every runModal call.
    private var isShowingModalAlert = false

    private let audioEngine = AudioEngine()
    #if GCS_ENABLED
    private let uploader = Uploader()
    #endif
    private var timer: AnyCancellable?
    /// Polls free disk space while a take is in progress so a full volume
    /// triggers a graceful stop before writes start failing.
    private var diskWatchTimer: AnyCancellable?
    /// Polls input health during recording — catches USB unplug before the
    /// device-list listener updates.
    private var inputWatchTimer: AnyCancellable?
    private static let diskWatchInterval: TimeInterval = 5
    /// The Service Monitor's view of the running take: what its intervals held
    /// (`TakeTally`), when it started and when the current interval did.
    private(set) var takeTally = TakeTally()
    /// The running take's level over its last half minute, for the heartbeat.
    private var recentLevels = SessionDiagnostics.RecentLevels()
    private var takeStartedAt: Date?
    private var intervalStartedAt: Date?
    /// Free space, read at most every few seconds for the live status block.
    private var cachedFreeBytes: (at: Date, bytes: Int64?)?
    private static let inputWatchInterval: TimeInterval = 1
    /// Set when stop was triggered by a disconnect so we can alert the user.
    private var pendingDisconnectReason: String?
    /// Set when the disk watch, not the user, stopped the take: the
    /// DiskSpaceChecker message. `stopRecording` tells the user with whatever
    /// confirms the take, once, and clears it.
    private var diskStopReason: String?
    /// Set when the producer stopped the take from the dashboard. `stopRecording`
    /// says so with whatever confirms the take, once, and clears it.
    private var remoteStopRequested = false
    /// Names the take in the heartbeat, so a stop the producer asks for can only
    /// ever end the take they were looking at. Replaced at each start.
    private var currentTakeID = UUID().uuidString
    /// How the last take ended, for the heartbeat's diagnostics.
    private(set) var lastTake: SessionDiagnostics.TakeInfo?
    /// Suppresses the idle input-loss alert while a recording-disconnect
    /// handler is already showing one and switching to the fallback input.
    private var suppressIdleInputLossAlert = false
    /// Prevents back-to-back duplicate disconnect alerts when several
    /// CoreAudio callbacks land in the same unplug event.
    private var lastInputLossAlertAt: Date?
    private static let inputLossAlertCooldown: TimeInterval = 3
    /// True from the start of stopRecording until the engine's completion
    /// fires. Disconnect handler, disk watcher, and user STOP can all call
    /// stopRecording close together — the first call clears the engine's
    /// writer refs, so followers get .noActiveRecording back. This flag lets
    /// us swallow that spurious failure instead of surfacing it as a
    /// "failed to finalize" error to the user.
    private var isFinalizingRecording = false
    private(set) var recordedFileURL: URL?

    var availableInputDevices: [AVCaptureDevice] {
        audioEngine.availableInputDevices
    }

    /// Hardware input devices for the picker. Aggregate / virtual devices
    /// are intentionally excluded.
    var hardwareInputDevices: [AVCaptureDevice] {
        audioEngine.hardwareInputDevices()
    }

    private var cancellables = Set<AnyCancellable>()

    /// Where settings are read from and saved to.
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .app) {
        self.defaults = defaults
        audioEngine.$availableInputDevices.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        // An input the guest chose that comes back is chosen again. Through the
        // main queue: the list is sent before it is set.
        audioEngine.$availableInputDevices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.returnToChosenInputIfBack() }
            .store(in: &cancellables)
        // Forward engine warning flags so ContentView re-renders when they change.
        audioEngine.$lowQualityInput
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        audioEngine.$sidecarUnavailable
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        audioEngine.$sessionInterrupted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        audioEngine.$droppedFrameWarning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        audioEngine.$sidecarFailedDuringRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Fires as the warning comes and goes, so each stretch without a voice
        // shows one pop-up, however often the guest has dismissed the last, and
        // a voice coming back takes it down.
        audioEngine.$voiceStatus
            .map(\.isWarning)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isWarning in
                guard let self else { return }
                if isWarning, self.isCurrentlyRecording {
                    NoVoiceAlert.present(heardEarlier: self.audioEngine.voiceStatus.heard)
                } else {
                    NoVoiceAlert.dismiss()
                }
            }
            .store(in: &cancellables)
        // A take's voice status outlives it, so its end has to take the pop-up
        // down. Every exit from .recording passes through here.
        $state
            .sink { newState in
                if case .recording = newState { return }
                NoVoiceAlert.dismiss()
            }
            .store(in: &cancellables)
        audioEngine.$meterLevel
            .receive(on: DispatchQueue.main)
            .assign(to: &$meterLevel)
        audioEngine.$isWritingData
            .receive(on: DispatchQueue.main)
            .assign(to: &$isWritingData)
        // engineHealthy and selectedDeviceUsable are read by the computed
        // `boundInputDeviceName`. We don't store their values on the VM —
        // we just need objectWillChange to fire when either changes so
        // SwiftUI re-evaluates the label.
        audioEngine.$engineHealthy
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        audioEngine.$selectedDeviceUsable
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // isRebuilding is read by `canStartRecording` — fire objectWillChange
        // when it flips so the RECORD button updates within the same runloop
        // tick that the engine transitions from "in flux" to "ready" (or
        // vice-versa). Without this the button could remain enabled for a
        // tick after a rebuild started.
        audioEngine.$isRebuilding
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.returnToChosenInputIfBack()
            }
            .store(in: &cancellables)
        // A take that ends may let the chosen input come back.
        $state
            .sink { [weak self] _ in
                MainActor.assumeIsolated { MainRunLoop.perform { self?.returnToChosenInputIfBack() } }
            }
            .store(in: &cancellables)
        #if GCS_ENABLED
        uploader.$progress.receive(on: DispatchQueue.main).assign(to: &$uploadProgress)
        // Drive the dashboard heartbeat's reported state off the VM state so
        // every exit from .recording (stop, upload, error, disconnect,
        // first-buffer failure) flips it to "idle", and every upload keeps it
        // beating until it ends — no per-transition hook to keep in sync.
        // Inert until the first recordingStarted().
        $state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                var isRecording = false
                var isUploading = false
                switch newState {
                case .recording: isRecording = true
                case .uploading: isUploading = true
                default: break
                }
                SessionHeartbeat.shared.appStateChanged(isRecording: isRecording, isUploading: isUploading)
                if isRecording {
                    self?.answerReminder()
                    self?.withdrawInputSuggestion()
                }
            }
            .store(in: &cancellables)
        SessionHeartbeat.shared.hasWaitingUpload = { [weak self] in
            guard let self else { return false }
            if case .uploadFailed = self.state { return true }
            return self.waitingUploads > 0
        }
        SessionHeartbeat.shared.diagnostics = { [weak self] in
            self?.sessionDiagnostics() ?? [:]
        }
        SessionHeartbeat.shared.onStopRequested = { [weak self] takeID in
            self?.stopForProducer(takeID: takeID)
        }
        SessionHeartbeat.shared.onCommand = { [weak self] command in
            self?.perform(command)
        }
        // The recorder is open: report from now, before any take.
        SessionHeartbeat.shared.opened()
        // Takes an earlier run left waiting are the launch question's: none of
        // them uploads by itself before it has been answered.
        putOffUntilNextLaunch = Set(uploads.current.paths)
        // The connection coming back may let a waiting take upload by itself,
        // and so may a dialog closing or the recorder going idle.
        MainActor.assumeIsolated {
            // For an upload's retries, which read it off the main queue.
            CloudConnectivity.shared.$isReady
                .sink { [weak self] ready in self?.networkReadiness.set(ready) }
                .store(in: &cancellables)
            CloudConnectivity.shared.$isReady
                .removeDuplicates()
                .filter { $0 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.automaticUploadMayBePossible() }
                .store(in: &cancellables)
        }
        NotificationCenter.default.publisher(for: ModalGate.didChange)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { MainRunLoop.perform { self?.considerAutomaticUpload() } }
            }
            .store(in: &cancellables)
        $state
            .sink { [weak self] _ in
                // Sent before the state is set: look on a later pass.
                MainActor.assumeIsolated { MainRunLoop.perform { self?.considerAutomaticUpload() } }
            }
            .store(in: &cancellables)
        #endif

        audioEngine.$lastError
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                guard let self else { return }
                self.timer?.cancel()
                self.diskWatchTimer?.cancel()
                if self.isCurrentlyRecording {
                    self.stopRecording()
                } else {
                    self.audioEngine.clearStaleRecordingSessionIfNeeded()
                    self.state = .error(message)
                }
            }
            .store(in: &cancellables)

        // Restore persisted settings. `cloudUploadEnabled` is deliberately
        // absent here — it is session-scoped and always starts ON.
        filenameBase = defaults.string(forKey: Self.filenameBaseKey) ?? ""
        // Carry the name across the rename rather than resetting it. Someone
        // who typed their name once under the old build should not have to
        // notice it vanished.
        if defaults.string(forKey: Self.lastGuestNameKey) == nil,
           let legacyName = defaults.string(forKey: Self.legacyAutoRecordNameKey),
           !legacyName.isEmpty {
            defaults.set(legacyName, forKey: Self.lastGuestNameKey)
        }
        lastGuestName = defaults.string(forKey: Self.lastGuestNameKey) ?? ""

        // The withdrawn feature's switches. Removed, never read.
        defaults.removeObject(forKey: Self.legacyAutoRecordNameKey)
        defaults.removeObject(forKey: Self.legacyAutoRecordEnabledKey)
        defaults.removeObject(forKey: Self.legacyAutoRecordNoticeKey)
        if let raw = defaults.string(forKey: Self.outputFormatKey),
           let format = OutputFormat(rawValue: raw) {
            outputFormat = format
        }
        #if GCS_ENABLED
        cloudSessionMode = GuestUninstall.currentMode(in: defaults)
        #endif

        // C3 / M1 / M2: When the audio device disconnects mid-recording,
        // AudioEngine signals us here (on the main thread) instead of running
        // its own stop path. This ensures the full VM stop — timer cancel,
        // "recording saved" notification, Cloud upload — all happen correctly.
        // After the stop we also rebuild the engine (M1) and re-validate the
        // selected device (M2) so the app is ready for the next take without
        // requiring the user to re-pick a device.
        audioEngine.onDisconnectedDuringRecording = { [weak self] reason in
            guard let self else { return }
            self.suppressIdleInputLossAlert = true
            self.pendingDisconnectReason = reason
            self.stopRecording {
                // Switch first: the alert says which input it landed on.
                let fallback = self.switchToFallbackInputAfterLoss()
                self.presentDisconnectAlert(reason: reason, fallback: fallback)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.suppressIdleInputLossAlert = false
                }
            }
        }

        audioEngine.onActiveInputLostWhileIdle = { [weak self] in
            guard let self else { return }
            guard !self.suppressIdleInputLossAlert else { return }
            let fallback = self.switchToFallbackInputAfterLoss()
            self.presentInputLostWhileIdleAlert(fallback: fallback)
        }

        // USB hot-plug: AudioEngine fires this on the main thread when a new
        // USB input device appears while the app is running and no take is
        // in progress. We offer to switch unless it's already the selected
        // device, it's a dock's audio port, or the user dismissed it this
        // session.
        audioEngine.onNewUSBDeviceDetected = { [weak self] device in
            self?.offerUSBInput(device)
        }
        // An offer that had to wait is made when what it waited for is over:
        // a dialog has closed, or a take has ended. The state is sent before
        // it is set, which is early enough: the offer opens on a later pass
        // of the run loop.
        NotificationCenter.default.publisher(for: ModalGate.didChange)
            .sink { [weak self] _ in self?.inputOffers.retry() }
            .store(in: &cancellables)
        $state
            .sink { [weak self] _ in self?.inputOffers.retry() }
            .store(in: &cancellables)

        requestPermissions()
    }

    /// A question about the input, waiting for its turn: the offer of a USB
    /// input, by device UID, or the launch's question of which input to
    /// record from (`InputRanking.asksAtLaunch`).
    enum InputOffer: Hashable {
        case switchTo(String)
        case chooseAtLaunch
    }

    /// Input questions waiting to be asked. One waits while a take is in
    /// progress or another dialog is up (the name prompt excepted, see
    /// `ModalGate`), and opens from the run loop when neither is.
    private lazy var inputOffers = WaitingOffers<InputOffer>(
        canOpen: { [weak self] in
            guard let self else { return false }
            #if GCS_ENABLED
            let uploading = self.isCurrentlyUploading
            #else
            let uploading = false
            #endif
            return Self.offerMayOpen(recording: self.isCurrentlyRecording, finalizing: self.isFinalizingRecording,
                                     uploading: uploading,
                                     dialogInTheWay: self.isShowingModalAlert || !ModalGate.canOpenOffer())
        },
        isWanted: { [weak self] offer in
            guard let self else { return false }
            switch offer {
            case .switchTo(let uid): return self.usbDeviceToOffer(uid) != nil
            case .chooseAtLaunch: return self.chosenInputUID == nil && self.launchChoices().choices.count >= 2
            }
        },
        present: { [weak self] offer in
            switch offer {
            case .switchTo(let uid): self?.presentUSBSwitchPrompt(uid: uid)
            case .chooseAtLaunch: self?.presentLaunchChooser()
            }
        })

    /// Offers to switch to a USB input that has appeared. Callers fire this
    /// unconditionally: an input not worth offering is forgotten, and one that
    /// cannot be offered yet waits (`WaitingOffers`). 2.8.4 dropped the offer
    /// whenever another dialog was up, so a guest whose launch had a crashed
    /// take to recover or an upload to finish never got it.
    private func offerUSBInput(_ device: AVCaptureDevice) {
        // The CoreAudio listener already dispatches to the main queue, but
        // defend against any future caller that doesn't.
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.offerUSBInput(device)
            }
            return
        }
        inputOffers.add(.switchTo(device.uniqueID))
    }

    /// The device to offer for this UID, or nil when there is nothing to
    /// offer: it has gone, it is the current input, it is a dock's audio port,
    /// the guest has said "Keep Current" this session, or it is the input the
    /// guest chose, which comes back by itself (`returnToChosenInputIfBack`).
    private func usbDeviceToOffer(_ uid: String) -> AVCaptureDevice? {
        guard uid != chosenInputUID,
              let device = audioEngine.usbInputDevices().first(where: { $0.uniqueID == uid }) else { return nil }
        return Self.isWorthOffering(uid: uid, selected: selectedInputDeviceID, dismissed: dismissedUSBDevices,
                                    isDockPort: InputRanking.isDockPort(audioEngine.inputCandidate(for: device)))
            ? device : nil
    }

    /// Whether an offer may open now. Not over a take, nor while its file is
    /// closed: a USB input plugged in during a take is offered once the take is
    /// over. Not during an upload either, whose confirmation is the take's
    /// own: the offer follows it rather than open under it. Not over another
    /// dialog (`ModalGate`), the take's confirmation included.
    static func offerMayOpen(recording: Bool, finalizing: Bool, uploading: Bool, dialogInTheWay: Bool) -> Bool {
        !recording && !finalizing && !uploading && !dialogInTheWay
    }

    /// Whether a USB input that is present is worth an offer.
    static func isWorthOffering(uid: String, selected: String, dismissed: Set<String>, isDockPort: Bool) -> Bool {
        // Already the current input — nothing to switch to.
        if uid == selected { return false }
        // Plugging in a dock isn't asking for its audio port, and nothing has
        // to be plugged into that port for it to deliver noise. It stays in
        // the picker for anyone who has a headset in it.
        if isDockPort { return false }
        // User said "Keep Current" for this device earlier this session.
        return !dismissed.contains(uid)
    }

    /// App-modal NSAlert offering to switch input to a USB device. Called by
    /// `inputOffers`, from the run loop, when the offer can open.
    private func presentUSBSwitchPrompt(uid: String) {
        guard let device = usbDeviceToOffer(uid) else { return }

        // Refresh first-seen tracking so this device is timestamped — any
        // future launch with multiple USB devices will weight this one as
        // the most recent under Task 3's tie-break.
        recordCurrentUSBDevicesFirstSeen()

        let current = availableInputDevices.first { $0.uniqueID == selectedInputDeviceID }?.localizedName
        let words = SwitchOfferWords(offered: device.localizedName, current: current)
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .darkAqua)
        alert.alertStyle = .informational
        alert.messageText = words.title
        alert.informativeText = words.text
        alert.addButton(withTitle: words.switchButton)                          // .alertFirstButtonReturn
        alert.addButton(withTitle: words.keepButton).keyEquivalent = "\u{1b}"  // .alertSecondButtonReturn

        // App-modal runModal() rather than beginSheetModal(for:) — the
        // DoublEnder main window is borderless (FaceplateWindow, in
        // DoublEnderApp.swift) and AppKit's sheet machinery
        // expects a titled parent to route button-click events to the
        // response handler. On a borderless parent the sheet renders but
        // never delivers clicks, leaving the alert visible but unresponsive
        // (force-quit only). runModal() spins its own nested event loop
        // independent of the parent window's style.
        isShowingModalAlert = true
        let shown = ModalGate.run(.prompt) { alert.runModal() }
        isShowingModalAlert = false
        // Not shown: an update is replacing the app. The device is in the
        // picker either way.
        guard let response = shown else { return }
        if response == .alertFirstButtonReturn {
            launchUSBOffers.stop()
            // At once. This runs from the run loop, never from inside the
            // CoreAudio device-list listener's call frame, where engine
            // teardown once crashed (an NSException out of SetOutputFormat)
            // and the switch had to be put off to the next tick. And the
            // session has to be seen rebuilding before the name prompt under
            // this offer can take a Return (`startRecordingWhenInputIsReady`).
            chooseInput(device.uniqueID)
        } else {
            dismissedUSBDevices.insert(device.uniqueID)
            offerNextLaunchUSBInput(afterDeclining: device.uniqueID)
        }
    }

    /// The inputs the launch would ask the guest to choose among, and whether
    /// the lid is closed (which the question says, as the reason the built-in
    /// mic is not among them).
    private func launchChoices() -> (choices: [InputCandidate], lidClosed: Bool) {
        let lidClosed = AudioEngine.isLidClosed()
        let choices = InputRanking.launchChoices(
            builtIn: audioEngine.builtInInputDevice()?.uniqueID,
            hardware: audioEngine.hardwareInputDevices().map(audioEngine.inputCandidate),
            lidClosed: lidClosed)
        return (choices, lidClosed)
    }

    /// The launch's question: which input to record from, one per line, the
    /// one the recorder started on selected. The answer is the guest's pick
    /// (`chooseInput`), so it comes back by itself if it drops out, and no
    /// launch offer follows it.
    private func presentLaunchChooser() {
        let (choices, lidClosed) = launchChoices()
        guard choices.count >= 2, chosenInputUID == nil else { return }
        let list = InputChoiceList(choices: choices, current: selectedInputDeviceID)
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .darkAqua)
        alert.alertStyle = .informational
        alert.messageText = LaunchInputChooserWords.title
        alert.informativeText = LaunchInputChooserWords.text(lidClosed: lidClosed)
        alert.accessoryView = list.view
        alert.addButton(withTitle: LaunchInputChooserWords.button)
        // App-modal, like the USB offer: the faceplate is borderless, and a
        // sheet on it never delivers its clicks.
        isShowingModalAlert = true
        let shown = ModalGate.run(.prompt) { alert.runModal() }
        isShowingModalAlert = false
        // Not shown: an update is replacing the app. The picker has them all.
        guard shown != nil, let uid = list.selectedUID,
              availableInputDevices.contains(where: { $0.uniqueID == uid }) else { return }
        chooseInput(uid)
    }

    /// After Keep Current on one of the launch's offers, the next USB input
    /// worth offering, if there is one.
    private func offerNextLaunchUSBInput(afterDeclining uid: String) {
        let next = launchUSBOffers.next(afterDeclining: uid) { [self] in usbDeviceToOffer($0) != nil }
        if let next, let device = usbDeviceToOffer(next) {
            offerUSBInput(device)
        }
    }

    // MARK: - The input the guest chose

    /// The input the guest picked: in the picker, or with Switch on an offer.
    /// Not one the app fell back to, nor the one a launch starts on
    /// (`startingDevice`). Nil until they pick.
    private(set) var chosenInputUID: String?
    /// Said on the faceplate for a few seconds when the app changed the input
    /// by itself, since nothing asked.
    @Published private(set) var inputNotice: String?
    private var inputNoticeClear: DispatchWorkItem?
    static let inputNoticeSeconds: TimeInterval = 10

    /// The guest picks an input. A later pick always wins: the input picked
    /// before is not come back to.
    func chooseInput(_ uid: String) {
        guard !isCurrentlyRecording else { return }
        launchUSBOffers.stop()
        chosenInputUID = uid
        selectedInputDeviceID = uid
    }

    /// The input the guest chose went away (unplugged, out of Bluetooth range,
    /// asleep with the Mac) and the app fell back to another. When it is back,
    /// and no take is running or being saved, the app goes back to it without
    /// asking, and says so on the faceplate. It used to be offered, if it was
    /// USB, and otherwise left for the guest to notice.
    private func returnToChosenInputIfBack() {
        guard let chosen = chosenInputUID, chosen != selectedInputDeviceID,
              let device = availableInputDevices.first(where: { $0.uniqueID == chosen && $0.isConnected }),
              Self.mayReturnToChosenInput(recording: isCurrentlyRecording, finalizing: isFinalizingRecording,
                                          starting: startWait != nil, rebuilding: audioEngine.isRebuilding)
        else { return }
        logger.info("The chosen input is back: switching to it")
        selectedInputDeviceID = chosen
        showInputNotice(Self.returnedInputNotice(device.localizedName))
    }

    /// Never during a take or while its file is being closed, nor while RECORD
    /// waits for a rebuild, nor in the middle of another rebuild.
    static func mayReturnToChosenInput(recording: Bool, finalizing: Bool, starting: Bool, rebuilding: Bool) -> Bool {
        !recording && !finalizing && !starting && !rebuilding
    }

    static func returnedInputNotice(_ name: String) -> String {
        "Back on \(name)"
    }

    private func showInputNotice(_ text: String) {
        inputNoticeClear?.cancel()
        inputNotice = text
        let clear = DispatchWorkItem { [weak self] in self?.inputNotice = nil }
        inputNoticeClear = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.inputNoticeSeconds, execute: clear)
    }

    /// The input to start on, or to fall back to when one is lost
    /// (`InputRanking.startingInput`): the Mac's system default input when it
    /// is a real mic (a Bluetooth headset only when the built-in mic can't
    /// hear), then the built-in mic unless the lid is closed, then the first
    /// hardware input, a dock's audio port last. Nil when there is no
    /// hardware input. Virtual and aggregate devices are never considered:
    /// the engine stays stopped instead.
    private func startingDevice() -> AVCaptureDevice? {
        let hardware = audioEngine.hardwareInputDevices()
        let choice = InputRanking.startingInput(
            systemDefault: audioEngine.systemDefaultInputUID(),
            builtIn: audioEngine.builtInInputDevice()?.uniqueID,
            hardware: hardware.map(audioEngine.inputCandidate),
            lidClosed: AudioEngine.isLidClosed())
        return hardware.first { $0.uniqueID == choice?.uniqueID }
    }

    /// Stamp every currently-present USB device that we haven't seen before
    /// with a first-seen timestamp. Idempotent on devices we already know
    /// about. Call this whenever the device list refreshes so the launch-time
    /// tie-break has accurate data for any device the user has ever plugged in.
    func recordCurrentUSBDevicesFirstSeen() {
        var map = defaults.dictionary(forKey: Self.usbFirstSeenKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        var changed = false
        for device in audioEngine.usbInputDevices() {
            if map[device.uniqueID] == nil {
                map[device.uniqueID] = now
                changed = true
            }
        }
        if changed {
            defaults.set(map, forKey: Self.usbFirstSeenKey)
        }
    }

    /// The USB inputs present, in the order a launch offers them: the most
    /// recent first-seen timestamp first, leaving out a dock's audio port
    /// (`InputRanking.usbOffers`). The timestamp comes from
    /// `recordCurrentUSBDevicesFirstSeen`; devices we've never stamped fall
    /// back to a 0 timestamp, so unknown devices come after known ones.
    private func usbDevicesInOfferOrder() -> [AVCaptureDevice] {
        let map = defaults.dictionary(forKey: Self.usbFirstSeenKey) as? [String: Double] ?? [:]
        let usb = audioEngine.usbInputDevices()
        return InputRanking.usbOffers(among: usb.map(audioEngine.inputCandidate), firstSeen: map)
            .compactMap { choice in usb.first { $0.uniqueID == choice.uniqueID } }
    }

    private func requestPermissions() {
        // The tests run inside this app and build the recorder. Asking here put
        // the microphone prompt in front of the developer on every test run (an
        // ad hoc build is a new app to privacy settings each time), and the
        // answer was recorded against the app's own bundle identifier.
        guard !AppLauncher.isHostingTests else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if granted {
                    self.audioEngine.refreshDevices()
                    self.recordCurrentUSBDevicesFirstSeen()

                    // The launch starts on the input the Mac is using (its
                    // system default), when that is a real mic, and on the
                    // built-in mic otherwise, unless the lid is closed
                    // (`startingDevice`). A Bluetooth headset gives way to
                    // the built-in mic while that can hear, since as a mic
                    // it records at call quality. Never on a saved preference: a
                    // guest's input is whatever they have on today.
                    //
                    // The USB offer below still offers a one-tap switch to
                    // a USB input that isn't the one started on, and Keep
                    // Current keeps an input the Mac is actually using.
                    // Until 2026-11-19 every launch started on the built-in
                    // mic, which a guest on a Bluetooth headset with the
                    // lid closed kept, and recorded silence.
                    if let device = self.startingDevice() {
                        self.selectedInputDeviceID = device.uniqueID
                    } else {
                        // No input devices at all — engine stays stopped;
                        // user will see the normal "no device" state.
                        self.audioEngine.start()
                    }
                    self.state = .ready

                    // Post-init USB offer: if a USB input is currently
                    // present, fire the same prompt the hot-plug detector
                    // uses. AudioEngine.refreshDevices seeds its known-UID
                    // set on its first call, so `onNewUSBDeviceDetected`
                    // does NOT fire for launch-time USBs — we drive the
                    // prompt from here explicitly. Most-recent-first-seen
                    // wins when multiple USBs are present, capturing
                    // "the one I just plugged in" intent across launches.
                    // A dock's audio port is never the one offered.
                    // Keep Current on it offers the next (`LaunchUSBOffers`).
                    // One that can't be offered, such as the input this Mac
                    // with no built-in mic has just started on, is passed
                    // over rather than ending the series.
                    //
                    // Three inputs or more to choose among, or two when the
                    // launch had nothing to go on, and it asks once instead,
                    // which to record from (`InputRanking.asksAtLaunch`).
                    if InputRanking.asksAtLaunch(
                        systemDefault: self.audioEngine.systemDefaultInputUID(),
                        builtIn: self.audioEngine.builtInInputDevice()?.uniqueID,
                        hardware: self.audioEngine.hardwareInputDevices().map(self.audioEngine.inputCandidate),
                        lidClosed: AudioEngine.isLidClosed()) {
                        self.inputOffers.add(.chooseAtLaunch)
                    } else {
                        let inOrder = self.usbDevicesInOfferOrder()
                        self.launchUSBOffers = LaunchUSBOffers(inOrder.map(\.uniqueID))
                        if let first = self.launchUSBOffers.first(isWanted: { self.usbDeviceToOffer($0) != nil }),
                           let usbDevice = self.usbDeviceToOffer(first) {
                            self.offerUSBInput(usbDevice)
                        }
                    }
                } else {
                    self.state = .error("Microphone access denied. Go to System Settings → Privacy & Security → Microphone and enable DoublEnder.")
                }
            }
        }
        // Best-effort notification permission request alongside the mic prompt.
        Task { await NotificationService.shared.requestAuthorization() }
    }

    /// A take that waits for the capture session to be rebuilt.
    private var startWait: FlagWait?
    /// How long a take waits for a rebuild. A cold USB device has taken more
    /// than a second; past this the session is not coming up.
    static let rebuildPatience: TimeInterval = 5

    /// RECORD, after the name prompt. `canStartRecording` was checked before
    /// the prompt opened, and the input can change while it is up: the
    /// selected one unplugged, or a USB input offered and taken. Either
    /// rebuilds the capture session off the main thread, and a Return in that
    /// moment used to end in "Audio engine is not running". The take now
    /// starts when the rebuild is done.
    func startRecordingWhenInputIsReady(nameOverride: String? = nil) {
        guard startWait == nil else { return }
        guard audioEngine.isRebuilding else {
            startRecording(nameOverride: nameOverride)
            return
        }
        // The take is as good as begun: an update must not replace the app
        // in the moment before it does.
        AppActivity.shared.begin(.starting)
        objectWillChange.send()
        startWait = FlagWait(audioEngine.$isRebuilding.eraseToAnyPublisher(),
                             patience: Self.rebuildPatience) { [weak self] rebuilt in
            AppActivity.shared.end(.starting)
            guard let self else { return }
            self.objectWillChange.send()
            self.startWait = nil
            // A rebuild that failed has said why (`lastError`), and a start
            // now would put "not running" over that. One still under way at
            // the end of the wait fails the start, as it always did.
            guard Self.shouldStart(afterWaitRebuilt: rebuilt, canStart: self.canStartRecording) else { return }
            self.startRecording(nameOverride: nameOverride)
        }
    }

    static func shouldStart(afterWaitRebuilt rebuilt: Bool, canStart: Bool) -> Bool {
        !rebuilt || canStart
    }

    /// `nameOverride`, when non-nil and non-empty after sanitization, is
    /// used as the entire filename (no timestamp). Cloud builds with the
    /// pre-recording name prompt pass the user's input here; other callers
    /// omit the argument and fall through to the timestamp scheme.
    func startRecording(nameOverride: String? = nil) {
        // An update is replacing the app, and this process is about to quit:
        // a take started now would be cut off with it.
        guard !AppActivity.shared.isCommittingUpdate else { return }
        diskStopReason = nil
        remoteStopRequested = false
        currentTakeID = UUID().uuidString
        if let reason = DiskSpaceChecker.recordingBlockedReason(
            for: Self.recordingsDirectory,
            format: outputFormat
        ) {
            state = .error(reason)
            return
        }
        do {
            let fileURL = makeRecordingURL(nameOverride: nameOverride)
            let takeLabel = "\(fileURL.lastPathComponent) [\(outputFormat.rawValue.uppercased())]"
            DiagnosticLogger.shared.log("STATE IDLE -> ARMED // \(takeLabel)", level: .event)
            // The last take's writer line is not this one's. The pin returns
            // with this take's first buffer. Its summary goes with it.
            DiagnosticLogger.shared.unpin(.writer)
            DiagnosticLogger.shared.unpin(.summary)

            // Crash recovery is keyed off the PCM sidecar file, which the
            // audio engine creates the moment the writer starts — no
            // separate UserDefaults flag to keep in sync.
            do {
                try audioEngine.startRecording(to: fileURL, format: outputFormat, notes: notes)
            } catch {
                // Pinned in the take's place: a take that never started is
                // what support has to see, not an "armed" one that never was.
                DiagnosticLogger.shared.log("STATE ARMED -> FAULT // \(takeLabel) did not start: \(error.localizedDescription)",
                                            level: .warn, pin: .take)
                throw error
            }
            let started = Date()
            DiagnosticLogger.shared.beginTake(at: started)
            takeTally = TakeTally()
            recentLevels = SessionDiagnostics.RecentLevels()
            #if GCS_ENABLED
            lastUploadResult = nil
            #endif
            takeStartedAt = started
            intervalStartedAt = started
            DiagnosticLogger.shared.log("STATE ARMED -> RECORDING // \(takeLabel)", level: .event, pin: .take)

            recordedFileURL = fileURL
            state = .recording
            #if GCS_ENABLED
            // Start/refresh the dashboard heartbeat for this take. Fire-and-
            // forget; a dead dashboard never affects capture. The $state sink
            // (see init) flips it to "idle" on every exit from .recording.
            // Skipped entirely in local-only mode — the heartbeat stays inert
            // because it only ever activates from recordingStarted().
            if cloudUploadEnabled {
                SessionHeartbeat.shared.recordingStarted(guestName: nameOverride)
            }
            #endif
            recordingTime = 0
            timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
                self?.recordingTime += 1
            }
            diskWatchTimer = Timer.publish(every: Self.diskWatchInterval, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in self?.checkDiskSpaceDuringRecording() }
            inputWatchTimer = Timer.publish(every: Self.inputWatchInterval, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in self?.audioEngine.checkRecordingInputHealth() }
        } catch {
            state = .error("Failed to start recording: \(error.localizedDescription)")
        }
    }

    /// Stop the take when the Desktop volume drops below the minimum —
    /// finalize while the writer can still flush rather than failing mid-stream.
    /// The reason goes to the user with the take's confirmation.
    ///
    /// Before that, below `DiskSpaceChecker.crashBackupDropFreeBytes`, the
    /// take gives up its crash backup, most of what it writes, and records on.
    /// Nothing is shown for it.
    private func checkDiskSpaceDuringRecording() {
        guard isCurrentlyRecording else { return }
        logInterval()
        if !audioEngine.crashBackupDropped, !audioEngine.writesInFragments,
           DiskSpaceChecker.shouldDropCrashBackup(
               freeBytes: DiskSpaceChecker.availableBytes(at: Self.recordingsDirectory)) {
            DiagnosticLogger.shared.log("CRASH BACKUP // deleted to make room: disk nearly full, recording on without it",
                                        level: .warn)
            audioEngine.dropCrashBackup()
            // The space it frees is counted at the next check, 5 s on, not
            // taken for a full disk now.
            return
        }
        guard let reason = DiskSpaceChecker.recordingBlockedReason(
            for: Self.recordingsDirectory,
            format: outputFormat
        ) else {
            return
        }
        diskStopReason = reason
        stopRecording()
    }

    /// The line a take's confirmation adds when the disk watch stopped it.
    static func diskStopNote(reason: String) -> String {
        "Recording stopped early. \(reason)"
    }

    /// What a take's confirmation adds about how it went, or nil: why it
    /// stopped, and a warning when it ran long enough to warn about and no voice
    /// was ever heard, since the file is what the producer is about to receive.
    static func takeNote(diskReason: String?, remoteStop: Bool, voice: VoiceDetector.Status) -> String? {
        var lines: [String] = []
        if let diskReason { lines.append(diskStopNote(reason: diskReason)) }
        if remoteStop { lines.append("Your producer stopped this recording from the session dashboard.") }
        if voice.isWarning && !voice.heard {
            lines.append("No voice was detected in this recording. Check your microphone before the next take.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The faceplate's line for takes waiting to upload.
    static func waitingUploadsLine(_ count: Int) -> String {
        count == 1 ? "1 recording waiting to upload" : "\(count) recordings waiting to upload"
    }

    /// The uploaded confirmation's note, saying the app quits after it when
    /// the guest quit to get here.
    static func uploadedNote(_ note: String?, quitsAfter: Bool) -> String? {
        guard quitsAfter else { return note }
        let quit = "\(updaterAppName) quits when you click OK."
        return note.map { "\($0)\n\(quit)" } ?? quit
    }

    #if GCS_ENABLED
    /// A command from the dashboard. Never while cloud features are off.
    private func perform(_ command: RemoteCommand) {
        guard cloudUploadEnabled else { return }
        switch command.kind {
        case .retry:
            // Only while the failed upload's card is up, the same as RETRY
            // UPLOAD on it. A guest who chose LATER has left that card, and the
            // producer doesn't overrule that.
            guard case .uploadFailed = state else {
                SessionHeartbeat.shared.report(.refused, for: command.id)
                return
            }
            logger.info("Retrying the upload at the producer's request")
            DiagnosticLogger.shared.log("UPLOAD RETRY // asked for by the producer", level: .event)
            SessionHeartbeat.shared.report(.started, for: command.id)
            retryUpload()
        case .log:
            // The log names files and devices, which the beats never do, so
            // it goes only when the guest says so.
            ProducerLogRequest.present(onSend: {
                DiagnosticLogger.shared.log("DIAGNOSTIC LOG // sending to the producer", level: .event)
                Task.detached(priority: .userInitiated) {
                    let system = DiagnosticLogger.systemLogLines()
                    await MainActor.run {
                        let text = DiagnosticLogger.shared.exportText(header: ServiceConsole.dumpHeader(),
                                                                      systemLog: system)
                        SessionHeartbeat.shared.sendLog(text, for: command.id)
                    }
                }
            }, onDecline: {
                SessionHeartbeat.shared.report(.declined, for: command.id)
            })
            SessionHeartbeat.shared.report(.shown, for: command.id)
        case .remind:
            if let answer = RemoteCommand.answer(toReminderIn: state) {
                SessionHeartbeat.shared.report(answer, for: command.id)
                return
            }
            logger.info("Reminding the guest to record, at the producer's request")
            DiagnosticLogger.shared.log("RECORD REMINDER // from the producer", level: .event)
            pendingReminder = command.id
            ProducerRecordReminder.present(onRecord: { [weak self] in
                self?.recordFromReminder()
            }, onNotYet: { [weak self] in
                guard let self, self.pendingReminder == command.id else { return }
                self.pendingReminder = nil
                DiagnosticLogger.shared.log("RECORD REMINDER // not yet", level: .event)
                SessionHeartbeat.shared.report(.declined, for: command.id)
            })
            SessionHeartbeat.shared.report(.shown, for: command.id)
        case .switchInput:
            suggestInput(command)
        }
    }

    /// The producer suggests one of the Mac's other inputs. Nothing changes
    /// unless the guest clicks SWITCH, which is the same as picking it on the
    /// faceplate, so it comes back by itself if it drops out.
    private func suggestInput(_ command: RemoteCommand) {
        let target = command.input.flatMap { inputRefs.uid(for: $0) }
            .flatMap { uid in hardwareInputDevices.first { $0.uniqueID == uid && $0.isConnected } }
        if let answer = RemoteCommand.answer(toSwitchTo: target?.uniqueID, current: selectedInputDeviceID, in: state) {
            SessionHeartbeat.shared.report(answer, for: command.id)
            return
        }
        guard let target else { return }
        logger.info("Suggesting another input, at the producer's request")
        DiagnosticLogger.shared.log("INPUT SUGGESTION // from the producer", level: .event)
        pendingInputSuggestion = command.id
        let current = availableInputDevices.first { $0.uniqueID == selectedInputDeviceID }?.localizedName
        ProducerInputSuggestion.present(offered: target.localizedName, current: current, onSwitch: { [weak self] in
            self?.switchFromSuggestion(to: target.uniqueID, for: command.id)
        }, onKeep: { [weak self] in
            guard let self, self.pendingInputSuggestion == command.id else { return }
            self.pendingInputSuggestion = nil
            DiagnosticLogger.shared.log("INPUT SUGGESTION // kept the current input", level: .event)
            SessionHeartbeat.shared.report(.declined, for: command.id)
        })
        SessionHeartbeat.shared.report(.shown, for: command.id)
    }

    /// SWITCH on the producer's suggestion. The suggestion floats over other
    /// apps and waits, so the recorder may have moved on since: a take, or
    /// the input gone, and nothing changes.
    private func switchFromSuggestion(to uid: String, for id: String) {
        guard pendingInputSuggestion == id else { return }
        pendingInputSuggestion = nil
        // A take being saved, or RECORD waiting for the input, is as good as a take.
        guard !isFinalizingRecording, startWait == nil else {
            SessionHeartbeat.shared.report(.refused, for: id)
            return
        }
        let present = hardwareInputDevices.contains { $0.uniqueID == uid && $0.isConnected }
        if let answer = RemoteCommand.answer(toSwitchTo: present ? uid : nil, current: selectedInputDeviceID, in: state) {
            SessionHeartbeat.shared.report(answer, for: id)
            return
        }
        DiagnosticLogger.shared.log("INPUT SUGGESTION // switched", level: .event)
        chooseInput(uid)
        SessionHeartbeat.shared.report(.started, for: id)
    }

    /// A take started over the producer's suggestion, which can't be taken
    /// now: it closes, and the producer sees the app couldn't.
    private func withdrawInputSuggestion() {
        guard let id = pendingInputSuggestion else { return }
        pendingInputSuggestion = nil
        ProducerInputSuggestion.dismiss()
        SessionHeartbeat.shared.report(.refused, for: id)
    }

    /// RECORD on the producer's reminder, which has brought the recorder
    /// forward. The faceplate starts the take as PRESS TO RECORD does, after
    /// the name prompt, once this click is over. Not over another dialog, and
    /// not when RECORD is disabled: the guest sees the recorder and why.
    private func recordFromReminder() {
        DispatchQueue.main.async { [weak self] in
            guard let self, case .ready = self.state, self.canStartRecording,
                  !ModalGate.isPresenting else { return }
            self.recordRequests.send()
        }
    }

    /// A take started, from the reminder or not: the reminder is answered and,
    /// if it is still up, closes.
    private func answerReminder() {
        guard let id = pendingReminder else { return }
        pendingReminder = nil
        ProducerRecordReminder.dismiss()
        SessionHeartbeat.shared.report(.started, for: id)
    }

    /// The producer asked the dashboard to stop this take. The same stop as the
    /// button, so the file is saved and uploaded as usual. Nothing happens if the
    /// take has already ended, or a stop is under way: the request can reach us
    /// more than once, and late.
    private func stopForProducer(takeID: String) {
        guard isCurrentlyRecording, !isFinalizingRecording, takeID == currentTakeID else { return }
        logger.info("Stopping the take at the producer's request")
        remoteStopRequested = true
        stopRecording()
    }
    #endif

    /// Cleanly finalize the current recording. `completion` runs on the main
    /// queue once the writer has closed the file (or failed).
    func stopRecording(completion: (() -> Void)? = nil) {
        // Snapshot before flipping so we can tell apart "first call into the
        // engine" from "a follower racing the first one". `isFinalizingRecording`
        // is cleared only when finalization completes (success or real failure).
        let alreadyFinalizing = isFinalizingRecording
        isFinalizingRecording = true
        if !alreadyFinalizing {
            // The take's last part-interval, unless the disk watch has just
            // logged one.
            if isCurrentlyRecording, let start = intervalStartedAt, Date().timeIntervalSince(start) >= 0.5 {
                logInterval()
            }
            DiagnosticLogger.shared.log("STATE RECORDING -> FLUSHING // finalizing writer", level: .event)
        }
        timer?.cancel()
        diskWatchTimer?.cancel()
        inputWatchTimer?.cancel()
        // How the take went, for the heartbeat's lastTake, read before the
        // engine's stop clears its per-take flags.
        let takeSeconds = Int(recordingTime)
        let takeDroppedFrames = audioEngine.droppedFrameWarning
        let takeCrashBackup = SessionDiagnostics.crashBackupState(
            unavailable: audioEngine.sidecarUnavailable,
            failed: audioEngine.sidecarFailedDuringRecording,
            dropped: audioEngine.crashBackupDropped
        )
        let takeVoice = audioEngine.voiceStatus

        audioEngine.stopRecording { [weak self] result in
            guard let self = self else {
                completion?()
                return
            }
            // A follower call into the engine after the first one already
            // cleared its writer refs — engine returned noActiveRecording but
            // the file is being saved by the first call's path. Surfacing an
            // error here would be a lie. Leave the in-flight flag set; the
            // originating call will clear it.
            if alreadyFinalizing,
               case .failure(let error) = result,
               let recError = error as? RecordingError,
               case .noActiveRecording = recError {
                // Its completion waits for that call's: a quit's Stop & Save
                // that came during a recovery used to quit halfway through it.
                if self.isFinalizingRecording, let completion {
                    self.stopFollowers.append(completion)
                } else {
                    completion?()
                }
                return
            }
            // Whatever ends this stop, the calls that came during it end with it.
            let finish: () -> Void = { [weak self] in
                completion?()
                self?.releaseStopFollowers()
            }
            self.isFinalizingRecording = false
            // The disk watch or the producer stopped this take: say so with
            // whatever ends it, once. Only the first stop can have set them —
            // every stop cancels the disk watch, and the producer's stop waits
            // for no stop under way — so a swallowed follower never takes them.
            let diskReason = self.diskStopReason
            let remoteStop = self.remoteStopRequested
            let takeNote = Self.takeNote(diskReason: diskReason, remoteStop: remoteStop, voice: takeVoice)
            self.diskStopReason = nil
            self.remoteStopRequested = false
            // Recorded before any confirmation, which is modal: the heartbeat
            // keeps beating while it is up.
            let sidecarHasAudio = Self.hasRecoverableSidecar(for: self.recordedFileURL)
            self.lastTake = SessionDiagnostics.TakeInfo(
                end: SessionDiagnostics.takeEnd(result: result, sidecarHasAudio: sidecarHasAudio),
                cause: SessionDiagnostics.takeCause(
                    diskStop: diskReason != nil,
                    remoteStop: remoteStop,
                    engineStop: self.pendingDisconnectReason != nil,
                    failure: self.audioEngine.lastCaptureFailure
                ),
                seconds: takeSeconds,
                droppedFrames: takeDroppedFrames,
                interruptions: self.audioEngine.interruptionsThisTake,
                crashBackup: takeCrashBackup,
                voice: takeVoice,
                levels: SessionDiagnostics.TakeLevels(tally: self.takeTally)
            )
            // The take's summary, pinned, logged now: a confirmation below is
            // modal, and a summary logged after it would carry the time the
            // guest took to click OK. Lines stop counting from the take's start
            // once this pass is over, so its own lines about how the take
            // ended keep their offsets.
            let summaryFile: URL? = { if case .success(.some(let url)) = result { return url }; return self.recordedFileURL }()
            let summaryBytes = summaryFile
                .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?.int64Value
            let summary = self.lastTake.map {
                self.takeTally.summary(seconds: $0.seconds, fileBytes: summaryBytes, end: $0.end, cause: $0.cause,
                                       interruptions: $0.interruptions, voice: $0.voice)
            }
            if let summary { DiagnosticLogger.shared.log(summary.text, level: summary.level, pin: .summary) }
            defer {
                DiagnosticLogger.shared.endTake()
                self.takeStartedAt = nil
                self.intervalStartedAt = nil
            }
            switch result {
            case .success(.some(let url)):
                DiagnosticLogger.shared.log("STATE FLUSHING -> SAVED // \(url.lastPathComponent) · \(takeSeconds) s", level: .event)
                // Notify the user that the recording is on disk — fires for both
                // DoublEnder and DoublEnderCloud so every saved file gets a
                // system notification with a Reveal in Finder action, regardless
                // of whether an upload follows.
                Task { await NotificationService.shared.postRecordingSaved(fileURL: url) }
                #if GCS_ENABLED
                guard self.cloudUploadEnabled else {
                    // Local-only mode: identical to the non-GCS path below —
                    // the take is saved and confirmed, and nothing is uploaded.
                    self.recordingTime = 0
                    self.recordedFileURL = nil
                    self.state = .ready
                    RecordingSavedConfirmation.present(fileName: url.lastPathComponent, note: takeNote)
                    self.pendingDisconnectReason = nil
                    finish()
                    return
                }
                // The file is finalized on disk. Hand off to the uploader and
                // let the .uploading state drive the progress UI. The stop
                // button unblocks immediately via the completion call below.
                // The upload's confirmation carries the note, once.
                self.recordingTime = 0
                self.startUpload(of: url, automatic: false, note: takeNote)
                #else
                self.recordingTime = 0
                self.recordedFileURL = nil  // m10: clear stale reference after save
                self.state = .ready
                RecordingSavedConfirmation.present(fileName: url.lastPathComponent, note: takeNote)
                self.pendingDisconnectReason = nil
                finish()
                return
                #endif
            case .success(.none):
                DiagnosticLogger.shared.log("STATE FLUSHING -> IDLE // no audio captured", level: .warn)
                self.recordingTime = 0
                self.recordedFileURL = nil
                if let reason = self.pendingDisconnectReason {
                    self.state = .error(Self.noAudioCapturedMessage(reason: reason))
                } else if let diskReason {
                    // Nothing was saved, and the disk is why.
                    self.state = .error(diskReason)
                } else {
                    self.state = .ready
                }
            case .failure(let error):
                self.recordingTime = 0
                let mainOutput = self.recordedFileURL
                let disconnectReason = self.pendingDisconnectReason
                let failed = { (from: String) in
                    DiagnosticLogger.shared.log("STATE \(from) -> FAULT // \(error.localizedDescription)", level: .warn)
                    if sidecarHasAudio {
                        // The re-wrap failed; the next launch tries again.
                        self.lastTake?.end = .recoverAtLaunch
                    }
                    let message = Self.stopFailureMessage(
                        for: error,
                        mainOutput: mainOutput,
                        disconnectReason: disconnectReason
                    )
                    self.state = .error(diskReason.map { "\($0) \(message)" } ?? message)
                }
                let recovering = self.recoverSidecar(from: mainOutput, note: takeNote) { recovered in
                    if let recovered {
                        DiagnosticLogger.shared.log("STATE RECOVERING -> SAVED // \(recovered.lastPathComponent), rebuilt from the sidecar",
                                                    level: .event)
                        #if GCS_ENABLED
                        if self.cloudUploadEnabled {
                            // The recovered WAV is the take now: upload it like one
                            // that finalized. The upload's confirmation carries the
                            // note, and performUpload records the file before it
                            // starts, so a quit mid-upload is offered next launch.
                            self.startUpload(of: recovered, automatic: false, note: takeNote)
                        } else {
                            self.recordedFileURL = nil
                            self.state = .ready
                        }
                        #else
                        self.recordedFileURL = nil
                        self.state = .ready
                        #endif
                    } else {
                        failed("RECOVERING")
                    }
                    // The take ends here, not before: the file was being written.
                    self.isFinalizingRecording = false
                    self.pendingDisconnectReason = nil
                    finish()
                }
                if recovering {
                    DiagnosticLogger.shared.log("STATE FLUSHING -> RECOVERING // writer failed (\(error.localizedDescription)); rebuilding from the sidecar",
                                                level: .warn)
                    // Still the take's until its WAV is whole: no new take, no
                    // update, and a quit asks and waits for it.
                    self.isFinalizingRecording = true
                    return
                }
                failed("FLUSHING")
            }
            self.pendingDisconnectReason = nil
            finish()
        }
    }

    /// Stops called while another was under way, waiting for it (`stopRecording`).
    private var stopFollowers: [() -> Void] = []

    private func releaseStopFollowers() {
        let followers = stopFollowers
        stopFollowers = []
        followers.forEach { $0() }
    }

    /// What the Cloud heartbeat sends with each beat, to troubleshoot a
    /// session from the dashboard: this Mac, the input, the take in progress
    /// or the last one, the app's state and the Desktop's free space. See
    /// `SessionDiagnostics` for what is sent and what never is. Main thread.
    func sessionDiagnostics() -> [String: Any] {
        var payload: [String: Any] = [
            "system": SessionDiagnostics.SystemInfo.current.json,
            "appState": state.diagnosticName,
            "format": outputFormat.rawValue,
        ]
        if let input = audioEngine.inputDiagnostics() {
            payload["input"] = input.json
        }
        if isCurrentlyRecording {
            var take: [String: Any] = [
                "id": currentTakeID,
                "seconds": Int(recordingTime),
                "writing": isWritingData,
                "interrupted": audioEngine.sessionInterrupted,
                "interruptions": audioEngine.interruptionsThisTake,
                "droppedFrames": audioEngine.droppedFrameWarning,
                "crashBackup": SessionDiagnostics.crashBackupState(
                    unavailable: audioEngine.sidecarUnavailable,
                    failed: audioEngine.sidecarFailedDuringRecording,
                    dropped: audioEngine.crashBackupDropped
                ),
            ]
            if audioEngine.voiceStatus.isWarning {
                take["noVoiceSeconds"] = audioEngine.voiceStatus.secondsWithoutVoice
            }
            take.merge(recentLevels.json) { own, _ in own }
            take.merge(SessionDiagnostics.TakeLevels(tally: takeTally).json) { own, _ in own }
            payload["take"] = take
        }
        if let lastTake {
            payload["lastTake"] = lastTake.json
        }
        if let freeMB = DiskSpaceChecker.availableMegabytes(at: Self.recordingsDirectory) {
            payload["freeDiskMB"] = freeMB
        }
        #if GCS_ENABLED
        if case .uploading = state, uploadProgress.isFinite {
            payload["uploadProgress"] = (uploadProgress * 100).rounded() / 100
        }
        if let lastUploadError {
            payload["lastUploadError"] = lastUploadError
        }
        if let lastUploadResult {
            payload["lastUpload"] = lastUploadResult.rawValue
        }
        payload["waitingUploads"] = waitingUploads
        // The other inputs the guest could pick, for the producer to suggest one.
        let inputs = audioEngine.inputChoices { inputRefs.ref(for: $0) }
        if !inputs.isEmpty {
            payload["inputs"] = inputs.map(\.json)
        }
        // Before the first take there is no name in the beat yet. The one last
        // typed here helps the producer tell who is waiting.
        if !isCurrentlyRecording, lastTake == nil, let name = SessionDiagnostics.clipped(lastGuestName) {
            payload["lastName"] = name
        }
        #endif
        return payload
    }

    /// Told to the user when a take ends with nothing written, after `reason`
    /// (why it stopped) when something stopped it.
    static func noAudioCapturedMessage(reason: String?) -> String {
        let prefix = reason.map { "\($0). " } ?? ""
        return "\(prefix)No audio was captured — try again with another input."
    }

    /// Told to the user when the engine's stop fails and the sidecar was not
    /// recovered on the spot. Takes the take's main output URL rather than
    /// engine state, so tests can decide it without a capture session.
    ///
    /// Only a sidecar that holds audio is worth "your audio is safe": launch
    /// recovery deletes a header-only one without a word. The writer leaves
    /// one of those when it is torn down before any sample reaches it (canAdd
    /// or startWriting failed on the first buffer). The engine has dropped its
    /// writer by the time stop runs and reports `.noActiveRecording`, and the
    /// user is told what the no-samples stop tells them: no audio was captured.
    static func stopFailureMessage(
        for error: Error, mainOutput: URL?, disconnectReason: String?
    ) -> String {
        if hasRecoverableSidecar(for: mainOutput) {
            return "Recording was interrupted but your audio is safe. "
                + "Quit and relaunch DoublEnder to recover it as a WAV file."
        }
        if let recordingError = error as? RecordingError,
           case .noActiveRecording = recordingError {
            return noAudioCapturedMessage(reason: disconnectReason)
        }
        let prefix = disconnectReason.map { "\($0). " } ?? ""
        return "\(prefix)Failed to finalize recording: \(error.localizedDescription)"
    }

    /// The Service Monitor's `LEVEL` line, every disk-watch tick (5 s) on
    /// main and once more as the take stops: what the input delivered since
    /// the last one (`AudioEngine.drainTelemetry`), the file so far and the
    /// disk under it. Each interval goes into the take's tally.
    private func logInterval() {
        let now = Date()
        let window = audioEngine.drainTelemetry()
        let wall = intervalStartedAt.map { now.timeIntervalSince($0) } ?? 0
        intervalStartedAt = now
        takeTally.add(window, wallSeconds: wall)
        recentLevels.add(window)
        let disk = currentDiskReading(now: now, freshFree: true)
        DiagnosticLogger.shared.log(window.line(wallSeconds: wall, disk: disk),
                                    level: window.isProblem(wallSeconds: wall) ? .warn : .info)
    }

    /// The take's file and the disk under it. `freshFree` reads the free space
    /// now; otherwise a reading up to 5 s old will do.
    private func currentDiskReading(now: Date = Date(), freshFree: Bool = false) -> DiskReading {
        let size = recordedFileURL
            .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }?
            .int64Value ?? 0
        if freshFree || cachedFreeBytes.map({ now.timeIntervalSince($0.at) >= Self.diskWatchInterval }) ?? true {
            cachedFreeBytes = (now, DiskSpaceChecker.availableBytes(at: Self.recordingsDirectory))
        }
        let elapsed = takeStartedAt.map { now.timeIntervalSince($0) } ?? 0
        return DiskReading(fileBytes: size, freeBytes: cachedFreeBytes?.bytes,
                           reserveBytes: DiskSpaceChecker.minimumFreeBytes(for: outputFormat),
                           bytesPerSecond: isCurrentlyRecording && elapsed >= 5 && size > 0 ? Double(size) / elapsed : nil)
    }

    /// The `status` command, in sections, a problem shown as a warning.
    func serviceStatusLines() -> [DiagnosticLogger.Answer] {
        typealias A = DiagnosticLogger.Answer
        var lines: [A] = [.heading("INPUT")]
        lines.append(.row("DEVICE", boundInputDeviceName ?? "—"))
        if let input = audioEngine.inputDiagnostics() {
            lines.append(.row("CONNECTION", ServiceFormat.transport(input.transport)
                              + (input.manufacturer.map { " · \($0)" } ?? "")))
            if let rate = input.sampleRate {
                lines.append(rate <= 16_000
                             ? .row("SAMPLE RATE", "\(rate) Hz  LOW (Bluetooth call profile?)", level: .warn)
                             : .row("SAMPLE RATE", "\(rate) Hz"))
            } else {
                lines.append(.row("SAMPLE RATE", "— (no audio buffer yet)"))
            }
            lines.append(.row("CHANNELS", "\(input.channels.map(String.init) ?? "—") · \(input.sampleFormat ?? "—")"
                              + " · layout \(input.layout ?? "—")"))
            if input.meterMatchesFile == false {
                lines.append(.row("METER", "may differ from the file's level (unmeasured channel layout)", level: .warn))
            }
            if input.transport == "builtIn", AudioEngine.isLidClosed() {
                lines.append(.row("LID", "CLOSED: the built-in mic hears nothing", level: .warn))
            }
        }
        lines.append(.row("LEVEL", String(format: "%.0f dB on the meter", meterLevel)
                          + (meterLevel <= LevelMeter.dbFloor ? " (its floor)" : "")))

        lines.append(.heading("RECORDER"))
        lines.append(.row("STATE", state.serviceName + (isCurrentlyRecording ? " · \(recordingTime.hhmmss)" : "")))
        lines.append(.row("SESSION", audioEngine.isRebuilding ? "REBUILDING"
                          : (audioEngine.engineHealthy ? "running" : "UNHEALTHY"),
                          level: audioEngine.engineHealthy ? .info : .warn))
        lines.append(.row("OUTPUT FORMAT", outputFormat.displayName))
        if let file = recordedFileURL {
            lines.append(.row("ACTIVE FILE", file.lastPathComponent))
            let disk = currentDiskReading()
            lines.append(.row("FILE SIZE", ServiceFormat.bytes(disk.fileBytes)
                              + (disk.bytesPerSecond.map { " · \(ServiceFormat.rate($0))" } ?? "")))
        } else {
            lines.append(.row("ACTIVE FILE", "none"))
        }
        if isCurrentlyRecording {
            lines.append(isWritingData ? .row("WRITING", "yes")
                         : .row("WRITING", "NO: audio is not reaching the file", level: .warn))
            let voice = audioEngine.voiceStatus
            lines.append(.row("VOICE", voice.heard ? "heard" + (voice.secondsWithoutVoice > 0 ? ", none for \(voice.secondsWithoutVoice) s" : "")
                              : "not heard yet (\(voice.secondsWithoutVoice) s)",
                              level: voice.isWarning ? .warn : .info))
            let tally = takeTally
            lines.append(.row("THIS TAKE", "\(tally.droppedBuffers) dropped · \(tally.shortIntervals) short · "
                              + "\(tally.silentIntervals) silent · \(tally.clippedIntervals) clipped · peak \(TelemetryWindow.dBFS(tally.peak))",
                              level: tally.hasProblems ? .warn : .info))
        }
        if let warning = recordingWarning { lines.append(.row("WARNING", warning, level: .warn)) }

        lines.append(.heading("DISK"))
        let disk = currentDiskReading(freshFree: true)
        if let free = disk.freeBytes {
            var text = "\(ServiceFormat.bytes(free)) free"
            if let left = disk.secondsLeft { text += " · \(ServiceFormat.timeLeft(left)) at this take's rate" }
            lines.append(.row("FREE", text, level: free < disk.reserveBytes * 2 ? .warn : .info))
        } else {
            lines.append(.row("FREE", "could not be read", level: .warn))
        }
        return lines
    }

    /// The live status block above the pinned lines, read twice a second
    /// while the panel shows: state and input, the meter, the file and disk.
    func serviceLiveLines() -> [DiagnosticLogger.Answer] {
        typealias A = DiagnosticLogger.Answer
        let input = audioEngine.inputDiagnostics()
        var head = state.serviceName
        if isCurrentlyRecording { head = "● REC \(recordingTime.hhmmss)" }
        head += " · \(boundInputDeviceName ?? "no input")"
        if let input {
            head += " · " + (input.sampleRate.map { String(format: "%g kHz", Double($0) / 1000) } ?? "? kHz")
            head += " · \(input.channels.map { "\($0) ch" } ?? "? ch")"
        }
        let lowRate = (input?.sampleRate ?? 48_000) <= 16_000
        var lines = [A(text: head + (lowRate ? " · LOW RATE" : ""), level: lowRate ? .warn : .event)]

        let cells = 24
        let fraction = max(0, min(1, (meterLevel - LevelMeter.dbFloor) / -LevelMeter.dbFloor))
        let lit = Int((fraction * Float(cells)).rounded())
        let bar = String(repeating: "█", count: lit) + String(repeating: "░", count: cells - lit)
        var level = "LEVEL [\(bar)] " + (meterLevel <= LevelMeter.dbFloor ? String(format: "≤%.0f dB", LevelMeter.dbFloor)
                                                                      : String(format: "%.0f dB", meterLevel))
        var levelWarn = false
        if isCurrentlyRecording {
            let voice = audioEngine.voiceStatus
            level += voice.heard ? " · voice heard" : " · no voice yet"
            levelWarn = voice.isWarning
        }
        lines.append(A(text: level, level: levelWarn ? .warn : .info))

        let disk = currentDiskReading()
        var diskText = "DISK "
        if isCurrentlyRecording {
            diskText += ServiceFormat.bytes(disk.fileBytes)
            if let rate = disk.bytesPerSecond { diskText += " @ \(ServiceFormat.rate(rate))" }
            diskText += " · "
        }
        diskText += disk.freeBytes.map { "\(ServiceFormat.bytes($0)) free" } ?? "free ?"
        if let left = disk.secondsLeft { diskText += " (\(ServiceFormat.timeLeft(left)))" }
        var diskWarn = false
        if isCurrentlyRecording {
            let tally = takeTally
            diskText += " · \(tally.droppedBuffers) dropped"
            if !isWritingData { diskText += " · NOT WRITING" }
            diskWarn = tally.droppedBuffers > 0 || !isWritingData
        }
        lines.append(A(text: diskText, level: diskWarn ? .warn : .info))
        return lines
    }

    /// The `inputs` command (`AudioEngine.serviceInputLines`).
    func serviceInputLines() -> [DiagnosticLogger.Answer] {
        audioEngine.serviceInputLines()
    }

    /// Re-wrap a `.pcmrec` sidecar into a WAV when the main writer could not
    /// finalize, off the main thread (`PCMSidecar.recoverFailedTake`). False
    /// when there is nothing this copy may recover, and then `done` is never
    /// called; otherwise `done` gets the recovered file, or nil, on the main
    /// thread. `note` goes on the saved confirmation, as for a finalized
    /// take. With cloud upload on, the caller uploads the file and the
    /// upload's confirmation takes the note instead.
    ///
    /// The sidecar stays locked throughout: the engine hands it over still
    /// open (`takeSidecarOfFailedTake`), and is closed once the conversion is
    /// over. A sidecar the engine had already closed is locked here, and one
    /// another copy of the app holds is left to it. `AppActivity`'s
    /// `.recovering` is held meanwhile, as for a recovery at launch.
    private func recoverSidecar(from mainOutput: URL?, note: String? = nil,
                                done: @escaping (URL?) -> Void) -> Bool {
        let held = audioEngine.takeSidecarOfFailedTake()
        guard let mainOutput else {
            held?.close()
            return false
        }
        let sidecarURL = PCMSidecar.url(for: mainOutput)
        guard PCMSidecar.hasRecoverableContent(at: sidecarURL) else {
            held?.close()
            return false
        }
        let release: () -> Void
        if let held {
            release = { held.close() }
        } else {
            switch InUseLock.take(sidecarURL) {
            case .taken(let lock):
                release = { lock.release() }
            case .heldElsewhere:
                logger.info("Another copy of the app holds this take's sidecar; leaving it to that one")
                return false
            case .unavailable:
                return false
            }
        }
        AppActivity.shared.begin(.recovering)
        PCMSidecar.recoverFailedTake(sidecarURL: sidecarURL, mainOutput: mainOutput, release: release) { result in
            AppActivity.shared.end(.recovering)
            switch result {
            case .success(let recovered):
                Task { await NotificationService.shared.postRecordingSaved(fileURL: recovered) }
                #if GCS_ENABLED
                // Local-only mode mirrors the Local build's confirmation. With
                // cloud on, the caller uploads the file, and the upload's own
                // confirmation (with the note) is the one the user sees.
                if !self.cloudUploadEnabled {
                    RecordingSavedConfirmation.present(fileName: recovered.lastPathComponent, note: note)
                }
                #else
                RecordingSavedConfirmation.present(fileName: recovered.lastPathComponent, note: note)
                #endif
                done(recovered)
            case .failure(let error):
                logger.error("Sidecar recovery failed: \(error.localizedDescription, privacy: .public)")
                DiagnosticLogger.shared.log("SIDECAR REBUILD FAILED // \(error.localizedDescription); the sidecar stays for the next launch",
                                            level: .warn)
                done(nil)
            }
        }
        return true
    }

    /// Returns the sentence that tells the user where this left them.
    private func switchToFallbackInputAfterLoss() -> String {
        audioEngine.refreshDevices()
        // The same choice as a launch: the lost input is gone from the list,
        // so this is the system default when it is a real mic, then the
        // built-in mic unless the lid is closed. Until 2026-11-19 it was the
        // built-in mic whenever there was one, lid closed or not.
        if let fallback = startingDevice() {
            selectedInputDeviceID = fallback.uniqueID
            let isBuiltIn = fallback.uniqueID == audioEngine.builtInInputDevice()?.uniqueID
            return Self.fallbackInputMessage(audioEngine.inputCandidate(for: fallback), isBuiltIn: isBuiltIn)
        } else {
            audioEngine.start()
            return Self.fallbackInputMessage(nil, isBuiltIn: false)
        }
    }

    /// Told to the user after an input is lost. A Mac with no built-in mic
    /// falls back to whatever else is attached, so this names what it got, and
    /// says so when that is a dock's audio port, which only records noise
    /// unless something is plugged into it.
    static func fallbackInputMessage(_ input: InputCandidate?, isBuiltIn: Bool) -> String {
        guard let input else { return "No other input is available." }
        if isBuiltIn { return "Switched to the built-in microphone." }
        if InputRanking.isDockPort(input) {
            return "Switched to \(input.name), a dock's audio port. Choose another input unless your microphone is connected to it."
        }
        return "Switched to \(input.name)."
    }

    private func presentDisconnectAlert(reason: String, fallback: String) {
        guard shouldPresentInputLossAlert() else { return }
        guard !isShowingModalAlert else { return }
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .darkAqua)
        alert.alertStyle = .warning
        alert.messageText = "Microphone disconnected"
        alert.informativeText = "\(reason). Your recording has been stopped and saved if possible. \(fallback)"
        alert.addButton(withTitle: "OK")
        isShowingModalAlert = true
        ModalGate.run { alert.runModal() }
        isShowingModalAlert = false
    }

    private func presentInputLostWhileIdleAlert(fallback: String) {
        guard shouldPresentInputLossAlert() else { return }
        guard !isShowingModalAlert else { return }
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .darkAqua)
        alert.alertStyle = .warning
        alert.messageText = "Microphone disconnected"
        alert.informativeText = "The selected input is no longer available. \(fallback)"
        alert.addButton(withTitle: "OK")
        isShowingModalAlert = true
        ModalGate.run { alert.runModal() }
        isShowingModalAlert = false
    }

    private func shouldPresentInputLossAlert() -> Bool {
        let now = Date()
        if let last = lastInputLossAlertAt,
           now.timeIntervalSince(last) < Self.inputLossAlertCooldown {
            return false
        }
        lastInputLossAlertAt = now
        return true
    }

    /// Abort the current recording without finalizing — used by the
    /// "Quit Without Saving" path. The partial file and its recovery
    /// sidecar are both deleted so a future launch doesn't surface them.
    func abortRecording(completion: (() -> Void)? = nil) {
        DiagnosticLogger.shared.log("STATE RECORDING -> ABORTED // discarding take", level: .warn)
        DiagnosticLogger.shared.endTake()
        takeStartedAt = nil
        intervalStartedAt = nil
        timer?.cancel()
        diskWatchTimer?.cancel()
        inputWatchTimer?.cancel()
        pendingDisconnectReason = nil
        diskStopReason = nil
        remoteStopRequested = false
        let url = recordedFileURL

        audioEngine.cancelRecording { [weak self] in
            if let url = url {
                try? FileManager.default.removeItem(at: url)
            }
            self?.recordingTime = 0
            self?.recordedFileURL = nil
            // No state mutation needed — the app is about to terminate.
            completion?()
        }
    }

    /// Clear session-scoped settings on clean app termination so the next
    /// launch starts fresh with the default DoublEnder_<timestamp> pattern.
    /// Called from AppDelegate.applicationWillTerminate. Sticky settings
    /// (output format, selected mic) are intentionally preserved. The notes
    /// field isn't persisted, so nothing to clear there.
    ///
    /// We hit UserDefaults directly rather than mutating `filenameBase` —
    /// that property's didSet would re-write the key with an empty string.
    func clearSessionSettings() {
        defaults.removeObject(forKey: Self.filenameBaseKey)
    }

    /// Called from `applicationWillFinishLaunching` — before the VM is
    /// initialised — so that a crash or force-quit in a prior session doesn't
    /// leave a stale custom filename in UserDefaults for the next launch.
    static func eraseSessionDefaults(in defaults: UserDefaults = .app) {
        defaults.removeObject(forKey: filenameBaseKey)
        #if GCS_ENABLED
        // One-time cleanup of the 2.1.0 persisted cloud preference. Cloud is
        // always on at launch now, so a stored value must not linger and must
        // never be honoured.
        defaults.removeObject(forKey: legacyCloudEnabledKey)
        #endif
    }

    /// Directory recordings are written to. Shared with AppDelegate's
    /// crash-recovery scan so the two never disagree on where to look.
    static var recordingsDirectory: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
    }

    private func makeRecordingURL(nameOverride: String? = nil) -> URL {
        let ext = outputFormat.fileExtension
        let dir = Self.recordingsDirectory

        // Name-prompt path: the user-entered name *is* the filename.
        // No timestamp. Collisions get _2, _3, … so a guest recorded twice
        // doesn't clobber the first take.
        if let override = nameOverride,
           !Self.sanitizedRecordingName(from: override).isEmpty {
            let stem = Self.sanitizedRecordingName(from: override)
            var candidate = dir.appendingPathComponent("\(stem).\(ext)")
            var n = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = dir.appendingPathComponent("\(stem)_\(n).\(ext)")
                n += 1
            }
            return candidate
        }

        let formatter = DateFormatter()
        // POSIX locale prevents locale-specific characters (am/pm, RTL
        // markers, non-Gregorian calendars) from appearing in filenames.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // Millisecond precision shrinks the same-timestamp collision window
        // from 1 second to 1 ms — effectively impossible in practice.
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        let prefix = filenameBase.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = prefix.isEmpty ? Self.defaultRecordingPrefix : prefix
        let timestamp = formatter.string(from: Date())

        // De-duplicate defensively: if two recordings land on the exact same
        // millisecond (or a stale file already exists), append _2, _3, …
        var candidate = dir.appendingPathComponent("\(base)_\(timestamp).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base)_\(timestamp)_\(n).\(ext)")
            n += 1
        }
        return candidate
    }

    #if GCS_ENABLED
    /// Every take still to be uploaded (`PendingUploads`), kept across quits.
    private lazy var uploads = PendingUploadStore(defaults: defaults)

    /// Takes not to upload by themselves before the next launch. At launch that
    /// is every take an earlier run left: they are the launch question's to
    /// offer, and UPLOAD takes them off. SKIP leaves them here, and the next
    /// launch offers them again.
    private var putOffUntilNextLaunch: Set<String> = []
    /// Automatic attempts at each take, this run (`AutomaticUpload`).
    private var automaticAttempts: [String: Int] = [:]
    private var lastAutomaticStart: Date?
    private var automaticRetryScheduled = false
    /// Something happened that may let a waiting take upload by itself: the
    /// connection came back, or an upload succeeded.
    private var automaticUploadWanted = false
    /// The upload under way started by itself, so LATER can put it off.
    @Published private(set) var isAutomaticUpload = false
    /// The upload under way, for LATER.
    private var uploadTask: Task<Void, Never>?
    /// Takes waiting to upload, besides the one uploading, for the faceplate.
    @Published private(set) var waitingUploads = 0

    /// Records `file` as waiting to be uploaded, before its upload starts.
    /// Called on the main thread by everything that starts one, so the record
    /// is there whatever happens next. `performUpload` used to be the only
    /// place it was written, from its background task; a quit during a take
    /// answered "Stop & Save" ends the app in the same moment that task
    /// starts, and a write made from another thread as the process exits is
    /// lost. The take was then on the Desktop with nothing to say it had
    /// never been uploaded.
    private func rememberUpload(of file: URL) {
        uploads.change { $0.add(file) }
    }

    private func refreshWaitingUploads() {
        var uploading: String?
        if case .uploading = state { uploading = recordedFileURL?.path }
        waitingUploads = uploads.current.paths.filter {
            $0 != uploading && !AutomaticUpload.isUploadingElsewhere($0)
        }.count
    }

    /// True when any take from this run or an earlier one is still waiting on
    /// disk to be uploaded. The Guest build offers to uninstall at quit only
    /// when every take has been uploaded, so an unfinished take is never
    /// stranded without the app that can upload it.
    var hasUnuploadedTakes: Bool {
        uploads.current.items.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Launch

    /// The takes an earlier run left waiting whose files are gone (moved off
    /// the Desktop, deleted), forgotten now, for the launch to tell the guest
    /// (`MissingTakesNotice`). Call before `takesWaitingToUpload`, which would
    /// forget them without a word.
    func forgetMissingTakes() -> [URL] {
        let missing = uploads.change { $0.removeMissing { FileManager.default.fileExists(atPath: $0) } }
        refreshWaitingUploads()
        return missing.map { URL(fileURLWithPath: $0.path) }
    }

    /// The takes an earlier run left waiting whose files are still there, for
    /// the launch question. The others are forgotten. A take another copy of
    /// the app is uploading is kept but not offered: that copy crosses it off.
    func takesWaitingToUpload() -> [URL] {
        let waiting = uploads.change { $0.dropMissing { FileManager.default.fileExists(atPath: $0) } }
        refreshWaitingUploads()
        return waiting
            .filter { !AutomaticUpload.isUploadingElsewhere($0.path) }
            .map { URL(fileURLWithPath: $0.path) }
    }

    /// A take recovered at launch joins the takes waiting: offered with them,
    /// and kept, like them, until it is uploaded.
    func waitToUpload(_ file: URL) {
        rememberUpload(of: file)
        putOffUntilNextLaunch.insert(file.path)
        refreshWaitingUploads()
    }

    /// UPLOAD at launch: the takes waiting upload, one after another.
    func uploadWaitingTakes() {
        guard cloudUploadEnabled else { return }
        let waiting = uploads.current.items.filter {
            FileManager.default.fileExists(atPath: $0.path) && !AutomaticUpload.isUploadingElsewhere($0.path)
        }
        putOffUntilNextLaunch.subtract(waiting.map(\.path))
        guard let first = waiting.first else { return }
        // The rest follow by themselves, once this one is through.
        startUpload(of: URL(fileURLWithPath: first.path), automatic: false)
    }

    /// SKIP at launch: the takes stay, are not uploaded before the next launch,
    /// and are offered again then. SKIP used to forget them for good.
    func putOffWaitingTakesUntilNextLaunch() {
        putOffUntilNextLaunch.formUnion(uploads.current.paths)
        refreshWaitingUploads()
    }

    // MARK: Uploading

    /// Manual retry from the upload-failed error view. The local file is
    /// untouched — re-attempt only the upload, no new recording.
    func retryUpload() {
        guard cloudUploadEnabled else { return }
        guard let fileURL = recordedFileURL else {
            state = .error("No recording found to upload")
            return
        }
        startUpload(of: fileURL, automatic: false)
    }

    /// Resume an upload the previous session left pending.
    func resumePendingUpload(fileURL: URL) {
        startUpload(of: fileURL, automatic: false)
    }

    /// Every upload starts here, on the main thread. The take is locked for as
    /// long as its upload runs (`InUseLock`), so another copy of the app does
    /// not offer it or upload it too (`AutomaticUpload.isUploadingElsewhere`);
    /// one that another copy has locked is left to that copy.
    private func startUpload(of file: URL, automatic: Bool, note: String? = nil) {
        guard cloudUploadEnabled else { return }
        let lock: InUseLock?
        switch InUseLock.take(file) {
        case .taken(let taken):
            lock = taken
        case .heldElsewhere:
            logger.info("Another copy of the app is uploading this take; leaving it to that one")
            if case .uploadFailed(let failed) = state, failed == file {
                recordedFileURL = nil
                state = .ready
            }
            refreshWaitingUploads()
            return
        case .unavailable:
            // Gone, most likely: the upload says so as it always did.
            lock = nil
        }
        let before = state
        recordedFileURL = file
        uploadProgress = 0
        lastUploadResult = nil
        isAutomaticUpload = automatic
        state = .uploading
        rememberUpload(of: file)
        refreshWaitingUploads()
        uploadTask = Task {
            await self.performUpload(note: note, automatic: automatic, before: before)
            lock?.release()
        }
    }

    /// LATER. On a failed upload's card it goes back to the recorder; on an
    /// upload that started by itself it stops that upload. Either way the take
    /// waits, and uploads by itself when the connection comes back or once
    /// another upload succeeds. A take the guest has just stopped uploads
    /// without a LATER, as it always did.
    func uploadLater() {
        switch state {
        case .uploadFailed:
            recordedFileURL = nil
            state = .ready
        case .uploading where isAutomaticUpload:
            automaticUploadWanted = false
            // performUpload sees the cancellation and goes back to the recorder.
            uploadTask?.cancel()
        default:
            return
        }
        refreshWaitingUploads()
    }

    /// Starts the oldest waiting take, if one may upload by itself now
    /// (`AutomaticUpload`). Main thread.
    private func considerAutomaticUpload() {
        guard automaticUploadWanted else { return }
        var idle = false
        switch state {
        case .ready, .uploadFailed: idle = startWait == nil && !isFinalizingRecording
        default: break
        }
        let now = Date()
        let situation = AutomaticUpload.Situation(
            cloudOn: cloudUploadEnabled, idle: idle, dialogUp: ModalGate.isPresenting,
            networkReady: MainActor.assumeIsolated { CloudConnectivity.shared.isReady },
            lastStart: lastAutomaticStart, now: now)
        guard AutomaticUpload.mayStart(situation) else {
            // Only too soon after the last one: try again when it is not.
            var soon = situation
            soon.lastStart = nil
            if AutomaticUpload.mayStart(soon), let last = lastAutomaticStart, !automaticRetryScheduled {
                automaticRetryScheduled = true
                let wait = AutomaticUpload.minimumGap - now.timeIntervalSince(last)
                MainActor.assumeIsolated {
                    MainRunLoop.perform(after: max(wait, 1)) { [weak self] in
                        self?.automaticRetryScheduled = false
                        self?.considerAutomaticUpload()
                    }
                }
            }
            return
        }
        guard let next = AutomaticUpload.next(in: uploads.current, skipped: putOffUntilNextLaunch,
                                              attempts: automaticAttempts,
                                              exists: { FileManager.default.fileExists(atPath: $0) }) else {
            automaticUploadWanted = false
            return
        }
        automaticUploadWanted = false
        lastAutomaticStart = now
        automaticAttempts[next.path, default: 0] += 1
        logger.info("Uploading a waiting take by itself")
        startUpload(of: URL(fileURLWithPath: next.path), automatic: true)
    }

    /// The connection came back, or an upload went through: a waiting take
    /// may upload now. Called on the main thread.
    private func automaticUploadMayBePossible() {
        automaticUploadWanted = true
        considerAutomaticUpload()
    }

    /// Category + HTTP status distilled from an upload failure, for diagnostics
    /// logging (FR-004). Deliberately excludes the GCS response body (which can
    /// echo the object path / service-account email) and never touches the
    /// signed URL or key material — only a fixed category label and the numeric
    /// status reach the log.
    private static func uploadErrorSummary(_ error: Error) -> (label: String, status: Int?) {
        if let ue = error as? Uploader.UploaderError {
            switch ue {
            case .server(let status, _): return ("server", status)
            case .missingKeyFile:        return ("missingKeyFile", nil)
            case .malformedKeyFile:      return ("malformedKeyFile", nil)
            case .invalidPrivateKey:     return ("invalidPrivateKey", nil)
            case .signingFailed:         return ("signingFailed", nil)
            case .integrityMismatch:     return ("integrity-mismatch", nil)
            case .integrityUnverified:   return ("integrity-unverified", nil)
            }
        }
        if let urlError = error as? URLError {
            return ("network:\(urlError.code.rawValue)", nil)
        }
        if error is CancellationError {
            return ("cancelled", nil)
        }
        return ("other", nil)
    }

    /// True when a failed upload's HTTP status is in the request-validity
    /// failure class where a badly-skewed client clock is a plausible cause.
    /// Confirmed against the GCS XML API status reference: a clock that fell
    /// behind yields 400 (`ExpiredToken`); a clock that ran ahead yields 403
    /// (`RequestTimeTooSkewed`) — and 403 also covers `SignatureDoesNotMatch`.
    /// 5xx and network errors are excluded so the clock hint never fires when
    /// the clock is fine.
    private static func statusSuggestsClockSkew(_ status: Int?) -> Bool {
        status == 400 || status == 403
    }

    /// Set when the guest quit during a take and chose Stop & Save: the app
    /// stayed open for the upload, and quits once the guest has seen it
    /// succeed. A failure calls it off. Main thread.
    var quitWhenUploaded = false

    /// `CloudConnectivity.isReady`, readable off the main queue, for the waits
    /// between an upload's attempts (`UploadRetry`).
    private let networkReadiness = NetworkReadiness()

    /// A hop to the main queue that nothing waits for, for an upload's
    /// bookkeeping. The queue is serial, so the hops land in the order sent.
    private func onMainQueue(_ work: @escaping () -> Void) {
        DispatchQueue.main.async { work() }
    }

    /// Upload the saved local file via a resumable session, retrying with
    /// exponential backoff (2s, 4s, 8s). Each retry RESUMES from GCS's committed
    /// offset rather than restarting (FR-003). The pending record is persisted
    /// up front (path only) so an interruption before initiation still restarts
    /// next launch, then upgraded with the session URI so an interruption after
    /// initiation resumes. `note` goes on the confirmation that ends this call,
    /// success or failure; a later retry is a new call and doesn't repeat it.
    ///
    /// `automatic`: the upload started by itself (`considerAutomaticUpload`).
    /// It tells nobody of a failure: the take goes on waiting, and the app goes
    /// back to `before`. LATER stops it.
    private func performUpload(note: String? = nil, automatic: Bool = false, before: AppState = .ready) async {
        guard let fileURL = recordedFileURL else {
            await MainActor.run { self.state = .error("No recording found to upload") }
            return
        }
        // Back to the recorder, or to the card that was up, with the take
        // still waiting: LATER (`stopped`), or an automatic upload that failed.
        let putOff = { (stopped: Bool) in
            MainRunLoop.deliver {
                // Before the state changes: the beat it sends reports this.
                self.lastUploadResult = stopped ? .deferred : .failed
                self.isAutomaticUpload = false
                if !stopped, automatic, case .uploadFailed(let earlier) = before {
                    self.recordedFileURL = earlier
                    self.state = .uploadFailed(earlier)
                } else {
                    self.recordedFileURL = nil
                    self.state = .ready
                }
                self.refreshWaitingUploads()
            }
        }

        // Whoever started this upload has recorded the file already
        // (`rememberUpload`), on the main thread. Once more here costs nothing
        // and keeps the guarantee where the upload is: a crash before a
        // session opens still leaves something for the next-launch prompt.
        rememberUpload(of: fileURL)
        // The Service Monitor's upload lines carry the same sanitized summary
        // as the system log, and the file's name, which `dump` alone takes out.
        let diag = DiagnosticLogger.shared
        diag.log("UPLOAD START // \(fileURL.lastPathComponent) (\(automatic ? "automatic" : "by the guest"))", level: .event)

        // The waits between attempts, and whether one is spent (`UploadRetry`).
        var retry = UploadRetry()
        var attempt = 0
        // Nothing from here to the end of the transfer waits for the main
        // queue: a modal dialog opened from one of its blocks ("Microphone
        // disconnected", after the very stop that started this upload) holds
        // it until someone clicks, and the upload must not sit behind that.
        // These hops are fire-and-forget; the queue is serial, so they land
        // in order, ahead of the state change that ends the upload.
        onMainQueue { self.lastUploadError = nil }

        while true {
            if Task.isCancelled {
                diag.log("UPLOAD PUT OFF // the take waits")
                putOff(true)
                return
            }
            onMainQueue { self.state = .uploading }
            let attemptStart = Date()
            do {
                // Establish or resume the resumable session. Once initiated, the
                // session URI + CRC32C are persisted so a later attempt (this
                // loop or a relaunch) resumes from GCS's committed offset.
                let sessionURI: URL
                let crc: String
                // Only a session opened for this very file: another file's
                // holds that file's bytes and checksum.
                if let session = uploads.current.record(for: fileURL)?.session(for: fileURL) {
                    sessionURI = session.uri
                    crc = session.crc32c
                } else {
                    let began = try await uploader.beginUpload(fileURL: fileURL)
                    sessionURI = began.sessionURI
                    crc = began.crc32c
                    uploads.change {
                        $0.update(PendingUpload(path: fileURL.path, sessionURI: sessionURI.absoluteString,
                                                crc32c: crc))
                    }
                }

                try await uploader.continueUpload(fileURL: fileURL,
                                                  sessionURI: sessionURI,
                                                  crc32cBase64: crc)

                // This take only: others may be waiting behind it.
                uploads.change { $0.remove(fileURL) }
                // Cloud Storage has the take, checked against its CRC32C, so the
                // Desktop copy goes. Only now that it has left the list: a take
                // still on the list with its file gone would be reported
                // missing at the next launch.
                let removedLocally = UploadedTake.deleteLocalCopy(at: fileURL)
                diag.log("UPLOAD DONE // \(fileURL.lastPathComponent) · attempt \(attempt + 1) · "
                         + (removedLocally ? "deleted from this Mac" : "could not delete it from this Mac"),
                         level: removedLocally ? .event : .warn)
                // From the run loop, not a main actor job: the confirmation is
                // modal, and from a job it would hold the main queue for as
                // long as it went unanswered (`MainRunLoop`).
                MainRunLoop.deliver {
                    self.lastUploadError = nil
                    self.lastUploadResult = .done
                    self.recordingTime = 0
                    self.recordedFileURL = nil
                    self.isAutomaticUpload = false
                    self.automaticAttempts[fileURL.path] = nil
                    self.state = .ready
                    self.refreshWaitingUploads()
                    let quitting = self.quitWhenUploaded
                    self.quitWhenUploaded = false
                    // Persistent, app-controlled confirmation — blocks until
                    // the user clicks OK (notifications can't guarantee this).
                    // After any dialog already up, such as "Microphone
                    // disconnected" from the stop that started this upload.
                    ModalGate.afterDialogs {
                        UploadConfirmation.present(success: true,
                                                   fileName: fileURL.lastPathComponent,
                                                   note: Self.uploadedNote(note, quitsAfter: quitting),
                                                   keptLocally: !removedLocally)
                        // The guest asked to quit, and the app stayed for this.
                        if quitting {
                            NSApp.terminate(nil)
                            return
                        }
                        // The connection works: a take waiting behind this one goes next.
                        self.automaticUploadMayBePossible()
                    }
                }
                return
            } catch {
                // LATER on an upload that started by itself.
                if Task.isCancelled {
                    diag.log("UPLOAD PUT OFF // the take waits")
                    putOff(true)
                    return
                }
                // Diagnostics (FR-004): log a sanitized summary only — HTTP
                // status, error category, attempt number, backoff, elapsed —
                // never the signed URL, session URI, key material, response
                // body, or any file path / guest name.
                let summary = Self.uploadErrorSummary(error)
                let statusText = summary.status.map(String.init) ?? "—"
                let elapsedText = String(format: "%.1fs", Date().timeIntervalSince(attemptStart))
                // The same sanitized summary is all the heartbeat reports.
                let uploadError = summary.status.map { "\(summary.label) \($0)" } ?? summary.label
                onMainQueue { self.lastUploadError = uploadError }
                // Cloud Storage no longer has the session (they last a week), or
                // it refused the file's checksum: nothing sent to it will ever
                // succeed. Forget it, and the next attempt opens a new one and
                // sends the file again (`PendingUpload.sessionIsSpent`).
                let checksumRejected: Bool
                if case .integrityMismatch? = error as? Uploader.UploaderError {
                    checksumRejected = true
                } else {
                    checksumRejected = false
                }
                if PendingUpload.sessionIsSpent(status: summary.status, checksumRejected: checksumRejected) {
                    let dropped = uploads.change { uploads -> Bool in
                        guard let record = uploads.record(for: fileURL), record.sessionURI != nil else { return false }
                        uploads.update(record.withoutSession)
                        return true
                    }
                    if dropped {
                        logger.warning("Upload session spent (\(summary.label, privacy: .public), HTTP \(statusText, privacy: .public)); the next attempt starts a new one.")
                    }
                }
                // Deterministic failures (integrity mismatch, credential/signing)
                // won't fix by re-sending — fail now, keep the local file.
                let nonRetryable = (error as? Uploader.UploaderError)?.isNonRetryable ?? false
                let wait = retry.next(after: error, nonRetryable: nonRetryable,
                                      networkReady: networkReadiness.isReady)
                guard wait != .giveUp else {
                    diag.log("UPLOAD FAILED // \(summary.label), status \(statusText), after \(attempt + 1) attempt(s)"
                             + (Self.statusSuggestsClockSkew(summary.status) ? " · check the Mac's date & time" : ""),
                             level: .warn)
                    logger.error("Upload failed after \(attempt + 1, privacy: .public) attempt(s): \(summary.label, privacy: .public), status \(statusText, privacy: .public), \(elapsedText, privacy: .public). Recording kept on Desktop; pending upload persisted for next launch.")
                    if Self.statusSuggestsClockSkew(summary.status) {
                        logger.error("Upload rejected with HTTP \(statusText, privacy: .public). If this keeps happening, a common cause is the Mac's date & time being off by more than ~15 minutes — check System Settings › General › Date & Time.")
                    }
                    // An upload that started by itself says nothing: the take
                    // goes on waiting.
                    if automatic {
                        putOff(false)
                        return
                    }
                    MainRunLoop.deliver {
                        // The quit that waited for this is called off: the
                        // card says what happened, and RETRY UPLOAD is there.
                        self.quitWhenUploaded = false
                        self.isAutomaticUpload = false
                        self.lastUploadResult = .failed
                        self.refreshWaitingUploads()
                        self.state = .uploadFailed(fileURL)
                        ModalGate.afterDialogs {
                            UploadConfirmation.present(success: false,
                                                       fileName: fileURL.lastPathComponent,
                                                       note: note)
                        }
                    }
                    return
                }
                attempt += 1
                // Stay in .uploading across the wait so the UI shows a resume
                // in progress rather than a flash of failure. A wait that is
                // called off (LATER) ends at the top of the loop.
                switch wait {
                case .backoff(let delay):
                    diag.log("UPLOAD ATTEMPT \(attempt) FAILED // \(summary.label), status \(statusText), \(elapsedText) · retry in \(delay) s",
                             level: .warn)
                    logger.warning("Upload attempt \(attempt, privacy: .public) failed: \(summary.label, privacy: .public), status \(statusText, privacy: .public), \(elapsedText, privacy: .public). Resuming in \(delay, privacy: .public)s.")
                    try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                case .network:
                    diag.log("UPLOAD ATTEMPT \(attempt) FAILED // no connection (\(summary.label)) · waiting for it, up to \(UploadRetry.networkWaitLimit) s in all",
                             level: .warn)
                    logger.warning("Upload attempt \(attempt, privacy: .public) failed with no connection: \(summary.label, privacy: .public), \(elapsedText, privacy: .public). Resuming when the connection is back.")
                    let readiness = networkReadiness
                    try? await retry.waitForNetwork(isReady: { readiness.isReady },
                                                    sleep: { try await Task.sleep(nanoseconds: $0 * 1_000_000_000) })
                case .giveUp:
                    break
                }
            }
        }
    }
    #endif

    func reset() {
        timer?.cancel()
        diskWatchTimer?.cancel()
        inputWatchTimer?.cancel()
        pendingDisconnectReason = nil
        diskStopReason = nil
        remoteStopRequested = false
        if audioEngine.isRecordingActive {
            audioEngine.abandonStaleRecordingState()
        }
        finishReset()
    }

    private func finishReset() {
        audioEngine.clearStaleRecordingSessionIfNeeded()
        audioEngine.clearLastError()
        state = .ready
        recordingTime = 0
        #if GCS_ENABLED
        uploadProgress = 0
        #endif
        recordedFileURL = nil
        audioEngine.start()
    }

    /// True when the `.pcmrec` sidecar for the given main output URL holds
    /// audio, meaning launch-time recovery can re-wrap the take into a WAV.
    /// A header-only sidecar doesn't count: recovery discards it.
    private static func hasRecoverableSidecar(for mainOutput: URL?) -> Bool {
        guard let mainOutput else { return false }
        return PCMSidecar.hasRecoverableContent(at: PCMSidecar.url(for: mainOutput))
    }
}

extension TimeInterval {
    var hhmmss: String {
        let total = Int(self)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

/// The launch chooser's list: a radio button per input. Radio buttons that
/// share a superview and an action act as one group. Main thread only, like
/// the view model that makes it.
private final class InputChoiceList: NSObject {
    let view = NSStackView()
    private let uids: [String]
    private(set) var selectedUID: String?

    init(choices: [InputCandidate], current: String) {
        uids = choices.map(\.uniqueID)
        super.init()
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        let selected = uids.contains(current) ? current : uids.first
        for (index, input) in choices.enumerated() {
            let button = NSButton(radioButtonWithTitle: LaunchInputChooserWords.label(input, isCurrent: input.uniqueID == current),
                                  target: self, action: #selector(picked(_:)))
            button.tag = index
            button.state = input.uniqueID == selected ? .on : .off
            view.addArrangedSubview(button)
        }
        selectedUID = selected
        view.setFrameSize(view.fittingSize)
    }

    @objc private func picked(_ sender: NSButton) {
        selectedUID = uids[sender.tag]
    }
}
