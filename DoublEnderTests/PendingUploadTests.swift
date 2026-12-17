import XCTest
@testable import DoublEnder

/// Cloud's record of a take still to be uploaded. The type compiles into both
/// builds so these run in public CI; only Cloud keeps one.
final class PendingUploadTests: XCTestCase {

    private let take = URL(fileURLWithPath: "/Users/guest/Desktop/Ada.m4a")
    private let other = URL(fileURLWithPath: "/Users/guest/Desktop/Ada_2.m4a")

    func testItSurvivesDefaults() throws {
        let record = PendingUpload(path: take.path, sessionURI: "https://storage.test/session", crc32c: "AAAAAA==")
        XCTAssertEqual(PendingUpload.decode(try XCTUnwrap(record.encoded)), record)
        XCTAssertNil(PendingUpload.decode(nil))
        XCTAssertNil(PendingUpload.decode(""))
    }

    /// A build before resumable uploads stored the path alone.
    func testABarePathIsARecordWithNoSession() {
        XCTAssertEqual(PendingUpload.decode(take.path), PendingUpload(path: take.path))
    }

    func testStartingAnUploadKeepsTheSessionOfTheSameFile() {
        let existing = PendingUpload(path: take.path, sessionURI: "https://storage.test/session", crc32c: "AAAAAA==")
        XCTAssertEqual(PendingUpload.starting(take, existing: existing), existing)
        XCTAssertEqual(PendingUpload.starting(take, existing: nil), PendingUpload(path: take.path))
    }

    /// Another file's session holds that file's bytes and checksum: sending
    /// this file to it can only end in a checksum refusal, at every retry.
    func testAnotherFilesSessionIsNeverCarriedOver() {
        let existing = PendingUpload(path: take.path, sessionURI: "https://storage.test/session", crc32c: "AAAAAA==")
        XCTAssertEqual(PendingUpload.starting(other, existing: existing), PendingUpload(path: other.path))
        XCTAssertNil(existing.session(for: other))
    }

    func testTheSessionNeedsBothItsAddressAndItsChecksum() throws {
        let whole = PendingUpload(path: take.path, sessionURI: "https://storage.test/session", crc32c: "AAAAAA==")
        let session = try XCTUnwrap(whole.session(for: take))
        XCTAssertEqual(session.uri, URL(string: "https://storage.test/session"))
        XCTAssertEqual(session.crc32c, "AAAAAA==")

        XCTAssertNil(PendingUpload(path: take.path, sessionURI: "https://storage.test/session").session(for: take))
        XCTAssertNil(PendingUpload(path: take.path, crc32c: "AAAAAA==").session(for: take))
        XCTAssertNil(PendingUpload(path: take.path).session(for: take))
        XCTAssertNil(whole.withoutSession.session(for: take))
        XCTAssertEqual(whole.withoutSession.path, take.path)
    }

    /// Cloud Storage keeps a session for a week. After that it answers 404,
    /// and 410 for one it dropped sooner; either way the upload has to start
    /// again. Anything else is a failure of this attempt, and the session is
    /// what makes the next one resume.
    func testOnlyAMissingSessionIsGivenUp() {
        XCTAssertTrue(PendingUpload.sessionIsGone(status: 404))
        XCTAssertTrue(PendingUpload.sessionIsGone(status: 410))
        for status in [nil, 308, 400, 403, 408, 429, 500, 503] as [Int?] {
            XCTAssertFalse(PendingUpload.sessionIsGone(status: status), "\(String(describing: status))")
        }
    }

    /// A session that refused the file's checksum answers 400 for good, so it
    /// is dropped with one Cloud Storage no longer has. Everything else that
    /// fails an attempt keeps the session, so the next attempt resumes.
    func testASessionThatFailedItsChecksumIsGivenUp() {
        XCTAssertTrue(PendingUpload.sessionIsSpent(status: nil, checksumRejected: true))
        for status in [400, 404, 410] {
            XCTAssertTrue(PendingUpload.sessionIsSpent(status: status, checksumRejected: false), "\(status)")
        }
        for status in [nil, 308, 403, 408, 429, 500, 503] as [Int?] {
            XCTAssertFalse(PendingUpload.sessionIsSpent(status: status, checksumRejected: false),
                           "\(String(describing: status))")
        }
    }
}

/// Defaults held in memory, for what `PendingUploads` calls. Each call is safe
/// by itself, as `UserDefaults` is, and nothing joins a read to the write after
/// it: that is the store's lock to do. A read waits a moment before returning,
/// so that without the lock other threads save in between and takes are lost.
/// Anything not overridden here goes to the suite it was opened with, never to
/// the app's own domain.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func string(forKey key: String) -> String? {
        lock.lock()
        let value = values[key] as? String
        lock.unlock()
        usleep(100)
        return value
    }

    override func set(_ value: Any?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }

    override func removeObject(forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        values[key] = nil
    }
}

/// Every take still to be uploaded, kept across quits. LATER and SKIP mean more
/// than one can wait.
final class PendingUploadsTests: XCTestCase {

    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingUploadsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = folder.appendingPathComponent("defaults").path
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName: suite)
        defaults = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func take(_ name: String) -> URL { folder.appendingPathComponent(name) }

    func testTakesWaitInTheOrderTheyCame() {
        var uploads = PendingUploads()
        uploads.add(take("A.m4a"))
        uploads.add(take("B.m4a"))
        uploads.add(take("A.m4a"))
        XCTAssertEqual(uploads.paths, [take("A.m4a").path, take("B.m4a").path])
    }

    /// A take already waiting keeps its session: the upload resumes.
    func testAddingAWaitingTakeAgainKeepsItsSession() {
        var uploads = PendingUploads()
        uploads.add(take("A.m4a"))
        uploads.update(PendingUpload(path: take("A.m4a").path, sessionURI: "https://storage.test/s", crc32c: "AAAAAA=="))
        uploads.add(take("A.m4a"))
        XCTAssertNotNil(uploads.record(for: take("A.m4a"))?.session(for: take("A.m4a")))
    }

    /// Success removes that take only: others wait behind it.
    func testRemovingATakeLeavesTheOthers() {
        var uploads = PendingUploads()
        uploads.add(take("A.m4a"))
        uploads.add(take("B.m4a"))
        uploads.remove(take("A.m4a"))
        XCTAssertEqual(uploads.paths, [take("B.m4a").path])
    }

    func testTakesWhoseFilesAreGoneAreForgotten() throws {
        try Data().write(to: take("Kept.m4a"))
        var uploads = PendingUploads()
        uploads.add(take("Deleted.m4a"))
        uploads.add(take("Kept.m4a"))
        let left = uploads.dropMissing { FileManager.default.fileExists(atPath: $0) }
        XCTAssertEqual(left.map(\.path), [take("Kept.m4a").path])
    }

    /// A take moved off the Desktop is still forgotten, but the launch now
    /// learns which, to tell the guest; it used to say nothing.
    func testTakesWhoseFilesAreGoneAreReported() throws {
        try Data().write(to: take("Kept.m4a"))
        var uploads = PendingUploads()
        uploads.add(take("Moved.m4a"))
        uploads.add(take("Kept.m4a"))
        uploads.add(take("Deleted.m4a"))
        let missing = uploads.removeMissing { FileManager.default.fileExists(atPath: $0) }
        XCTAssertEqual(missing.map(\.path), [take("Moved.m4a").path, take("Deleted.m4a").path])
        XCTAssertEqual(uploads.paths, [take("Kept.m4a").path])
        XCTAssertEqual(uploads.removeMissing { FileManager.default.fileExists(atPath: $0) }, [], "told once")
    }

    func testTheNoticeNamesWhatIsMissing() {
        XCTAssertEqual(MissingTakesNotice.title(count: 1), "A recording waiting to upload is missing")
        XCTAssertEqual(MissingTakesNotice.title(count: 3), "3 recordings waiting to upload are missing")
        XCTAssertEqual(MissingTakesNotice.message(names: ["Ada.m4a"]),
                       "\u{201C}Ada.m4a\u{201D} is no longer where it was saved, so it can't be uploaded. "
                       + "If you moved it, send it to your producer another way.")
        XCTAssertEqual(MissingTakesNotice.message(names: ["Ada.m4a", "Bo.m4a", "Cy.m4a"]),
                       "\u{201C}Ada.m4a\u{201D} and 2 more are no longer where they were saved, so they can't be "
                       + "uploaded. If you moved them, send them to your producer another way.")
    }

    func testTheListSurvivesAQuit() {
        var uploads = PendingUploads()
        uploads.add(take("A.m4a"))
        uploads.add(take("B.m4a"))
        uploads.save(to: defaults)
        XCTAssertEqual(PendingUploads.load(from: defaults), uploads)
    }

    /// 2.8.4 kept one record under its own key: it becomes the list.
    func testASingleRecordFromBeforeBecomesTheList() throws {
        let old = PendingUpload(path: take("Old.m4a").path, sessionURI: "https://storage.test/s", crc32c: "AAAAAA==")
        defaults.set(try XCTUnwrap(old.encoded), forKey: PendingUploads.legacyKey)
        XCTAssertEqual(PendingUploads.load(from: defaults).items, [old])
        // And a bare path, from before resumable uploads.
        defaults.set(take("Older.m4a").path, forKey: PendingUploads.legacyKey)
        XCTAssertEqual(PendingUploads.load(from: defaults).paths, [take("Older.m4a").path])
    }

    /// A rollback to a version from before the list reads the old key: the
    /// oldest take is there, as a single record that version understands.
    func testTheOldKeyStillHoldsTheOldestTake() {
        var uploads = PendingUploads()
        uploads.add(take("A.m4a"))
        uploads.add(take("B.m4a"))
        uploads.save(to: defaults)
        XCTAssertEqual(PendingUpload.decode(defaults.string(forKey: PendingUploads.legacyKey))?.path, take("A.m4a").path)

        uploads.remove(take("A.m4a"))
        uploads.remove(take("B.m4a"))
        uploads.save(to: defaults)
        XCTAssertNil(defaults.string(forKey: PendingUploads.listKey))
        XCTAssertNil(defaults.string(forKey: PendingUploads.legacyKey))
    }

    /// The upload writes its session from a background thread while the main
    /// thread adds a take: neither change may be lost.
    ///
    /// The store's lock is what is tested, so the values are kept in memory
    /// (`MemoryDefaults`), not in this test's suite. A suite named by a path
    /// can stop showing what is set once it reads its file (`UserDefaults.app`
    /// says more). That failed this test on macos-26 (2026-11-28): every
    /// change after the 139th saved to a list that no read showed.
    func testChangesFromTwoThreadsAreNeverLost() throws {
        let memory = try XCTUnwrap(MemoryDefaults(suiteName: suite))
        let store = PendingUploadStore(defaults: memory)
        let takes = (0..<200).map { take("Take-\($0).m4a") }
        DispatchQueue.concurrentPerform(iterations: takes.count) { index in
            store.change { $0.add(takes[index]) }
        }
        XCTAssertEqual(Set(store.current.paths), Set(takes.map(\.path)))
    }

    // MARK: - Uploading by itself

    private func situation(cloudOn: Bool = true, idle: Bool = true, dialogUp: Bool = false,
                           networkReady: Bool = true, lastStart: Date? = nil, now: Date = Date()) -> AutomaticUpload.Situation {
        AutomaticUpload.Situation(cloudOn: cloudOn, idle: idle, dialogUp: dialogUp, networkReady: networkReady,
                                  lastStart: lastStart, now: now)
    }

    func testAWaitingTakeUploadsByItselfOnlyWhenNothingElseIsGoingOn() {
        XCTAssertTrue(AutomaticUpload.mayStart(situation()))
        XCTAssertFalse(AutomaticUpload.mayStart(situation(cloudOn: false)), "cloud switched off")
        XCTAssertFalse(AutomaticUpload.mayStart(situation(idle: false)), "a take, or another upload")
        XCTAssertFalse(AutomaticUpload.mayStart(situation(dialogUp: true)), "the name prompt, a dialog")
        XCTAssertFalse(AutomaticUpload.mayStart(situation(networkReady: false)), "offline")
    }

    /// A Wi-Fi that flickers does not start an upload at every flicker.
    func testAutomaticStartsAreSpacedOut() {
        let now = Date()
        XCTAssertFalse(AutomaticUpload.mayStart(situation(lastStart: now.addingTimeInterval(-10), now: now)))
        XCTAssertTrue(AutomaticUpload.mayStart(situation(lastStart: now.addingTimeInterval(-AutomaticUpload.minimumGap),
                                                         now: now)))
    }

    func testTheOldestTakeGoesFirstUnlessItIsPutOffOrSpent() throws {
        var uploads = PendingUploads()
        for name in ["A.m4a", "B.m4a", "C.m4a"] {
            uploads.add(take(name))
            try Data().write(to: take(name))
        }
        let exists = { FileManager.default.fileExists(atPath: $0) }
        XCTAssertEqual(AutomaticUpload.next(in: uploads, skipped: [], attempts: [:], exists: exists)?.path,
                       take("A.m4a").path)
        // SKIP at launch: not before the next launch.
        XCTAssertEqual(AutomaticUpload.next(in: uploads, skipped: [take("A.m4a").path], attempts: [:], exists: exists)?.path,
                       take("B.m4a").path)
        // A take that failed by itself three times waits for the guest, or the next launch.
        XCTAssertEqual(AutomaticUpload.next(in: uploads, skipped: [],
                                            attempts: [take("A.m4a").path: AutomaticUpload.maximumAttempts],
                                            exists: exists)?.path,
                       take("B.m4a").path)
        try FileManager.default.removeItem(at: take("B.m4a"))
        XCTAssertEqual(AutomaticUpload.next(in: uploads, skipped: [take("A.m4a").path], attempts: [:], exists: exists)?.path,
                       take("C.m4a").path)
        XCTAssertNil(AutomaticUpload.next(in: uploads, skipped: Set(uploads.paths), attempts: [:], exists: exists))
    }

    /// Two copies of the app share the list of takes waiting (the installed
    /// one and one opened from the disk image, say). The one uploading a take
    /// holds it locked; the other used to start it too, under an object name
    /// of its own when no session was stored yet, and the producer got it twice.
    func testATakeAnotherCopyIsUploadingIsPassedOver() throws {
        var uploads = PendingUploads()
        for name in ["A.m4a", "B.m4a"] {
            uploads.add(take(name))
            try Data().write(to: take(name))
        }
        // The other copy's lock, taken with open(2), as it takes it.
        let fd = open(take("A.m4a").path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let exists = { FileManager.default.fileExists(atPath: $0) }
        XCTAssertEqual(AutomaticUpload.next(in: uploads, skipped: [], attempts: [:], exists: exists)?.path,
                       take("B.m4a").path, "started a take another copy is uploading")
    }

    // MARK: - Words

    func testTheFaceplateCountsTheTakesWaiting() {
        XCTAssertEqual(RecorderViewModel.waitingUploadsLine(1), "1 recording waiting to upload")
        XCTAssertEqual(RecorderViewModel.waitingUploadsLine(3), "3 recordings waiting to upload")
    }

    func testTheFailedCardSaysWhatLaterDoes() {
        XCTAssertTrue(FaceplateUploadFailedView.message(canPutOff: true).contains("Later to keep recording"))
        XCTAssertFalse(FaceplateUploadFailedView.message(canPutOff: false).contains("Later"))
    }
}


/// The waits between one upload's attempts.
final class UploadRetryTests: XCTestCase {

    private let offline = URLError(.notConnectedToInternet)
    private let lost = URLError(.networkConnectionLost)

    /// A closed lid or a lost Wi-Fi: the attempts fail while the Mac has no
    /// connection, and Wi-Fi takes longer to rejoin after the wake than the
    /// 2 + 4 + 8 s the retries wait. They used to be spent there, and the guest
    /// was told the upload had failed. Now they wait for the connection.
    func testFailuresWithNoConnectionSpendNoRetries() {
        var retry = UploadRetry()
        for _ in 0..<5 {
            let wait = retry.next(after: offline, nonRetryable: false, networkReady: false)
            XCTAssertEqual(wait, .network, "a retry was spent while the Mac had no connection")
        }
        XCTAssertEqual(retry.retriesSpent, 0)
        // Back online, an upload still has all three retries.
        XCTAssertEqual(retry.next(after: lost, nonRetryable: false, networkReady: true), .backoff(2))
        XCTAssertEqual(retry.next(after: lost, nonRetryable: false, networkReady: true), .backoff(4))
        XCTAssertEqual(retry.next(after: lost, nonRetryable: false, networkReady: true), .backoff(8))
        XCTAssertEqual(retry.next(after: lost, nonRetryable: false, networkReady: true), .giveUp)
    }

    /// The wait ends as soon as the connection is back, and in all it is
    /// capped: past the cap the retries are spent as they always were.
    func testTheWaitForTheConnectionEndsWhenItIsBackAndIsCapped() async throws {
        var retry = UploadRetry()
        var slept: UInt64 = 0
        try await retry.waitForNetwork(isReady: { slept >= 10 }, sleep: { slept += $0 })
        XCTAssertEqual(slept, 10)

        try await retry.waitForNetwork(isReady: { false }, sleep: { slept += $0 })
        XCTAssertEqual(retry.networkWaited, UploadRetry.networkWaitLimit)
        XCTAssertEqual(retry.next(after: offline, nonRetryable: false, networkReady: false), .backoff(2),
                       "an upload with no connection must still end")
    }

    /// Called off (LATER, a quit): the wait stops at once.
    func testACalledOffWaitStops() async {
        var retry = UploadRetry()
        struct Stop: Error {}
        do {
            try await retry.waitForNetwork(isReady: { false }, sleep: { _ in throw Stop() })
            XCTFail("the wait went on")
        } catch {}
        XCTAssertEqual(retry.networkWaited, 0)
    }

    /// Cloud Storage answered, or the connection is up: the usual retries.
    /// What cannot be fixed by sending again fails at once.
    func testOtherFailuresAreRetriedAsBefore() {
        var retry = UploadRetry()
        // The network looks up, but the request still failed: spent as before.
        XCTAssertEqual(retry.next(after: offline, nonRetryable: false, networkReady: true), .backoff(2))
        // A server error with the network down is Cloud Storage's, not the Mac's.
        XCTAssertEqual(retry.next(after: CocoaError(.fileReadUnknown), nonRetryable: false, networkReady: false),
                       .backoff(4))
        var other = UploadRetry()
        XCTAssertEqual(other.next(after: offline, nonRetryable: true, networkReady: false), .giveUp)
    }

    func testOnlyConnectionFailuresCount() {
        XCTAssertTrue(UploadRetry.isConnectivity(URLError(.notConnectedToInternet)))
        XCTAssertTrue(UploadRetry.isConnectivity(URLError(.networkConnectionLost)))
        XCTAssertTrue(UploadRetry.isConnectivity(URLError(.timedOut)))
        XCTAssertFalse(UploadRetry.isConnectivity(URLError(.badServerResponse)))
        XCTAssertFalse(UploadRetry.isConnectivity(URLError(.cancelled)))
        XCTAssertFalse(UploadRetry.isConnectivity(CocoaError(.fileReadUnknown)))
    }
}

/// What an upload that succeeded does with the take's Desktop copy.
final class UploadedTakeTests: XCTestCase {

    private func makeTake() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UploadedTakeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let take = dir.appendingPathComponent("Ada.m4a")
        try Data(repeating: 1, count: 4096).write(to: take)
        return take
    }

    func testTheLocalCopyIsDeletedOutright() throws {
        let take = try makeTake()
        XCTAssertTrue(UploadedTake.deleteLocalCopy(at: take))
        XCTAssertFalse(FileManager.default.fileExists(atPath: take.path))
    }

    /// Another copy of the app, or the guest, got there first: it is gone all the same.
    func testATakeAlreadyGoneCountsAsDeleted() throws {
        let take = try makeTake()
        try FileManager.default.removeItem(at: take)
        XCTAssertTrue(UploadedTake.deleteLocalCopy(at: take))
    }

    /// Deleted while this process holds the upload's lock on it, as it does.
    func testItGoesWhileItsUploadLockIsHeld() throws {
        let take = try makeTake()
        guard case .taken(let lock) = InUseLock.take(take) else { return XCTFail("could not lock the take") }
        defer { lock.release() }
        XCTAssertTrue(UploadedTake.deleteLocalCopy(at: take))
        XCTAssertFalse(FileManager.default.fileExists(atPath: take.path))
    }

    func testTheConfirmationSaysWhereTheTakeIs() {
        XCTAssertEqual(UploadedTake.confirmationMessage(success: true, keptLocally: false),
                       "Uploaded, and removed from this Mac.")
        XCTAssertEqual(UploadedTake.confirmationMessage(success: true, keptLocally: true),
                       "Saved to Desktop and uploaded.")
        XCTAssertEqual(UploadedTake.confirmationMessage(success: false, keptLocally: true),
                       "Saved to Desktop. Upload failed.")
    }
}
