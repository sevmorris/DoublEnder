import XCTest
import CoreAudio
import CoreMedia
@testable import DoublEnder

final class AppStateTests: XCTestCase {

    func testOutputFormatExtensions() {
        XCTAssertEqual(OutputFormat.aac.fileExtension, "m4a")
        XCTAssertEqual(OutputFormat.wav.fileExtension, "wav")
    }

    func testMinimumFreeBytesScalesWithFormat() {
        XCTAssertLessThan(
            DiskSpaceChecker.minimumFreeBytes(for: .aac),
            DiskSpaceChecker.minimumFreeBytes(for: .wav)
        )
    }

    func testCrashBackupGoesBelowItsThreshold() {
        let threshold = DiskSpaceChecker.crashBackupDropFreeBytes
        XCTAssertTrue(DiskSpaceChecker.shouldDropCrashBackup(freeBytes: threshold - 1))
        XCTAssertFalse(DiskSpaceChecker.shouldDropCrashBackup(freeBytes: threshold))
        // Unreadable space is the stop check's to handle, not this one's.
        XCTAssertFalse(DiskSpaceChecker.shouldDropCrashBackup(freeBytes: nil))
    }

    func testCrashBackupGoesWellBeforeTheStop() {
        // Room left for hours of AAC once it goes, whatever the format.
        for format in [OutputFormat.aac, .wav] {
            XCTAssertGreaterThan(DiskSpaceChecker.crashBackupDropFreeBytes,
                                 4 * DiskSpaceChecker.minimumFreeBytes(for: format))
        }
    }

    func testFreeSpacePrefersTheImportantUsageFigure() {
        // The startup disk: this figure also counts purgeable space.
        XCTAssertEqual(DiskSpaceChecker.freeBytes(importantUsage: 500, plain: 300), 500)
    }

    func testAZeroImportantUsageFigureFallsBackToThePlainOne() {
        // A Desktop on another volume can report 0 there with plenty free,
        // which refused every take.
        XCTAssertEqual(DiskSpaceChecker.freeBytes(importantUsage: 0, plain: 300), 300)
        XCTAssertEqual(DiskSpaceChecker.freeBytes(importantUsage: nil, plain: 300), 300)
    }

    func testAFullOrUnreadableVolumeIsNotMistakenForAnother() {
        XCTAssertEqual(DiskSpaceChecker.freeBytes(importantUsage: 0, plain: 0), 0)
        XCTAssertEqual(DiskSpaceChecker.freeBytes(importantUsage: 0, plain: nil), 0)
        // Still nil, so recording stays blocked (below).
        XCTAssertNil(DiskSpaceChecker.freeBytes(importantUsage: nil, plain: nil))
    }

    func testRecordingBlockedWhenSpaceCannotBeQueried() {
        // Fail-closed contract: if the volume's free-space API returns nil
        // (e.g., the directory doesn't exist), recording is blocked rather
        // than silently allowed.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskSpaceTests-\(UUID().uuidString)", isDirectory: true)
        let reason = DiskSpaceChecker.recordingBlockedReason(for: dir, format: .aac)
        XCTAssertNotNil(reason)
    }
}

/// What the Cloud heartbeat reports, held to its privacy rules. The rules
/// live in shared code so that these run in the Local build too.
final class SessionDiagnosticsTests: XCTestCase {

    func testSystemInfoDescribesThisMac() {
        let system = SessionDiagnostics.SystemInfo.current
        let version = ProcessInfo.processInfo.operatingSystemVersion
        XCTAssertTrue(system.os.hasPrefix("\(version.majorVersion).\(version.minorVersion)"), system.os)
        #if arch(arm64)
        XCTAssertEqual(system.arch, "arm64")
        #else
        XCTAssertEqual(system.arch, "x86_64")
        #endif
        XCTAssertNotNil(system.model)
        XCTAssertGreaterThan(system.memoryGB, 0)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(system.json))
    }

    /// Nothing about the Mac names its owner.
    func testSystemInfoCarriesNoAccountName() {
        let values = SessionDiagnostics.SystemInfo.current.json.values.compactMap { $0 as? String }
        for name in [NSUserName(), NSFullUserName()] where name.count >= 4 {
            XCTAssertFalse(values.contains { $0.contains(name) }, "\(values) contains \(name)")
        }
    }

    func testInputNameOnlyWhereTheHardwareSuppliesIt() {
        let hardwareNamed = [
            kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI,
            kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeHDMI,
            kAudioDeviceTransportTypeDisplayPort,
        ]
        for transport in hardwareNamed {
            XCTAssertEqual(
                SessionDiagnostics.reportableName("Scarlett 2i2 USB", transport: transport),
                "Scarlett 2i2 USB"
            )
        }
        let ownerNamed = [
            kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeAVB,
            kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual,
            kAudioDeviceTransportTypeUnknown, fourCC("ccap"),
        ]
        for transport in ownerNamed {
            XCTAssertNil(SessionDiagnostics.reportableName("Jane's AirPods Pro", transport: transport))
        }
        XCTAssertNil(SessionDiagnostics.reportableName("Jane's AirPods Pro", transport: nil))
    }

    func testBluetoothHeadsetIsReportedWithoutItsName() {
        let info = SessionDiagnostics.InputInfo(
            transport: kAudioDeviceTransportTypeBluetooth, manufacturer: "Apple Inc.",
            name: "Jane's AirPods Pro", format: nil
        )
        XCTAssertNil(info.name)
        XCTAssertEqual(info.transport, "bluetooth")
        XCTAssertEqual(info.manufacturer, "Apple Inc.")
        XCTAssertFalse("\(info.json)".contains("Jane"))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(info.json))
    }

    /// The list of inputs keeps to the same rule as the bound one, and names
    /// each by its ref, never its UID.
    func testInputChoicesFollowTheNameRule() {
        let headset = SessionDiagnostics.InputChoice(
            ref: "2", transport: kAudioDeviceTransportTypeBluetooth, manufacturer: "Apple Inc.",
            name: "Jane's AirPods Pro", current: false
        )
        XCTAssertNil(headset.name)
        XCTAssertEqual(headset.json["ref"] as? String, "2")
        XCTAssertEqual(headset.json["transport"] as? String, "bluetooth")
        XCTAssertEqual(headset.json["current"] as? Bool, false)
        XCTAssertFalse("\(headset.json)".contains("Jane"))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(headset.json))

        let mic = SessionDiagnostics.InputChoice(
            ref: "1", transport: kAudioDeviceTransportTypeUSB, manufacturer: "Shure",
            name: "Shure MV7", current: true
        )
        XCTAssertEqual(mic.json["name"] as? String, "Shure MV7")
        XCTAssertEqual(mic.json["current"] as? Bool, true)
        XCTAssertEqual(Set(mic.json.keys), ["ref", "transport", "manufacturer", "name", "current"])
    }

    func testInputInfoDescribesTheFormat() throws {
        let format = try makeFormat(channels: 2, bits: 24, layout: channelLayout(
            tag: kAudioChannelLayoutTag_UseChannelDescriptions,
            labels: [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
        ))
        let info = SessionDiagnostics.InputInfo(
            transport: kAudioDeviceTransportTypeUSB, manufacturer: "Focusrite",
            name: "Scarlett 2i2 USB", format: format
        )
        XCTAssertEqual(info.transport, "usb")
        XCTAssertEqual(info.name, "Scarlett 2i2 USB")
        XCTAssertEqual(info.sampleRate, 48_000)
        XCTAssertEqual(info.channels, 2)
        XCTAssertEqual(info.sampleFormat, "int24")
        XCTAssertEqual(info.layout, "L R")
        XCTAssertEqual(info.meterMatchesFile, true)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(info.json))
    }

    func testLayoutDescriptions() throws {
        func describe(_ channels: UInt32, _ layout: Data?) throws -> String {
            SessionDiagnostics.layoutDescription(try makeFormat(channels: channels, bits: 24, layout: layout))
        }
        XCTAssertEqual(try describe(2, nil), "none")
        XCTAssertEqual(try describe(2, channelLayout(tag: kAudioChannelLayoutTag_Stereo)), "Stereo")
        XCTAssertEqual(
            try describe(2, channelLayout(tag: kAudioChannelLayoutTag_DiscreteInOrder | 2)),
            "DiscreteInOrder 2"
        )
        XCTAssertEqual(
            try describe(2, channelLayout(
                tag: kAudioChannelLayoutTag_UseChannelDescriptions,
                labels: [kAudioChannelLabel_Discrete_0, kAudioChannelLabel_Discrete_1]
            )),
            "D0 D1"
        )
        // AudioUnit_5_0: layout 153, five channels, not a named tag here.
        XCTAssertEqual(try describe(5, channelLayout(tag: (153 << 16) | 5)), "tag 153/5")
    }

    /// The flag the dashboard uses to trust the meter: false where the mixer
    /// falls back because the writer's mix of that layout wasn't measured.
    func testMeterMatchesFileOnlyForMeasuredLayouts() throws {
        // AudioUnit_5_0: layout 153, five channels, not in the mixer's table.
        let unmeasured = SessionDiagnostics.InputInfo(
            transport: kAudioDeviceTransportTypeUSB, manufacturer: nil, name: nil,
            format: try makeFormat(channels: 5, bits: 24, layout: channelLayout(tag: (153 << 16) | 5))
        )
        XCTAssertEqual(unmeasured.meterMatchesFile, false)
        // The Neumann MT 48's 32 planar channels with no layout: summed.
        let unlabelled = SessionDiagnostics.InputInfo(
            transport: kAudioDeviceTransportTypeUSB, manufacturer: "Neumann", name: "MT 48",
            format: try makeFormat(channels: 32, bits: 32, float: true, planar: true, layout: nil)
        )
        XCTAssertEqual(unlabelled.meterMatchesFile, true)
        let discrete = SessionDiagnostics.InputInfo(
            transport: kAudioDeviceTransportTypeUSB, manufacturer: nil, name: nil,
            format: try makeFormat(
                channels: 2, bits: 24,
                layout: channelLayout(tag: kAudioChannelLayoutTag_DiscreteInOrder | 2)
            )
        )
        XCTAssertEqual(discrete.meterMatchesFile, true)
    }

    func testSampleFormatNames() throws {
        let planar = try streamDescription(of: makeFormat(
            channels: 2, bits: 32, float: true, planar: true, layout: nil
        ))
        XCTAssertEqual(SessionDiagnostics.sampleFormat(planar), "float32 planar")
        let int16 = try streamDescription(of: makeFormat(channels: 1, bits: 16, layout: nil))
        XCTAssertEqual(SessionDiagnostics.sampleFormat(int16), "int16")
        var aac = AudioStreamBasicDescription()
        aac.mFormatID = kAudioFormatMPEG4AAC
        XCTAssertEqual(SessionDiagnostics.sampleFormat(aac), "aac ")
    }

    func testTransportNames() {
        XCTAssertEqual(SessionDiagnostics.transportName(kAudioDeviceTransportTypeBuiltIn), "builtIn")
        XCTAssertEqual(SessionDiagnostics.transportName(kAudioDeviceTransportTypeUSB), "usb")
        XCTAssertEqual(SessionDiagnostics.transportName(fourCC("ccwl")), "continuity")
        XCTAssertEqual(SessionDiagnostics.transportName(fourCC("zzzz")), "other:zzzz")
        XCTAssertEqual(SessionDiagnostics.transportName(nil), "unknown")
    }

    func testTakeEnd() {
        let url = URL(fileURLWithPath: "/tmp/take.m4a")
        let noActive = RecordingError.noActiveRecording
        let notFinalized = RecordingError.writerFinishedWithError("disk full")
        XCTAssertEqual(SessionDiagnostics.takeEnd(result: .success(url), sidecarHasAudio: false), .saved)
        XCTAssertEqual(SessionDiagnostics.takeEnd(result: .success(nil), sidecarHasAudio: false), .noAudio)
        XCTAssertEqual(SessionDiagnostics.takeEnd(result: .failure(noActive), sidecarHasAudio: false), .noAudio)
        XCTAssertEqual(SessionDiagnostics.takeEnd(result: .failure(notFinalized), sidecarHasAudio: true), .recovered)
        XCTAssertEqual(SessionDiagnostics.takeEnd(result: .failure(notFinalized), sidecarHasAudio: false), .failed)
    }

    func testTakeCause() {
        XCTAssertEqual(SessionDiagnostics.takeCause(diskStop: true, remoteStop: true, engineStop: true, failure: .dataStalled), "diskSpace")
        XCTAssertEqual(SessionDiagnostics.takeCause(diskStop: false, remoteStop: true, engineStop: true, failure: .dataStalled), "dataStalled")
        XCTAssertEqual(SessionDiagnostics.takeCause(diskStop: false, remoteStop: true, engineStop: false, failure: nil), "remote")
        XCTAssertEqual(SessionDiagnostics.takeCause(diskStop: false, remoteStop: false, engineStop: false, failure: nil), "user")
    }

    /// The Worker answers a beat with `{ok: true}`, and `stopTake` when the
    /// producer stopped that take. Whatever else comes back must stop nothing:
    /// Cloudflare Access answers an expired token with its login page.
    func testStopRequestInBeatResponse() {
        func request(_ text: String) -> String? {
            SessionDiagnostics.stopRequest(inBeatResponse: Data(text.utf8))
        }
        XCTAssertEqual(request(#"{"ok":true,"stopTake":"take-1"}"#), "take-1")
        XCTAssertNil(request(#"{"ok":true}"#))
        XCTAssertNil(request(#"{"ok":true,"stopTake":""}"#))
        XCTAssertNil(request(#"{"ok":true,"stopTake":7}"#))
        XCTAssertNil(request("<!doctype html><title>Sign in</title>"))
        XCTAssertNil(SessionDiagnostics.stopRequest(inBeatResponse: nil))
    }

    // MARK: Levels

    private func window(_ samples: [Float], seconds: Double = 5) -> TelemetryWindow {
        var window = TelemetryWindow()
        window.add(frames: samples.count, seconds: seconds, mono: samples,
                   peak: samples.map(abs).max() ?? 0)
        return window
    }

    func testDecibelsNeverLeavesJSON() {
        XCTAssertEqual(SessionDiagnostics.decibels(1), 0)
        XCTAssertEqual(SessionDiagnostics.decibels(0.5), -6.0)
        XCTAssertEqual(SessionDiagnostics.decibels(0), -120)
        XCTAssertEqual(SessionDiagnostics.decibels(.nan), -120)
        XCTAssertEqual(SessionDiagnostics.decibels(.infinity), -120)
    }

    func testRecentLevelsCoverTheLastHalfMinute() {
        var recent = SessionDiagnostics.RecentLevels()
        XCTAssertTrue(recent.json.isEmpty)
        recent.add(window([1, -1]))
        XCTAssertEqual(recent.json["recentPeakDb"] as? Double, 0)
        // Six later intervals push the loud one out.
        for _ in 0..<SessionDiagnostics.RecentLevels.limit { recent.add(window([0.5, -0.5])) }
        XCTAssertEqual(recent.json["recentPeakDb"] as? Double, -6.0)
        XCTAssertEqual(recent.json["recentRmsDb"] as? Double, -6.0)
    }

    func testRecentLevelsSayNothingWhenNoAudioArrives() {
        var recent = SessionDiagnostics.RecentLevels()
        for _ in 0..<SessionDiagnostics.RecentLevels.limit { recent.add(TelemetryWindow()) }
        XCTAssertTrue(recent.json.isEmpty)
    }

    func testTakeLevelsCountWhatWentWrong() {
        var tally = TakeTally()
        XCTAssertNil(SessionDiagnostics.TakeLevels(tally: tally).json["peakDb"])
        tally.add(window([0, 0]), wallSeconds: 5)
        XCTAssertEqual(SessionDiagnostics.TakeLevels(tally: tally).json["peakDb"] as? Double, -120)
        tally.add(window([1, -1]), wallSeconds: 5)
        tally.add(TelemetryWindow(), wallSeconds: 5)
        let json = SessionDiagnostics.TakeLevels(tally: tally).json
        XCTAssertEqual(json["peakDb"] as? Double, 0)
        XCTAssertEqual(json["silentIntervals"] as? Int, 1)
        XCTAssertEqual(json["clippedIntervals"] as? Int, 1)
        XCTAssertEqual(json["shortIntervals"] as? Int, 1)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(json))
    }

    func testCrashBackupState() {
        XCTAssertEqual(SessionDiagnostics.crashBackupState(unavailable: false, failed: false), "ok")
        XCTAssertEqual(SessionDiagnostics.crashBackupState(unavailable: true, failed: false), "unavailable")
        XCTAssertEqual(SessionDiagnostics.crashBackupState(unavailable: false, failed: true), "failed")
        // Deleted to make room: a write the deletion cut short is not a failure.
        XCTAssertEqual(SessionDiagnostics.crashBackupState(unavailable: false, failed: false, dropped: true), "dropped")
        XCTAssertEqual(SessionDiagnostics.crashBackupState(unavailable: false, failed: true, dropped: true), "dropped")
    }

    func testAACIsWrittenInFragmentsAndWAVWithASidecar() {
        XCTAssertEqual(CrashBackup.kind(for: .aac), .fragments)
        XCTAssertEqual(CrashBackup.kind(for: .wav), .sidecar)
    }

    /// A writer that fails as the guest stops is left to that stop, which keeps
    /// what the file holds. Cancelling it there deleted a fragmented take, which
    /// has no sidecar to fall back on. Only a writer with no audio is cancelled.
    func testAWriterThatFailsAsTheTakeStopsIsLeftToTheStop() {
        for hadSamples in [false, true] {
            for hasWriter in [false, true] {
                XCTAssertEqual(WriterTearDown.plan(recording: false, hadSamples: hadSamples, hasWriter: hasWriter),
                               .leaveToStopUnderWay)
            }
        }
        XCTAssertEqual(WriterTearDown.plan(recording: true, hadSamples: true, hasWriter: true), .finishInStop)
        XCTAssertEqual(WriterTearDown.plan(recording: true, hadSamples: false, hasWriter: true), .cancelNow)
        XCTAssertEqual(WriterTearDown.plan(recording: true, hadSamples: true, hasWriter: false), .cancelNow)
    }

    func testTakeInfoIsValidJSON() {
        let take = SessionDiagnostics.TakeInfo(
            end: .saved, cause: "user", seconds: 42, droppedFrames: false,
            interruptions: 1, crashBackup: "ok", voice: VoiceDetector.Status(heard: true, secondsWithoutVoice: 3)
        )
        XCTAssertTrue(JSONSerialization.isValidJSONObject(take.json))
        XCTAssertEqual(take.json["end"] as? String, "saved")
        XCTAssertEqual(take.json["voiceHeard"] as? Bool, true)
        XCTAssertNil(take.json["noVoiceSeconds"], "Sent only past the warning's threshold")
        XCTAssertEqual(take.json["crashBackup"] as? String, "ok")
    }

    func testTakeInfoReportsAVoiceThatWentMissing() {
        let take = SessionDiagnostics.TakeInfo(
            end: .saved, cause: "user", seconds: 4000, droppedFrames: false, interruptions: 0, crashBackup: "ok",
            voice: VoiceDetector.Status(heard: false, secondsWithoutVoice: 4000)
        )
        XCTAssertEqual(take.json["voiceHeard"] as? Bool, false)
        XCTAssertEqual(take.json["noVoiceSeconds"] as? Int, 4000)
    }

    /// The note goes on the confirmation the guest clicks through, so it must
    /// not blame the mic for a short take or a voice that stopped late on.
    func testTakeNote() {
        let fine = VoiceDetector.Status(heard: true, secondsWithoutVoice: 0)
        XCTAssertNil(RecorderViewModel.takeNote(diskReason: nil, remoteStop: false, voice: fine))
        XCTAssertNil(
            RecorderViewModel.takeNote(diskReason: nil, remoteStop: false, voice: VoiceDetector.Status(heard: false, secondsWithoutVoice: 5)),
            "A short take isn't long enough to judge"
        )
        XCTAssertNil(
            RecorderViewModel.takeNote(diskReason: nil, remoteStop: false, voice: VoiceDetector.Status(heard: true, secondsWithoutVoice: 900)),
            "The show ended and the take ran on, which isn't a mic problem"
        )

        let silent = VoiceDetector.Status(heard: false, secondsWithoutVoice: 4000)
        XCTAssertEqual(
            RecorderViewModel.takeNote(diskReason: nil, remoteStop: false, voice: silent),
            "No voice was detected in this recording. Check your microphone before the next take."
        )
        XCTAssertEqual(
            RecorderViewModel.takeNote(diskReason: nil, remoteStop: true, voice: fine),
            "Your producer stopped this recording from the session dashboard."
        )
        let all = RecorderViewModel.takeNote(diskReason: "Disk is full.", remoteStop: true, voice: silent) ?? ""
        XCTAssertEqual(all.components(separatedBy: "\n").count, 3)
        XCTAssertTrue(all.hasPrefix("Recording stopped early. Disk is full."))
    }

    /// An error's message can name a device; only the state's name is sent.
    func testAppStateNameDropsItsPayload() {
        XCTAssertEqual(AppState.error("Jane's AirPods Pro was disconnected").diagnosticName, "error")
        XCTAssertEqual(AppState.ready.diagnosticName, "ready")
    }

    // MARK: - Helpers

    private func fourCC(_ code: String) -> UInt32 {
        code.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// A copy of `format`'s stream description. The pointer CoreMedia returns
    /// points into `format`, so read it while `format` is certainly alive.
    private func streamDescription(of format: CMAudioFormatDescription) throws -> AudioStreamBasicDescription {
        try withExtendedLifetime(format) {
            try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
        }
    }

    /// A 48 kHz linear PCM format description, labelled by `layout` if given.
    private func makeFormat(
        channels: UInt32, bits: UInt32, float: Bool = false, planar: Bool = false, layout: Data?
    ) throws -> CMAudioFormatDescription {
        let bytesPerSample = bits / 8
        var flags = float ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
        flags |= kAudioFormatFlagIsPacked
        if planar { flags |= kAudioFormatFlagIsNonInterleaved }
        let bytesPerFrame = planar ? bytesPerSample : bytesPerSample * channels
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let layoutBytes = layout ?? Data()
        let status = layoutBytes.withUnsafeBytes { raw in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: raw.count,
                layout: raw.isEmpty ? nil : raw.baseAddress?.assumingMemoryBound(to: AudioChannelLayout.self),
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &format
            )
        }
        guard status == noErr, let format else {
            throw NSError(domain: "SessionDiagnosticsTests", code: Int(status))
        }
        return format
    }

    /// An AudioChannelLayout's bytes: `tag`, and a description per label.
    private func channelLayout(tag: AudioChannelLayoutTag, labels: [AudioChannelLabel] = []) -> Data {
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions) ?? 12
        let stride = MemoryLayout<AudioChannelDescription>.stride
        var data = Data(count: max(MemoryLayout<AudioChannelLayout>.size, offset + labels.count * stride))
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let layout = base.assumingMemoryBound(to: AudioChannelLayout.self)
            layout.pointee.mChannelLayoutTag = tag
            layout.pointee.mNumberChannelDescriptions = UInt32(labels.count)
            for (index, label) in labels.enumerated() {
                (base + offset + index * stride).storeBytes(
                    of: AudioChannelDescription(mChannelLabel: label, mChannelFlags: [], mCoordinates: (0, 0, 0)),
                    as: AudioChannelDescription.self
                )
            }
        }
        return data
    }
}

/// When the Cloud heartbeat beats, and as what.
final class HeartbeatScheduleTests: XCTestCase {

    private let start = Date(timeIntervalSinceReferenceDate: 0)
    private func after(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func open() -> HeartbeatSchedule {
        var schedule = HeartbeatSchedule()
        schedule.opened(now: start)
        return schedule
    }

    func testSilentUntilTheRecorderOpens() {
        var schedule = HeartbeatSchedule()
        XCTAssertFalse(schedule.appChanged(isRecording: false, isUploading: true, now: start))
        XCTAssertFalse(schedule.isActive)
        XCTAssertFalse(schedule.nudge(now: start))
    }

    func testAnOpenAppBeatsForAnHourBeforeAnyTake() {
        let schedule = open()
        XCTAssertEqual(schedule.state, "idle")
        XCTAssertFalse(schedule.isOver(now: after(HeartbeatSchedule.idleWindow - 1), isWaiting: false))
        XCTAssertTrue(schedule.isOver(now: after(HeartbeatSchedule.idleWindow), isWaiting: false))
    }

    func testATakeWaitingToUploadKeepsItReachableLonger() {
        let schedule = open()
        XCTAssertFalse(schedule.isOver(now: after(HeartbeatSchedule.idleWindow), isWaiting: true))
        XCTAssertTrue(schedule.isOver(now: after(HeartbeatSchedule.waitingWindow), isWaiting: true))
    }

    func testComingBackToTheAppStartsTheWindowAgain() {
        var schedule = open()
        XCTAssertTrue(schedule.nudge(now: after(5000)))
        XCTAssertFalse(schedule.isOver(now: after(5000 + HeartbeatSchedule.idleWindow - 1), isWaiting: false))
    }

    /// A window that ran from the end of the take let a long upload leave the
    /// dashboard mid-transfer.
    func testRecordingAndUploadingNeverRunOut() {
        var schedule = open()
        schedule.recordingStarted()
        XCTAssertEqual(schedule.state, "recording")
        XCTAssertFalse(schedule.isOver(now: after(100_000), isWaiting: false))
        XCTAssertTrue(schedule.appChanged(isRecording: false, isUploading: true, now: start))
        XCTAssertEqual(schedule.state, "idle")
        XCTAssertFalse(schedule.isOver(now: after(100_000), isWaiting: false))
        XCTAssertTrue(schedule.appChanged(isRecording: false, isUploading: false, now: after(100_000)))
        XCTAssertFalse(schedule.isOver(now: after(100_001), isWaiting: false))
    }

    func testNoChangeIsNothingToReport() {
        var schedule = open()
        schedule.recordingStarted()
        XCTAssertFalse(schedule.appChanged(isRecording: true, isUploading: false, now: start))
    }

    func testSwitchingCloudOffSilencesItUntilItIsBackOn() {
        var schedule = open()
        schedule.deactivate()
        XCTAssertFalse(schedule.appChanged(isRecording: false, isUploading: true, now: start))
        XCTAssertFalse(schedule.nudge(now: start))
        XCTAssertFalse(schedule.isActive)
        schedule.opened(now: start)
        XCTAssertTrue(schedule.isActive)
    }
}

/// The Cloud heartbeat's App Nap opt-out, held while its timer runs.
final class AppNapHoldTests: XCTestCase {

    private final class Activity: NSObject {}

    func testHoldingTwiceBeginsOneActivityAndReleaseEndsIt() {
        var begun: [String] = []
        var ended: [NSObjectProtocol] = []
        let activity = Activity()
        let hold = AppNapHold(reason: "beats", begin: { begun.append($0); return activity },
                              end: { ended.append($0) })
        XCTAssertFalse(hold.isHeld)
        hold.hold()
        hold.hold()
        XCTAssertEqual(begun, ["beats"])
        XCTAssertTrue(hold.isHeld)
        hold.release()
        XCTAssertEqual(ended.count, 1)
        XCTAssertTrue(ended.first === activity)
        XCTAssertFalse(hold.isHeld)
    }

    func testReleasingWhatIsntHeldDoesNothing() {
        var ended = 0
        let hold = AppNapHold(reason: "beats", begin: { _ in Activity() }, end: { _ in ended += 1 })
        hold.release()
        hold.hold()
        hold.release()
        hold.release()
        XCTAssertEqual(ended, 1)
    }

    func testItCanBeHeldAgainAfterARelease() {
        var begun = 0
        let hold = AppNapHold(reason: "beats", begin: { _ in begun += 1; return Activity() }, end: { _ in })
        hold.hold()
        hold.release()
        hold.hold()
        XCTAssertEqual(begun, 2)
        XCTAssertTrue(hold.isHeld)
    }

    /// The real ProcessInfo activity, begun and ended without complaint.
    func testTheDefaultUsesProcessInfo() {
        let hold = AppNapHold(reason: "DoublEnder tests")
        hold.hold()
        XCTAssertTrue(hold.isHeld)
        hold.release()
        XCTAssertFalse(hold.isHeld)
    }
}

/// What the producer can send back on a beat.
final class RemoteCommandTests: XCTestCase {

    private func list(_ text: String) -> [RemoteCommand] {
        RemoteCommand.list(inBeatResponse: Data(text.utf8))
    }

    func testReadsARetry() {
        XCTAssertEqual(list(#"{"commands":[{"id":"c2","kind":"retry"}]}"#),
                       [RemoteCommand(id: "c2", kind: .retry)])
    }

    func testReadsALogRequest() {
        XCTAssertEqual(list(#"{"commands":[{"id":"c3","kind":"log"}]}"#),
                       [RemoteCommand(id: "c3", kind: .log)])
    }

    func testReadsAReminderToRecord() {
        XCTAssertEqual(list(#"{"commands":[{"id":"c4","kind":"remind"}]}"#),
                       [RemoteCommand(id: "c4", kind: .remind)])
    }

    /// The beat says which commands the app takes, so a dashboard that knows
    /// the reminder offers it.
    func testTheAppSaysItTakesReminders() {
        XCTAssertTrue(RemoteCommand.Kind.allCases.map(\.rawValue).contains("remind"))
    }

    /// Only a recorder ready to record shows the reminder, and nothing in it
    /// starts a take.
    func testAReminderIsShownOnlyWhenReadyToRecord() {
        XCTAssertNil(RemoteCommand.answer(toReminderIn: .ready))
        XCTAssertEqual(RemoteCommand.answer(toReminderIn: .recording), .started)
        XCTAssertEqual(RemoteCommand.answer(toReminderIn: .selectingMic), .refused)
        XCTAssertEqual(RemoteCommand.answer(toReminderIn: .error("x")), .refused)
    }

    func testReadsAnInputSwitch() {
        XCTAssertEqual(list(#"{"commands":[{"id":"c5","kind":"switch","input":"2"}]}"#),
                       [RemoteCommand(id: "c5", kind: .switchInput, input: "2")])
    }

    /// A switch has to say which input, in the shape of a ref.
    func testASwitchWithoutAnInputIsPassedOver() {
        for item in [#"{"id":"c5","kind":"switch"}"#,
                     #"{"id":"c5","kind":"switch","input":""}"#,
                     #"{"id":"c5","kind":"switch","input":2}"#,
                     #"{"id":"c5","kind":"switch","input":"usb"}"#,
                     #"{"id":"c5","kind":"switch","input":"12345"}"#,
                     #"{"id":"c5","kind":"switch","input":"-1"}"#] {
            XCTAssertTrue(list(#"{"commands":[\#(item)]}"#).isEmpty, item)
        }
    }

    func testTheAppSaysItTakesInputSwitches() {
        XCTAssertTrue(RemoteCommand.Kind.allCases.map(\.rawValue).contains("switch"))
    }

    /// The guest is asked only while ready to record, and only about an input
    /// that is there and isn't the one in use.
    func testASwitchIsAskedOnlyWhenReadyAndThere() {
        XCTAssertNil(RemoteCommand.answer(toSwitchTo: "mv7", current: "built-in", in: .ready))
        XCTAssertEqual(RemoteCommand.answer(toSwitchTo: "mv7", current: "mv7", in: .ready), .started)
        XCTAssertEqual(RemoteCommand.answer(toSwitchTo: nil, current: "built-in", in: .ready), .refused)
        XCTAssertEqual(RemoteCommand.answer(toSwitchTo: "mv7", current: "built-in", in: .recording), .refused)
        XCTAssertEqual(RemoteCommand.answer(toSwitchTo: "mv7", current: "built-in", in: .selectingMic), .refused)
        XCTAssertEqual(RemoteCommand.answer(toSwitchTo: "mv7", current: "built-in", in: .error("x")), .refused)
    }

    /// Refs are handed out in order and stay with their device.
    func testInputRefsStayWithTheirDevice() {
        var refs = InputRefs()
        XCTAssertEqual(refs.ref(for: "BuiltInMicrophoneDevice"), "1")
        XCTAssertEqual(refs.ref(for: "AppleUSBAudioEngine:Shure:MV7"), "2")
        XCTAssertEqual(refs.ref(for: "BuiltInMicrophoneDevice"), "1")
        XCTAssertEqual(refs.uid(for: "2"), "AppleUSBAudioEngine:Shure:MV7")
        XCTAssertNil(refs.uid(for: "3"))
        XCTAssertTrue(InputRefs.isRef("2"))
        XCTAssertTrue(InputRefs.isRef("12"))
        XCTAssertFalse(InputRefs.isRef(""))
        XCTAssertFalse(InputRefs.isRef("12345"))
        XCTAssertFalse(InputRefs.isRef("٣"))
    }

    func testALongLogKeepsItsStartAndEnd() {
        let text = "HEAD" + String(repeating: "x", count: 2000) + "TAIL"
        let clipped = RemoteCommand.clippedLog(text, limit: 400)
        XCTAssertLessThanOrEqual(clipped.count, 400)
        XCTAssertTrue(clipped.hasPrefix("HEAD"))
        XCTAssertTrue(clipped.hasSuffix("TAIL"))
        XCTAssertEqual(RemoteCommand.clippedLog("short"), "short")
    }

    func testPassesOverWhatItCannotUse() {
        XCTAssertTrue(list(#"{"ok":true}"#).isEmpty)
        XCTAssertTrue(list(#"{"commands":[{"id":"c1","kind":"format-disk"}]}"#).isEmpty)
        XCTAssertTrue(list(#"{"commands":[{"id":"c1","kind":"message","text":"x"}]}"#).isEmpty)
        XCTAssertTrue(list(#"{"commands":[{"id":"","kind":"retry"}]}"#).isEmpty)
        XCTAssertTrue(list("<!doctype html>").isEmpty)
    }

    /// The response repeats a command until the answer arrives.
    func testEachCommandIsGivenOnce() {
        var ledger = CommandLedger()
        let command = RemoteCommand(id: "c1", kind: .retry)
        XCTAssertEqual(ledger.new(among: [command]), [command])
        XCTAssertTrue(ledger.new(among: [command]).isEmpty)
    }

    func testAnswersAreSentUntilTheyArrive() {
        var ledger = CommandLedger()
        ledger.report(.shown, for: "c1")
        let sent = ledger.pending
        // Sent while the beat carrying "shown" was out.
        ledger.report(.sent, for: "c1")
        ledger.delivered(sent)
        XCTAssertEqual(ledger.pending, ["c1": .sent])
        ledger.delivered(ledger.pending)
        XCTAssertTrue(ledger.pending.isEmpty)
    }
}

