import AVFoundation
import XCTest
@testable import DoublEnder

/// The marker beside a take written in fragments, and what launch-time
/// recovery does with a take whose marker was left behind.
final class TakeInProgressTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TakeInProgressTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func entries() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    }

    func testTheMarkerIsAHiddenFileNamedForItsTake() {
        let take = dir.appendingPathComponent("Ada Lovelace.m4a")
        let cloud = TakeInProgress.markerURL(for: take, cloud: true)
        XCTAssertEqual(cloud.lastPathComponent, ".Ada Lovelace.m4a.recording")
        XCTAssertEqual(TakeInProgress.takeURL(forMarker: cloud, cloud: true)?.lastPathComponent, take.lastPathComponent)
        let local = TakeInProgress.markerURL(for: take, cloud: false)
        XCTAssertEqual(local.lastPathComponent, ".Ada Lovelace.m4a.recording-local")
        XCTAssertEqual(TakeInProgress.takeURL(forMarker: local, cloud: false)?.lastPathComponent, take.lastPathComponent)
    }

    /// Cloud offers the takes it recovers for upload, so it must never take a
    /// Local one, and Local must never take, and delete, a Cloud take's marker.
    /// Cloud 2.11.9cr and 2.11.10cr test `hasSuffix(".recording")` as `cloud:
    /// true` does, so they leave a Local marker alone too.
    func testEachAppFindsOnlyItsOwnMarkers() throws {
        let take = dir.appendingPathComponent("Ada.m4a")
        let cloud = TakeInProgress.markerURL(for: take, cloud: true)
        let local = TakeInProgress.markerURL(for: take, cloud: false)
        XCTAssertNil(TakeInProgress.takeURL(forMarker: local, cloud: true))
        XCTAssertFalse(local.lastPathComponent.hasSuffix(".recording"))
        XCTAssertNil(TakeInProgress.takeURL(forMarker: cloud, cloud: false))
        try Data().write(to: cloud)
        try Data().write(to: local)
        XCTAssertEqual(TakeInProgress.markersLeftByEndedTakes(in: try entries(), cloud: true).map(\.lastPathComponent),
                       [cloud.lastPathComponent])
        XCTAssertEqual(TakeInProgress.markersLeftByEndedTakes(in: try entries(), cloud: false).map(\.lastPathComponent),
                       [local.lastPathComponent])
    }

    func testOtherFilesAreNotMarkers() {
        for name in [".DS_Store", "Ada.m4a.recording", ".recording", ".recording-local", ".Ada.m4a", "Ada.m4a"] {
            XCTAssertNil(TakeInProgress.takeURL(forMarker: dir.appendingPathComponent(name), cloud: true), name)
            XCTAssertNil(TakeInProgress.takeURL(forMarker: dir.appendingPathComponent(name), cloud: false), name)
        }
    }

    /// Held while the take records, so a scan by another copy of the app leaves it.
    func testARecordingTakeIsNotLeftOver() throws {
        let marker = try XCTUnwrap(TakeInProgress(take: dir.appendingPathComponent("Ada.m4a")))
        defer { marker.finish() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.markerURL.path))
        XCTAssertEqual(TakeInProgress.markersLeftByEndedTakes(in: try entries()), [])
    }

    func testATakeThatEndsAsPlannedLeavesNoMarker() throws {
        let marker = try XCTUnwrap(TakeInProgress(take: dir.appendingPathComponent("Ada.m4a")))
        marker.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.markerURL.path))
    }

    /// What a crash leaves: the kernel lets go of the lock, the file stays.
    func testATakeThatNeverFinishedIsFoundAtLaunch() throws {
        let marker = try XCTUnwrap(TakeInProgress(take: dir.appendingPathComponent("Ada.m4a")))
        marker.leaveForRecovery()
        XCTAssertEqual(TakeInProgress.markersLeftByEndedTakes(in: try entries()).map(\.lastPathComponent),
                       [".Ada.m4a" + TakeInProgress.suffix()])
    }

    func testRecoveryOfAMissingTake() {
        XCTAssertEqual(TakeInProgress.recovery(forTake: dir.appendingPathComponent("Gone.m4a")), .missing)
    }

    /// The app ended before the first fragment: headers only, deleted.
    func testRecoveryOfAnEmptyShell() throws {
        let take = dir.appendingPathComponent("Shell.m4a")
        try Data(repeating: 0, count: 2048).write(to: take)
        XCTAssertEqual(TakeInProgress.recovery(forTake: take), .empty)
    }

    /// Too big to be sure it holds nothing: kept, never deleted.
    func testAnUnreadableTakeOfAnySizeIsKept() throws {
        let take = dir.appendingPathComponent("Garbled.m4a")
        try Data(repeating: 7, count: Int(TakeInProgress.emptyShellMaxBytes) + 1).write(to: take)
        XCTAssertEqual(TakeInProgress.recovery(forTake: take), .unreadable)
    }

    /// The point of fragments: a take whose writer never finished, as after a
    /// crash, reads up to its last fragment.
    func testAnUnfinishedFragmentedTakeReads() throws {
        let take = dir.appendingPathComponent("Crashed.m4a")
        let writer = try AVAssetWriter(outputURL: take, fileType: .m4a)
        writer.movieFragmentInterval = CrashBackup.fragmentInterval
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 256_000,
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        defer { writer.cancelWriting() }

        // Ten seconds of tone, so that several fragments are due.
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &description)
        let frames = 4800
        for chunk in 0..<100 {
            // Typed step by step: Xcode 26.3 gave up type-checking this as one expression.
            let start: Int = chunk * frames
            let step: Double = 2 * Double.pi * 440 / 48_000
            var samples: [Float] = (0..<frames).map { (i: Int) -> Float in
                let phase: Double = Double(start + i) * step
                return Float(0.3 * sin(phase))
            }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: frames * 4,
                                               blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                               dataLength: frames * 4, flags: 0, blockBufferOut: &block)
            samples.withUnsafeMutableBytes {
                _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!,
                                                  offsetIntoDestination: 0, dataLength: frames * 4)
            }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block!, formatDescription: description!, sampleCount: frames,
                presentationTimeStamp: CMTime(value: CMTimeValue(chunk * frames), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &buffer)
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { usleep(1000) }
            XCTAssertTrue(input.append(buffer!))
        }

        // The writer flushes fragments as it goes; give it a moment.
        let deadline = Date().addingTimeInterval(10)
        var seconds = TakeInProgress.readableSeconds(of: take) ?? 0
        while seconds < 6, Date() < deadline {
            usleep(100_000)
            seconds = TakeInProgress.readableSeconds(of: take) ?? 0
        }
        XCTAssertGreaterThanOrEqual(seconds, 6, "an unfinished fragmented take should read up to its last fragment")
        XCTAssertEqual(TakeInProgress.recovery(forTake: take), .recovered)
    }
}
