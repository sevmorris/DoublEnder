import Foundation

enum DiskSpaceChecker {

    /// Minimum free space before starting an AAC recording (~50 MB).
    private static let minimumFreeBytesAAC: Int64 = 50 * 1024 * 1024
    /// WAV is ~8.6 MB/min at 48 kHz mono int24 (48,000 × 3 bytes × 60 s), and
    /// more at a higher native rate — require more headroom up front.
    private static let minimumFreeBytesWAV: Int64 = 200 * 1024 * 1024

    /// Free space below which a take in progress deletes its crash backup
    /// (`PCMSidecar`) and records on without it. The backup is uncompressed
    /// 32-bit float, about 690 MB an hour at 48 kHz: six times what an AAC
    /// take's own file uses (about 115 MB an hour), and more than a WAV's.
    /// Without it, 1 GB holds about 8 more hours of AAC before the stop at
    /// `minimumFreeBytes`, where with it it held about 1. A crash after that
    /// loses the take, since an M4A is unplayable until it is finished.
    static let crashBackupDropFreeBytes: Int64 = 1024 * 1024 * 1024

    /// True when a take with `freeBytes` left on the Desktop's volume should
    /// give up its crash backup. False when the space can't be read: the stop
    /// check, which fails closed, deals with that.
    static func shouldDropCrashBackup(freeBytes: Int64?) -> Bool {
        guard let freeBytes else { return false }
        return freeBytes < crashBackupDropFreeBytes
    }

    static func minimumFreeBytes(for format: OutputFormat) -> Int64 {
        switch format {
        case .aac: return minimumFreeBytesAAC
        case .wav: return minimumFreeBytesWAV
        }
    }

    /// Returns nil when the volume has enough space, or a user-facing message.
    static func recordingBlockedReason(for directory: URL, format: OutputFormat = .aac) -> String? {
        let required = minimumFreeBytes(for: format)
        guard let free = availableBytes(at: directory) else {
            return "Could not verify available disk space. Free up space on the Desktop and try again."
        }
        guard free < required else { return nil }
        let mb = max(1, free / (1024 * 1024))
        let requiredMB = max(1, required / (1024 * 1024))
        return "Not enough disk space on Desktop (\(mb) MB free). Free at least \(requiredMB) MB before recording."
    }

    /// Free space for recordings at `directory`, in whole MB, or nil if the
    /// volume can't be queried. For diagnostics.
    static func availableMegabytes(at directory: URL) -> Int? {
        availableBytes(at: directory).map { Int($0 / (1024 * 1024)) }
    }

    /// Free space for recordings at `url`, in bytes, or nil if the volume
    /// can't be queried.
    static func availableBytes(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }
        return freeBytes(
            importantUsage: values.volumeAvailableCapacityForImportantUsage,
            plain: values.volumeAvailableCapacity.map(Int64.init)
        )
    }

    /// The free space to go by, from the two figures macOS gives for a volume.
    ///
    /// The important-usage figure is the better one where it exists, since it
    /// counts what macOS would purge to make room. On volumes other than the
    /// startup disk it can be 0 however much is free (seen on ExFAT, FAT32,
    /// HFS+ and APFS disk images), so a 0 is not believed without the plain
    /// figure. A volume that is really full has 0 for both.
    static func freeBytes(importantUsage: Int64?, plain: Int64?) -> Int64? {
        if let importantUsage, importantUsage > 0 { return importantUsage }
        return plain ?? importantUsage
    }
}
