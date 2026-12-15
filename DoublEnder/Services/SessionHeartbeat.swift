import Foundation
import CoreAudio
import CoreMedia
import OSLog

// The heartbeat is Cloud-only: compiled into Cloud builds and stripped
// entirely from the public Local build, like the other #if GCS_ENABLED
// surfaces in the shared tree. What it reports about the Mac, the input and
// the take (`SessionDiagnostics`, below it) compiles into every build, so the
// tests hold it to its privacy rules; only the heartbeat sends it.
#if GCS_ENABLED
private let logger = Logger(subsystem: "io.github.sevmorris.DoublEnder", category: "SessionHeartbeat")

/// Fire-and-forget session heartbeat to the dashboard Worker's `/ingest`
/// endpoint. Lets a producer see live sessions as Recording / Idle / Stale.
///
/// Pull-based by design: this instance beats its current state on a fixed
/// cadence; the Worker derives STALE from the *absence* of beats (no heartbeat
/// within its stale window) and TTL-expires a dead instance. So a crash needs
/// no "I died" message — the beats simply stop.
///
/// Reporting model:
///   • recording  → beat "recording" every `intervalSeconds`.
///   • uploading  → beat "idle" every `intervalSeconds` for as long as the
///     upload runs (`HeartbeatSchedule`); the diagnostics say how far along.
///   • open, nothing recorded yet → beat "idle", so the producer can check the
///     guest's Mac and input before the take.
///   • stopped/any non-recording state (while the app stays open) → beat
///     "idle", so a clean stop reads Recording→Idle on the dashboard while a
///     mid-recording crash reads Recording→Stale (beats stop). That distinction
///     is the whole point of the dashboard, so "idle" is sent explicitly rather
///     than letting a still-"recording" beat age to stale.
///
/// Auth is a Cloudflare Access **service token** (CF-Access-Client-Id /
/// CF-Access-Client-Secret) validated by Access at the edge. The id/secret and
/// the ingest URL come from Info.plist keys injected at build time from a
/// gitignored file (see release-cloud-from-local.sh) — never literals in
/// source. When any is absent/empty (dev builds without the injection, and —
/// via the compile gate — every Local build) the heartbeat is fully inert.
///
/// Off the audio-critical path: every send is a detached URLSession task; a dead
/// dashboard produces one log line and never blocks or delays recording
/// start/stop or the state machine.
///
/// What a beat brings back is what the producer asked for: a stop, naming the
/// take, and commands (`RemoteCommand`). The app is never listening: a request
/// waits on the Worker for the next beat, so it arrives within
/// `intervalSeconds`, at no cost in extra KV writes. The app says in each beat
/// which commands it takes, and what became of those it was given.
final class SessionHeartbeat {
	static let shared = SessionHeartbeat()

	private init() {}

	/// Stable per app launch → one dashboard row per running Cloud instance.
	private let sessionId = UUID().uuidString
	/// Beat every 5 s, so what the producer sends arrives within about 5 s.
	/// Until 2026-12 it was 30 s, and a reminder or a stop could take half a
	/// minute. Each beat is a write the Worker pays for, which the producer's
	/// Workers plan absorbs. The Worker's stale window stays 90 s, so a network
	/// blip doesn't read as Stale.
	private static let intervalSeconds: TimeInterval = 5
	/// Longer than this and a beat is given up, so one held up on a slow
	/// network doesn't keep the timer's beats waiting (`beatsInFlight`) for
	/// URLSession's default minute.
	private static let beatTimeout: TimeInterval = 15

	// Mutated only on the main thread (all entry points are main-thread VM calls).
	private var guestName = ""
	/// What to report and until when. `timer == nil` is the "silent" sentinel
	/// the re-arm path checks.
	private var schedule = HeartbeatSchedule()
	private var timer: Timer?
	/// Held while the timer runs, so a minimized recorder can't nap.
	private let napHold = AppNapHold(reason: "Reporting this session to the producer's dashboard every 5 seconds")
	private var commands = CommandLedger()
	/// Beats sent and not yet answered. The timer skips its beat while one is
	/// out, so a slow network gets one beat at a time rather than a queue of
	/// them every 5 s, arriving in any order. A change of state, an answer or
	/// a request still goes at once.
	private var beatsInFlight = 0

	// MARK: - Config (Info.plist, Cloud-injected; empty → inert)

	private static func nonEmptyInfoValue(for key: String) -> String? {
		guard let raw = Bundle.main.infoDictionary?[key] as? String else { return nil }
		let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
		return trimmed.isEmpty ? nil : trimmed
	}

	private static var ingestURL: URL? {
		guard let raw = nonEmptyInfoValue(for: "IngestURL") else { return nil }
		return URL(string: raw)
	}
	private static var clientId: String? { nonEmptyInfoValue(for: "IngestClientId") }
	private static var clientSecret: String? { nonEmptyInfoValue(for: "IngestClientSecret") }

	/// The build's own version ("2.5.6cr"), so the dashboard can show which
	/// release each guest is running. Omitted from the beat when absent; the
	/// Worker then falls back to the build number in the User-Agent, which is
	/// all a copy from before this field sends.
	private static let appVersion = nonEmptyInfoValue(for: "CFBundleShortVersionString")

	/// True only when the ingest URL and both service-token halves are present.
	private static var isConfigured: Bool {
		ingestURL != nil && clientId != nil && clientSecret != nil
	}

	/// A command the producer sent, given once. Set by RecorderViewModel; main thread.
	var onCommand: ((RemoteCommand) -> Void)?

	/// What became of a command, for the next beat, which goes at once.
	func report(_ status: RemoteCommand.Status, for id: String) {
		guard schedule.isActive else { return }
		commands.report(status, for: id)
		sendBeat()
	}

	/// Send the diagnostic log the guest agreed to send, and answer the command
	/// with how that went. Main thread.
	func sendLog(_ text: String, for id: String) {
		guard schedule.isActive,
			  var request = Self.ingestRequest() else { return }
		let body: [String: Any] = ["sessionId": sessionId,
								   "log": ["id": id, "text": RemoteCommand.clippedLog(text)]]
		request.httpBody = try? JSONSerialization.data(withJSONObject: body)
		URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
			let status = (response as? HTTPURLResponse)?.statusCode
			let sent = error == nil && status.map { (200...299).contains($0) } == true
			if !sent { logger.error("Sending the diagnostic log failed: HTTP \(status ?? 0, privacy: .public)") }
			DispatchQueue.main.async { self?.report(sent ? .sent : .refused, for: id) }
		}.resume()
	}

	/// A POST to the ingest endpoint with the service token, or nil without one.
	private static func ingestRequest() -> URLRequest? {
		guard let url = ingestURL, let clientId, let clientSecret else { return nil }
		var request = URLRequest(url: url)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.setValue(clientId, forHTTPHeaderField: "CF-Access-Client-Id")
		request.setValue(clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
		return request
	}

	/// True while a take on this Mac still has to be uploaded, which keeps the
	/// beats going for longer. Set by RecorderViewModel; main thread.
	var hasWaitingUpload: (() -> Bool)?

	/// Supplies `SessionDiagnostics` for each beat. Set by RecorderViewModel;
	/// called on the main thread, where every beat is sent from. Nil sends
	/// the beat without them.
	var diagnostics: (() -> [String: Any])?

	/// The producer asked to stop the take this ID names, which may have ended
	/// by now. Set by RecorderViewModel; called on the main thread.
	var onStopRequested: ((String) -> Void)?

	// MARK: - Public API (called from RecorderViewModel, main thread)

	/// The recorder is open with cloud features on, or they were switched back
	/// on: start reporting, before any take.
	func opened() {
		guard Self.isConfigured else { return }
		schedule.opened(now: Date())
		if timer == nil { startTimer() }
		// A moment for the input to come up, so the first report names it.
		DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
			guard let self, self.schedule.isActive else { return }
			self.sendBeat()
		}
	}

	/// The guest came back to the app: a session that had gone quiet reports again.
	func nudge() {
		guard Self.isConfigured, schedule.nudge(now: Date()), timer == nil else { return }
		startTimer()
		sendBeat()
	}

	/// A recording just started. Records the guest name and beats "recording"
	/// at once, without waiting a full interval.
	func recordingStarted(guestName: String?) {
		guard Self.isConfigured else { return }
		self.guestName = (guestName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		schedule.recordingStarted()
		// Arm on first use, or RE-ARM if a prior idle window went silent.
		if timer == nil {
			startTimer()
		}
		sendBeat()
	}

	/// The app's state changed. Fired from a `$state` sink so every exit from
	/// `.recording` is caught (stop, upload, error, disconnect, first-buffer
	/// failure), and so is the start and end of every upload. No-op before
	/// `opened`, and after cloud features are switched off.
	func appStateChanged(isRecording: Bool, isUploading: Bool) {
		guard schedule.appChanged(isRecording: isRecording, isUploading: isUploading, now: Date()) else { return }
		// Re-arm if the timer has stopped itself: an upload retried after the
		// idle window ran out has to be seen.
		if timer == nil { startTimer() }
		sendBeat() // reflect the transition immediately, don't wait for the timer
	}

	/// Stop beating and return to the inert state. Used
	/// when the user turns cloud features off mid-session: the dashboard should
	/// see this instance go silent (row ages to Stale, then TTL-clears) rather
	/// than keep receiving "idle" from an app that is no longer participating.
	/// A later `opened` or `recordingStarted` re-arms cleanly.
	func deactivate() {
		guestName = ""
		commands = CommandLedger()
		schedule.deactivate()
		stopTimer()
	}

	// MARK: - Internals

	private func startTimer() {
		timer?.invalidate()
		let t = Timer.scheduledTimer(withTimeInterval: Self.intervalSeconds, repeats: true) { [weak self] _ in
			self?.timerFired()
		}
		// Keep beating while modal run loops (name prompt, alerts) are active.
		RunLoop.main.add(t, forMode: .common)
		timer = t
		napHold.hold()
	}

	/// Timer tick: send the current beat, unless the idle window has elapsed — in
	/// which case go fully silent (no final "offline" beat; the Worker's TTL
	/// clears the session). A later recording re-arms via recordingStarted.
	private func timerFired() {
		if schedule.isOver(now: Date(), isWaiting: hasWaitingUpload?() ?? false) {
			stopTimer()
			return
		}
		guard beatsInFlight == 0 else { return }
		sendBeat()
	}

	private func stopTimer() {
		timer?.invalidate()
		timer = nil
		napHold.release()
	}

	/// POST the current {sessionId, guestName, state, version} and the
	/// diagnostics to the ingest endpoint. Detached — never awaited, never fails
	/// the take. The response is read only for a stop the producer asked for.
	private func sendBeat() {
		guard var request = Self.ingestRequest() else { return }
		var beat: [String: Any] = [
			"sessionId": sessionId,
			"guestName": guestName,
			"state": schedule.state,
			"can": RemoteCommand.Kind.allCases.map(\.rawValue),
		]
		let acks = commands.pending
		if !acks.isEmpty {
			beat["acks"] = acks.map { ["id": $0.key, "status": $0.value.rawValue] }
		}
		if let version = Self.appVersion {
			beat["version"] = version
		}
		// The diagnostics ride along but never replace the fields above, and
		// a value JSON can't carry (a NaN, say, which makes JSONSerialization
		// raise) costs them, never the beat.
		if let extra = diagnostics?() {
			let withDiagnostics = beat.merging(extra) { own, _ in own }
			if JSONSerialization.isValidJSONObject(withDiagnostics) {
				beat = withDiagnostics
			}
		}
		request.httpBody = try? JSONSerialization.data(withJSONObject: beat)
		request.timeoutInterval = Self.beatTimeout
		beatsInFlight += 1

		// Diagnostics follow the FR-004 discipline: log only the HTTP status or
		// the error category — never the service-token secret, the URL, or the
		// guest name.
		URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
			DispatchQueue.main.async { self?.beatsInFlight -= 1 }
			if let error {
				logger.error("Heartbeat send failed: \(error.localizedDescription, privacy: .public)")
			} else if let http = response as? HTTPURLResponse,
					  !(200...299).contains(http.statusCode) {
				logger.error("Heartbeat returned HTTP \(http.statusCode, privacy: .public)")
			} else {
				let takeID = SessionDiagnostics.stopRequest(inBeatResponse: data)
				let sent = RemoteCommand.list(inBeatResponse: data)
				DispatchQueue.main.async { self?.accept(stop: takeID, commands: sent, delivered: acks) }
			}
		}.resume()
	}

	private func accept(stop takeID: String?, commands received: [RemoteCommand],
						delivered: [String: RemoteCommand.Status]) {
		if let takeID { onStopRequested?(takeID) }
		// Cloud features may have been switched off while the beat was out.
		guard schedule.isActive else { return }
		commands.delivered(delivered)
		for command in commands.new(among: received) {
			onCommand?(command)
		}
	}
}
#endif

// MARK: - Commands

/// Something the producer asked of the app from the dashboard, carried back on
/// a beat's response. Outside the Cloud-only class so every CI run tests it.
struct RemoteCommand: Equatable {
	enum Kind: String, CaseIterable {
		/// Retry an upload that failed.
		case retry
		/// Ask the guest to send the diagnostic log.
		case log
		/// Remind the guest to start recording.
		case remind
		/// Suggest one of the Mac's other inputs, which the guest switches to
		/// or not. It names the input by its `InputRefs` ref.
		case switchInput = "switch"
	}

	/// How a suggested input is answered at once, or nil when the guest is
	/// asked. Only a recorder ready to record is asked: a take can't change
	/// inputs, and neither can a recorder waiting on something else. An input
	/// that has gone, or a ref this launch never gave, can't be switched to;
	/// the input already in use is what was asked for.
	static func answer(toSwitchTo target: String?, current: String, in state: AppState) -> Status? {
		guard case .ready = state, let target else { return .refused }
		return target == current ? .started : nil
	}

	/// How a reminder to record is answered at once, or nil when it is shown:
	/// only a recorder that is ready to record shows it. A take already under
	/// way is what it asked for. Anything else, asking for the microphone, an
	/// upload or an error, can't take a RECORD now.
	static func answer(toReminderIn state: AppState) -> Status? {
		switch state {
		case .ready: return nil
		case .recording: return .started
		default: return .refused
		}
	}

	/// What the app says became of one.
	enum Status: String {
		case shown, started, refused, sent, declined
	}

	/// The longest diagnostic log sent, in characters.
	static let maxLog = 400_000

	/// A log too long to send loses its middle: the header and the pinned
	/// lines are at the start, and what just happened is at the end.
	static func clippedLog(_ text: String, limit: Int = maxLog) -> String {
		guard text.count > limit else { return text }
		let head = limit / 8
		return String(text.prefix(head)) + "\n-- … --\n" + String(text.suffix(limit - head - 9))
	}

	let id: String
	let kind: Kind
	/// The input a switch names (`InputRefs`); nil for every other kind.
	var input: String? = nil

	/// The commands in a beat's response. A kind this app doesn't know, or
	/// anything malformed, is passed over: a switch without an input too.
	static func list(inBeatResponse data: Data?) -> [RemoteCommand] {
		guard let data,
			  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let items = body["commands"] as? [[String: Any]] else { return [] }
		return items.compactMap { item in
			guard let id = item["id"] as? String, !id.isEmpty, id.count <= 64,
				  let kind = (item["kind"] as? String).flatMap(Kind.init) else { return nil }
			guard kind == .switchInput else { return RemoteCommand(id: id, kind: kind) }
			guard let input = item["input"] as? String, InputRefs.isRef(input) else { return nil }
			return RemoteCommand(id: id, kind: kind, input: input)
		}
	}
}

/// Which commands have been acted on, and which answers the Worker hasn't had.
/// A response repeats a command until an answer arrives, so each is given once.
struct CommandLedger: Equatable {
	private var seen: Set<String> = []
	private(set) var pending: [String: RemoteCommand.Status] = [:]

	mutating func new(among commands: [RemoteCommand]) -> [RemoteCommand] {
		commands.filter { seen.insert($0.id).inserted }
	}

	mutating func report(_ status: RemoteCommand.Status, for id: String) {
		pending[id] = status
	}

	/// A beat carrying `answers` reached the Worker. One that has changed since stays.
	mutating func delivered(_ answers: [String: RemoteCommand.Status]) {
		for (id, status) in answers where pending[id] == status {
			pending[id] = nil
		}
	}
}

/// What the dashboard calls each of the Mac's inputs: "1", "2", … in the
/// order this launch first reported them. A device's UID never leaves the Mac,
/// so a switch names an input by its ref and only the app can tell which
/// device that is. A ref stays with its device for the life of the launch,
/// which is the life of its dashboard row, so a switch the producer chose from
/// an older beat still means the same device, and a device that comes back
/// with the same UID keeps its ref.
struct InputRefs: Equatable {
	private var byUID: [String: String] = [:]
	private var uidByRef: [String: String] = [:]

	/// The shape of a ref, which `RemoteCommand.list` holds a switch to.
	static func isRef(_ text: String) -> Bool {
		(1...4).contains(text.count) && text.allSatisfy { $0.isASCII && $0.isNumber }
	}

	mutating func ref(for uid: String) -> String {
		if let ref = byUID[uid] { return ref }
		let ref = String(byUID.count + 1)
		byUID[uid] = ref
		uidByRef[ref] = uid
		return ref
	}

	func uid(for ref: String) -> String? {
		uidByRef[ref]
	}
}

// MARK: - Schedule

/// Which state the heartbeat reports, and when it may go quiet. Here rather
/// than in `SessionHeartbeat`, which is compiled into Cloud builds only, so
/// that every CI run tests it.
///
/// It starts when the recorder opens with cloud features on, so the producer
/// can check the guest's setup before a take. Once nothing is recording or
/// uploading, the app beats "idle" for `idleWindow`, or `waitingWindow` while a
/// take still has to be uploaded, and then goes silent until something happens.
struct HeartbeatSchedule: Equatable {
	/// How long an open app with nothing under way goes on beating. A forgotten
	/// one must not beat forever: each beat is a write the Worker pays for.
	static let idleWindow: TimeInterval = 60 * 60
	/// Longer while a take is still on the guest's Mac, so the producer can
	/// still reach it.
	static let waitingWindow: TimeInterval = 2 * 60 * 60

	/// From the recorder opening until cloud features are switched off.
	private(set) var isActive = false
	private(set) var isRecording = false
	private(set) var isUploading = false
	/// When the app last had something happen; nil while recording or uploading.
	private var idleSince: Date?

	/// What a beat says. An upload is "idle": the Worker takes these two alone,
	/// and the diagnostics say that it is uploading.
	var state: String { isRecording ? "recording" : "idle" }

	mutating func opened(now: Date) {
		guard !isActive else { return }
		isActive = true
		idleSince = isRecording || isUploading ? nil : now
	}

	mutating func recordingStarted() {
		isActive = true
		isRecording = true
		isUploading = false
		idleSince = nil
	}

	/// True when this change is one to report at once. Never before `opened`,
	/// or after cloud features were switched off.
	mutating func appChanged(isRecording: Bool, isUploading: Bool, now: Date) -> Bool {
		guard isRecording != self.isRecording || isUploading != self.isUploading else { return false }
		self.isRecording = isRecording
		self.isUploading = isUploading
		guard isActive else { return false }
		idleSince = isRecording || isUploading ? nil : now
		return true
	}

	/// The guest is back at the app: the idle window starts again. False when
	/// there is nothing to restart.
	mutating func nudge(now: Date) -> Bool {
		guard isActive, !isRecording, !isUploading else { return false }
		idleSince = now
		return true
	}

	/// True once the window has run out, and the beats stop.
	func isOver(now: Date, isWaiting: Bool) -> Bool {
		guard !isRecording, !isUploading, let idleSince else { return false }
		return now.timeIntervalSince(idleSince) >= (isWaiting ? Self.waitingWindow : Self.idleWindow)
	}

	mutating func deactivate() {
		self = HeartbeatSchedule()
	}
}

// MARK: - App Nap

/// Keeps App Nap off while held, so the heartbeat's timer keeps its 5 s
/// whether or not the recorder is in view. Held from the timer's start to its
/// stop, which `HeartbeatSchedule` bounds, and the Mac may still go to sleep.
///
/// Belt and braces, not a fix: on 2026-12-05 a minimized recorder never napped,
/// since coreaudiod keeps an `audio-in` sleep assertion for the app while
/// its capture session runs, and a test app that did nap still fired a 5 s timer
/// on time (on AC power). This covers what that left untested: a Mac on battery,
/// and a recorder with no input open.
///
/// Here, outside the Cloud gate, so that every CI run tests it.
final class AppNapHold {
	private let begin: () -> NSObjectProtocol
	private let end: (NSObjectProtocol) -> Void
	private var activity: NSObjectProtocol?

	init(reason: String,
		 begin: ((String) -> NSObjectProtocol)? = nil,
		 end: ((NSObjectProtocol) -> Void)? = nil) {
		let begin = begin ?? { reason in
			ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: reason)
		}
		self.begin = { begin(reason) }
		self.end = end ?? { ProcessInfo.processInfo.endActivity($0) }
	}

	var isHeld: Bool { activity != nil }

	/// Turns App Nap off; holding it again changes nothing.
	func hold() {
		guard activity == nil else { return }
		activity = begin()
	}

	/// Lets App Nap back; nothing when it isn't held.
	func release() {
		guard let activity else { return }
		end(activity)
		self.activity = nil
	}
}

// MARK: - Diagnostics

/// What the Cloud heartbeat tells the dashboard about the guest's Mac, input
/// and take, so a producer can troubleshoot a session from afar: which macOS
/// and which Mac, what kind of input in what format, which other inputs the
/// guest could pick, whether the take is healthy, and how the last one ended.
///
/// Privacy: facts about the hardware and software, never about the person.
/// No computer or account name, serial number, hardware UUID, device UID,
/// file name or path, and no error text, which can carry a device's name:
/// failures go as categories (`CaptureFailure`, `TakeEnd`). An input's own
/// name goes only when its transport means the hardware supplies it —
/// built-in, USB, Thunderbolt, PCI, FireWire, HDMI, DisplayPort. A Bluetooth
/// headset, an iPhone, or an aggregate or virtual device is often named after
/// its owner ("Jane's AirPods"), so for those the dashboard gets the
/// transport and manufacturer alone. Two kinds of fact come from the audio
/// itself: whether a voice is being heard (`VoiceDetector`'s decision) and how
/// loud the input is (a few numbers per take, `RecentLevels` and `TakeLevels`).
/// Those go; the audio doesn't.
enum SessionDiagnostics {

	// MARK: This Mac

	/// macOS, the Mac and this process. Fixed for the life of the app.
	struct SystemInfo: Equatable {
		/// "15.6.1 (24G90)": the version and build.
		let os: String
		/// The model identifier, "Mac14,2": the kind of Mac, not this one.
		let model: String?
		/// "Apple M2", or an Intel brand string.
		let chip: String?
		/// What this process runs as: "arm64" or "x86_64".
		let arch: String
		/// True when an x86_64 process runs under Rosetta.
		let translated: Bool
		/// Physical memory, whole GB.
		let memoryGB: Int

		static let current = SystemInfo(
			os: SessionDiagnostics.osDescription(),
			model: SessionDiagnostics.sysctlString("hw.model"),
			chip: SessionDiagnostics.sysctlString("machdep.cpu.brand_string"),
			arch: SessionDiagnostics.processArchitecture,
			translated: SessionDiagnostics.sysctlInt("sysctl.proc_translated") == 1,
			memoryGB: Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
		)

		var json: [String: Any] {
			var json: [String: Any] = [
				"os": os, "arch": arch, "translated": translated, "memoryGB": memoryGB,
			]
			if let model { json["model"] = model }
			if let chip { json["chip"] = chip }
			return json
		}
	}

	static var processArchitecture: String {
		#if arch(arm64)
		return "arm64"
		#elseif arch(x86_64)
		return "x86_64"
		#else
		return "other"
		#endif
	}

	/// "15.6.1 (24G90)", or the version alone if the build can't be read.
	static func osDescription() -> String {
		let version = ProcessInfo.processInfo.operatingSystemVersion
		var text = "\(version.majorVersion).\(version.minorVersion)"
		if version.patchVersion > 0 { text += ".\(version.patchVersion)" }
		guard let build = sysctlString("kern.osversion") else { return text }
		return "\(text) (\(build))"
	}

	static func sysctlString(_ name: String) -> String? {
		var size = 0
		guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
		var buffer = [CChar](repeating: 0, count: size)
		guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
		let value = buffer.withUnsafeBufferPointer { pointer -> String in
			guard let base = pointer.baseAddress else { return "" }
			return String(cString: base)
		}
		return clipped(value)
	}

	static func sysctlInt(_ name: String) -> Int? {
		var value: Int32 = 0
		var size = MemoryLayout<Int32>.size
		guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
		return Int(value)
	}

	// MARK: The input

	/// The bound input: what kind of device, and the format it delivers.
	struct InputInfo: Equatable {
		/// "usb", "builtIn", "bluetooth", …
		let transport: String
		let manufacturer: String?
		/// The device's name, only where the hardware supplies it.
		let name: String?
		let sampleRate: Int?
		let channels: Int?
		/// "int24", "float32 planar", …
		let sampleFormat: String?
		/// "none", "Stereo", "L R", "DiscreteInOrder 2", …
		let layout: String?
		/// True when `PCMSidecar.writerMixGains` knows this layout, so the
		/// meter shows the level the file records; false when it falls back
		/// and the two can differ.
		let meterMatchesFile: Bool?

		/// `format` is the last capture buffer's, nil before the first one.
		init(transport: UInt32?, manufacturer: String?, name: String?, format: CMFormatDescription?) {
			self.transport = SessionDiagnostics.transportName(transport)
			self.manufacturer = SessionDiagnostics.clipped(manufacturer)
			self.name = SessionDiagnostics.reportableName(name, transport: transport)
			guard let format,
				  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
				sampleRate = nil
				channels = nil
				sampleFormat = nil
				layout = nil
				meterMatchesFile = nil
				return
			}
			sampleRate = asbd.mSampleRate.isFinite ? Int(asbd.mSampleRate.rounded()) : nil
			channels = Int(asbd.mChannelsPerFrame)
			sampleFormat = SessionDiagnostics.sampleFormat(asbd)
			layout = SessionDiagnostics.layoutDescription(format)
			meterMatchesFile = PCMSidecar.writerMixGains(
				for: format, channels: max(Int(asbd.mChannelsPerFrame), 1)
			) != nil
		}

		var json: [String: Any] {
			var json: [String: Any] = ["transport": transport]
			if let manufacturer { json["manufacturer"] = manufacturer }
			if let name { json["name"] = name }
			if let sampleRate { json["sampleRate"] = sampleRate }
			if let channels { json["channels"] = channels }
			if let sampleFormat { json["sampleFormat"] = sampleFormat }
			if let layout { json["layout"] = layout }
			if let meterMatchesFile { json["meterMatchesFile"] = meterMatchesFile }
			return json
		}
	}

	/// The most inputs a beat lists. A Mac with more is a studio that won't
	/// be switched from afar.
	static let maxInputChoices = 12

	/// One of the inputs the guest's picker lists, so the producer can see
	/// what else the Mac has and suggest one (`RemoteCommand.Kind.switchInput`).
	/// The same rule as `InputInfo` for its name, and a ref (`InputRefs`) in
	/// place of the device's UID.
	struct InputChoice: Equatable {
		let ref: String
		let transport: String
		let manufacturer: String?
		let name: String?
		/// The input the recorder is on.
		let current: Bool

		init(ref: String, transport: UInt32?, manufacturer: String?, name: String?, current: Bool) {
			self.ref = ref
			self.transport = SessionDiagnostics.transportName(transport)
			self.manufacturer = SessionDiagnostics.clipped(manufacturer)
			self.name = SessionDiagnostics.reportableName(name, transport: transport)
			self.current = current
		}

		var json: [String: Any] {
			var json: [String: Any] = ["ref": ref, "transport": transport, "current": current]
			if let manufacturer { json["manufacturer"] = manufacturer }
			if let name { json["name"] = name }
			return json
		}
	}

	/// Transports whose devices take their names from the hardware or its
	/// driver. On the others — Bluetooth, AirPlay, Continuity, AVB,
	/// aggregate and virtual devices — the name can be one the owner chose.
	private static let hardwareNamedTransports: Set<UInt32> = [
		kAudioDeviceTransportTypeBuiltIn,
		kAudioDeviceTransportTypeUSB,
		kAudioDeviceTransportTypeThunderbolt,
		kAudioDeviceTransportTypePCI,
		kAudioDeviceTransportTypeFireWire,
		kAudioDeviceTransportTypeHDMI,
		kAudioDeviceTransportTypeDisplayPort,
	]

	/// `name`, if a device on this transport takes its name from the hardware.
	static func reportableName(_ name: String?, transport: UInt32?) -> String? {
		guard let transport, hardwareNamedTransports.contains(transport) else { return nil }
		return clipped(name)
	}

	static func transportName(_ transport: UInt32?) -> String {
		guard let transport else { return "unknown" }
		switch transport {
		case kAudioDeviceTransportTypeBuiltIn: return "builtIn"
		case kAudioDeviceTransportTypeUSB: return "usb"
		case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
		case kAudioDeviceTransportTypeBluetoothLE: return "bluetoothLE"
		case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
		case kAudioDeviceTransportTypePCI: return "pci"
		case kAudioDeviceTransportTypeFireWire: return "firewire"
		case kAudioDeviceTransportTypeHDMI: return "hdmi"
		case kAudioDeviceTransportTypeDisplayPort: return "displayPort"
		case kAudioDeviceTransportTypeAirPlay: return "airPlay"
		case kAudioDeviceTransportTypeAVB: return "avb"
		case kAudioDeviceTransportTypeAggregate: return "aggregate"
		case kAudioDeviceTransportTypeVirtual: return "virtual"
		case kAudioDeviceTransportTypeUnknown: return "unknown"
		default:
			let code = fourCC(transport)
			// Continuity Camera's iPhone microphone: 'ccap', wired 'ccwd',
			// wireless 'ccwl'.
			return ["ccap", "ccwd", "ccwl"].contains(code) ? "continuity" : "other:\(code)"
		}
	}

	/// "int24", "float32 planar", or the format's four-character code if it
	/// isn't linear PCM.
	static func sampleFormat(_ asbd: AudioStreamBasicDescription) -> String {
		guard asbd.mFormatID == kAudioFormatLinearPCM else { return fourCC(asbd.mFormatID) }
		let kind: String
		if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
			kind = "float"
		} else if asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
			kind = "int"
		} else {
			kind = "uint"
		}
		let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 && asbd.mChannelsPerFrame > 1
		return "\(kind)\(asbd.mBitsPerChannel)" + (planar ? " planar" : "")
	}

	/// The format's channel layout: "none", a tag's name ("Stereo",
	/// "DiscreteInOrder 2"), or the listed labels ("L R", "D0 D1").
	static func layoutDescription(_ format: CMFormatDescription) -> String {
		var size = 0
		guard let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size) else {
			return "none"
		}
		let tag = layout.pointee.mChannelLayoutTag
		switch tag {
		case kAudioChannelLayoutTag_UseChannelDescriptions, kAudioChannelLayoutTag_UseChannelBitmap:
			guard let labels = PCMSidecar.channelLabels(in: layout, size: size) else { return "malformed" }
			return labels.isEmpty ? "empty" : labels.map(labelName).joined(separator: " ")
		default:
			if tag & 0xFFFF_0000 == kAudioChannelLayoutTag_DiscreteInOrder {
				return "DiscreteInOrder \(tag & 0xFFFF)"
			}
			if let name = tagNames[tag] { return name }
			// A tag is a layout number and a channel count.
			return "tag \(tag >> 16)/\(tag & 0xFFFF)"
		}
	}

	private static let tagNames: [AudioChannelLayoutTag: String] = [
		kAudioChannelLayoutTag_Mono: "Mono",
		kAudioChannelLayoutTag_Stereo: "Stereo",
		kAudioChannelLayoutTag_StereoHeadphones: "StereoHeadphones",
		kAudioChannelLayoutTag_MatrixStereo: "MatrixStereo",
		kAudioChannelLayoutTag_MidSide: "MidSide",
		kAudioChannelLayoutTag_XY: "XY",
		kAudioChannelLayoutTag_Binaural: "Binaural",
		kAudioChannelLayoutTag_Quadraphonic: "Quadraphonic",
	]

	private static func labelName(_ label: AudioChannelLabel) -> String {
		if label & 0xFFFF_0000 == kAudioChannelLabel_Discrete_0 {
			return "D\(label & 0xFFFF)"
		}
		switch label {
		case kAudioChannelLabel_Left: return "L"
		case kAudioChannelLabel_Right: return "R"
		case kAudioChannelLabel_Center: return "C"
		case kAudioChannelLabel_LFEScreen: return "LFE"
		case kAudioChannelLabel_LeftSurround: return "Ls"
		case kAudioChannelLabel_RightSurround: return "Rs"
		case kAudioChannelLabel_Mono: return "M"
		case kAudioChannelLabel_HeadphonesLeft: return "HL"
		case kAudioChannelLabel_HeadphonesRight: return "HR"
		case kAudioChannelLabel_MS_Mid: return "Mid"
		case kAudioChannelLabel_MS_Side: return "Side"
		case kAudioChannelLabel_Unknown: return "?"
		case kAudioChannelLabel_Unused: return "-"
		default: return "#\(label)"
		}
	}

	// MARK: Levels

	/// A linear level in dBFS to one decimal, no lower than -120: JSON has no
	/// way to write the -∞ of digital silence.
	static func decibels(_ linear: Float) -> Double {
		guard linear.isFinite, linear > 0 else { return -120 }
		return (max(-120, 20 * log10(Double(linear))) * 10).rounded() / 10
	}

	/// The level over the last `limit` intervals of the take in progress, about
	/// one beat's worth, so a producer sees how it sounds now, not its worst
	/// moment so far.
	struct RecentLevels: Equatable {
		/// Intervals are 5 s long, so 30 s.
		static let limit = 6
		private var windows: [TelemetryWindow] = []

		mutating func add(_ window: TelemetryWindow) {
			windows.append(window)
			if windows.count > Self.limit { windows.removeFirst(windows.count - Self.limit) }
		}

		/// Empty until an interval with readable audio has passed.
		var json: [String: Any] {
			let measured = windows.filter { $0.rms != nil }
			let seconds = measured.reduce(0) { $0 + $1.audioSeconds }
			guard seconds > 0 else { return [:] }
			let squares = measured.reduce(0) { sum, window in
				sum + Double(window.rms ?? 0) * Double(window.rms ?? 0) * window.audioSeconds
			}
			return [
				"recentPeakDb": SessionDiagnostics.decibels(measured.map(\.peak).max() ?? 0),
				"recentRmsDb": SessionDiagnostics.decibels(Float((squares / seconds).squareRoot())),
			]
		}
	}

	/// A whole take's levels so far, from the Service Monitor's tally: its
	/// highest peak, and how many 5 s intervals clipped, were digital silence,
	/// or got less audio than the clock says they should have.
	struct TakeLevels: Equatable {
		/// nil before the first interval, or if none had readable audio.
		let peakDb: Double?
		let clippedIntervals: Int
		let silentIntervals: Int
		let shortIntervals: Int

		init(tally: TakeTally) {
			peakDb = tally.peak > 0 || tally.silentIntervals > 0 ? SessionDiagnostics.decibels(tally.peak) : nil
			clippedIntervals = tally.clippedIntervals
			silentIntervals = tally.silentIntervals
			shortIntervals = tally.shortIntervals
		}

		var json: [String: Any] {
			var json: [String: Any] = [
				"clippedIntervals": clippedIntervals,
				"silentIntervals": silentIntervals,
				"shortIntervals": shortIntervals,
			]
			if let peakDb { json["peakDb"] = peakDb }
			return json
		}
	}

	/// How the latest upload ended.
	enum UploadResult: String {
		case done
		/// Out of retries; the take waits on the guest's Mac.
		case failed
		/// The guest chose LATER.
		case deferred
	}

	// MARK: The last take

	/// How a take ended.
	enum TakeEnd: String {
		/// The file was finalized.
		case saved
		/// The file couldn't be finalized; the sidecar was re-wrapped at stop.
		case recovered
		/// The sidecar holds the audio, left for the next launch to recover.
		case recoverAtLaunch
		/// Nothing was written.
		case noAudio
		/// The file couldn't be finalized, and there is nothing to recover.
		case failed
	}

	/// How the last take went.
	struct TakeInfo: Equatable {
		var end: TakeEnd
		/// "user", "diskSpace", or a `CaptureFailure`.
		let cause: String
		let seconds: Int
		let droppedFrames: Bool
		let interruptions: Int
		/// `crashBackupState`; nil for a take with no backup by design.
		let crashBackup: String?
		/// Whether a voice was heard, and how the take ended on that score.
		let voice: VoiceDetector.Status
		/// The take's levels, nil when nothing measured them.
		var levels: TakeLevels? = nil

		var json: [String: Any] {
			var json: [String: Any] = [
				"end": end.rawValue, "cause": cause, "seconds": seconds,
				"droppedFrames": droppedFrames, "interruptions": interruptions,
				"voiceHeard": voice.heard,
			]
			if let crashBackup { json["crashBackup"] = crashBackup }
			// Only past the warning's threshold, so the dashboard flags what the
			// guest was warned about and nothing else.
			if voice.isWarning { json["noVoiceSeconds"] = voice.secondsWithoutVoice }
			if let levels { json.merge(levels.json) { own, _ in own } }
			return json
		}
	}

	/// How a stop ended, from the engine's result. A failed take whose
	/// sidecar holds audio counts as recovered: the stop re-wraps it at once,
	/// and the caller changes that to `.recoverAtLaunch` if it can't.
	static func takeEnd(result: Result<URL?, Error>, sidecarHasAudio: Bool) -> TakeEnd {
		switch result {
		case .success(.some):
			return .saved
		case .success(.none):
			return .noAudio
		case .failure(let error):
			if sidecarHasAudio { return .recovered }
			if let recordingError = error as? RecordingError,
			   case .noActiveRecording = recordingError {
				return .noAudio
			}
			return .failed
		}
	}

	/// Why a take ended: the disk watch, the engine (a `CaptureFailure`), the
	/// producer at the dashboard, or the user. If the engine and the producer
	/// both stopped it, the engine's failure is the one worth knowing.
	static func takeCause(diskStop: Bool, remoteStop: Bool, engineStop: Bool, failure: CaptureFailure?) -> String {
		if diskStop { return "diskSpace" }
		if engineStop { return failure?.rawValue ?? "engine" }
		if remoteStop { return "remote" }
		return "user"
	}

	/// The take a beat's response asks to stop, or nil. Anything but the Worker's
	/// JSON, such as Cloudflare Access's login page, asks for nothing.
	static func stopRequest(inBeatResponse data: Data?) -> String? {
		guard let data,
			  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let takeID = body["stopTake"] as? String,
			  !takeID.isEmpty else { return nil }
		return takeID
	}

	/// The crash backup: "ok", "unavailable" (the sidecar never opened),
	/// "dropped" (deleted mid-take to make room on a nearly full disk) or
	/// "failed" (a write to it failed mid-take). Nil when the take writes none
	/// by design (`CrashBackup`), so the heartbeat leaves it out: the
	/// dashboard flags any value but "ok".
	static func crashBackupState(unavailable: Bool, failed: Bool, dropped: Bool = false, off: Bool = false) -> String? {
		if off { return nil }
		if unavailable { return "unavailable" }
		if dropped { return "dropped" }
		return failed ? "failed" : "ok"
	}

	// MARK: Helpers

	/// Trimmed, at most 64 characters, nil if empty.
	static func clipped(_ text: String?) -> String? {
		guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
			  !trimmed.isEmpty else { return nil }
		return String(trimmed.prefix(64))
	}

	/// A four-character code as text, "lpcm"; hex if it isn't printable.
	static func fourCC(_ code: UInt32) -> String {
		let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
		guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else {
			return String(format: "0x%08X", code)
		}
		return String(decoding: bytes, as: UTF8.self)
	}
}
