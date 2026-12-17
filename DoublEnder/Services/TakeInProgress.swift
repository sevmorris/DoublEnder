import AVFoundation
import Darwin
import Foundation
import OSLog

/// Crash protection for a take written in fragments (`CrashBackup.Kind.fragments`:
/// AAC), in place of a `.pcmrec` sidecar.
///
/// The writer adds a fragment to the .m4a every `CrashBackup.fragmentInterval`,
/// so a take cut off by a crash or a power cut can be read up to its last
/// fragment, with no second copy of the audio. What it cannot say is that the
/// take never finished: a fragmented file opens like a finished one. This
/// marker says it. It is an empty hidden file beside the take, `.NAME.recording`
/// in DoublEnder Cloud and `.NAME.recording-local` in the public DoublEnder,
/// created locked when the take starts and deleted when the take ends in any
/// planned way. The lock is the sidecar's, flock(2), held while the take
/// records, so another copy of the app scanning the Desktop leaves a live take
/// alone, and the kernel drops it however the process ends. A marker nobody
/// holds is a take that never finished, for crash recovery at the next launch.
///
/// Each app recovers only its own takes: the two can share a Desktop, and Cloud
/// offers what it recovers for upload, which a Local take must never be. The
/// endings keep them apart, for copies already installed too: Cloud 2.11.9cr
/// and 2.11.10cr look only for `.recording`, which `.recording-local` doesn't
/// end with, and Local before 2.11.11 looks for no marker at all.
final class TakeInProgress {
    /// The ending of this app's markers.
    static func suffix(cloud: Bool = CrashBackup.isCloudBuild) -> String {
        cloud ? ".recording" : ".recording-local"
    }

    private static let logger = Logger(subsystem: DiagnosticLogger.subsystem, category: "TakeInProgress")

    let markerURL: URL
    private var fd: Int32
    private let guardLock = NSLock()

    /// The marker for `take`: hidden, beside it.
    static func markerURL(for take: URL, cloud: Bool = CrashBackup.isCloudBuild) -> URL {
        take.deletingLastPathComponent().appendingPathComponent("." + take.lastPathComponent + suffix(cloud: cloud))
    }

    /// The take a marker stands for, or nil when `marker` isn't one.
    static func takeURL(forMarker marker: URL, cloud: Bool = CrashBackup.isCloudBuild) -> URL? {
        let name = marker.lastPathComponent
        let suffix = suffix(cloud: cloud)
        guard name.hasPrefix("."), name.hasSuffix(suffix), name.count > 1 + suffix.count else { return nil }
        let takeName = String(name.dropFirst().dropLast(suffix.count))
        return marker.deletingLastPathComponent().appendingPathComponent(takeName)
    }

    /// The markers among `entries` whose take is not still recording, in this
    /// process or another: takes that never finished. This app's only.
    static func markersLeftByEndedTakes(in entries: [URL], cloud: Bool = CrashBackup.isCloudBuild) -> [URL] {
        entries.filter { takeURL(forMarker: $0, cloud: cloud) != nil && !InUseLock.isHeld($0) }
    }

    /// Creates the marker for `take`, locked. Nil when it can't: the take then
    /// records without crash protection.
    init?(take: URL) {
        let url = Self.markerURL(for: take)
        // As `PCMSidecar` creates its file: locked in the same step, without
        // waiting (O_NONBLOCK, cleared once taken), not inherited by a tool
        // this process starts (O_CLOEXEC).
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            Self.logger.error("Could not create \(url.lastPathComponent, privacy: .public): errno \(errno, privacy: .public)")
            return nil
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        self.markerURL = url
        self.fd = fd
    }

    /// The take ended as planned (saved, discarded, or nothing captured): the
    /// marker goes. Deleted before the lock is let go, so no scan in between
    /// can find it unlocked. From any thread.
    func finish() {
        guardLock.lock()
        defer { guardLock.unlock() }
        guard fd >= 0 else { return }
        unlink(markerURL.path)
        Darwin.close(fd)
        fd = -1
    }

    /// The take did not finish: the marker stays, unlocked, for crash recovery
    /// at the next launch. From any thread.
    func leaveForRecovery() {
        guardLock.lock()
        defer { guardLock.unlock() }
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit { leaveForRecovery() }

    /// How many seconds of audio the file at `url` holds, as AVFoundation reads
    /// it; nil when it can't be read. A fragmented take cut off by a crash
    /// reads up to its last whole fragment.
    static func readableSeconds(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let rate = file.fileFormat.sampleRate
        guard rate > 0 else { return nil }
        return Double(file.length) / rate
    }

    /// What launch-time recovery does with the take a leftover marker names.
    enum Recovery: Equatable {
        /// It holds audio: offer it like any recovered take.
        case recovered
        /// It never got as far as its first fragment: an empty shell, deleted.
        case empty
        /// It can't be read and isn't small enough to be sure it's empty: kept.
        case unreadable
        /// It isn't there.
        case missing
    }

    /// The largest unreadable take treated as an empty shell. A take writes no
    /// audio until its first fragment, and until then holds only its headers,
    /// well under this.
    static let emptyShellMaxBytes: Int64 = 64 * 1024

    static func recovery(forTake take: URL) -> Recovery {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: take.path)[.size] as? NSNumber)?.int64Value else {
            return .missing
        }
        if let seconds = readableSeconds(of: take), seconds > 0 { return .recovered }
        return size <= emptyShellMaxBytes ? .empty : .unreadable
    }
}
