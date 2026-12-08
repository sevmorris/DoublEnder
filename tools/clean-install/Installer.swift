import AppKit
import CoreServices
import Security
import SwiftUI

// A one-button installer for a Mac whose copy of the app is too old, or too
// scattered, to update itself. It is opened from its own disk image, and:
//
//   1. Finds every copy of the app on the Mac (Launch Services, Spotlight, the
//      Applications folders, and whatever copy is running), and the app's old
//      disk images in Downloads and on the Desktop.
//   2. On Install: sets the app's defaults the config names, quits the running
//      copy (politely, so a recording is stopped and saved by the app itself),
//      unpacks the new copy beside the Applications folder, checks it is a
//      signed release at the expected version, and exchanges it in one step
//      with any copy already there.
//   3. Only then moves the old copies, the old disk images and the app's
//      update state to the Trash, ejects any old disk image still mounted,
//      points the Dock at the new copy, and opens it.
//
// It never touches the app's settings beyond the keys the config names, nor
// anything on the Desktop but old disk images, so recordings, and Cloud's list
// of recordings still to upload, are kept. If the new copy cannot be put in
// place, nothing is removed.
//
// `--dry-run` from Terminal prints what it would do and touches nothing;
// `--install-now` does it without the window.
// DE_INSTALLER_TEST_ROOT points every place it writes at a scratch folder, for
// tools/clean-install/test-installer.sh.

// MARK: - Where things are

struct Places {
    var home: String
    var systemApplications: String
    var userApplications: String
    var applicationSupport: String
    /// The folders searched for old disk images.
    var diskImageFolders: [String]
    /// A CFPreferences domain: "com.apple.dock", or a plist path under test.
    var dockDomain: String
    var restartsDock: Bool
    /// nil writes the defaults into the app's own domain.
    var defaultsDomain: String?
    /// nil is the real Trash.
    var trashFolder: String?
    var opensApp: Bool
    var logFile: String

    static func current() -> Places {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let root = ProcessInfo.processInfo.environment["DE_INSTALLER_TEST_ROOT"], root.hasPrefix("/") {
            return Places(home: home,
                          systemApplications: root + "/Applications",
                          userApplications: root + "/UserApplications",
                          applicationSupport: root + "/Application Support",
                          diskImageFolders: [root + "/Downloads"],
                          dockDomain: root + "/dock.plist",
                          restartsDock: false,
                          defaultsDomain: root + "/defaults.plist",
                          trashFolder: root + "/Trash",
                          opensApp: false,
                          logFile: root + "/installer.log")
        }
        return Places(home: home,
                      systemApplications: "/Applications",
                      userApplications: home + "/Applications",
                      applicationSupport: home + "/Library/Application Support",
                      diskImageFolders: [home + "/Downloads", home + "/Desktop"],
                      dockDomain: "com.apple.dock",
                      restartsDock: true,
                      defaultsDomain: nil,
                      trashFolder: nil,
                      opensApp: true,
                      logFile: home + "/Library/Logs/DoublEnder Installer.log")
    }

    /// Folders macOS asks the user about before an app may read them. Nothing
    /// in them is touched until Install is clicked.
    var protectedFolders: [String] {
        ["Desktop", "Documents", "Downloads"].map { home + "/" + $0 }
    }

    func isProtected(_ path: String) -> Bool {
        protectedFolders.contains { InstallPlan.isInside(path, $0) } || path.hasPrefix("/Volumes/")
    }
}

// MARK: - What is found

struct FoundCopy: Identifiable, Equatable {
    var path: String
    var version: String?
    var disposition: InstallPlan.Disposition
    var id: String { path }
}

struct Survey {
    var copies: [FoundCopy]
    var diskImages: [String]
    var running: [NSRunningApplication]
    var destination: String
    var ownVolume: String?
    var ownImageFile: String?

    /// Copies the install removes or replaces, for the list on screen: the
    /// one in Applications first, then the rest, then disk images to eject.
    var removable: [FoundCopy] {
        let rank: (FoundCopy) -> Int? = {
            switch $0.disposition {
            case .replace: return 0
            case .trash: return 1
            case .eject: return 2
            case .skip: return nil
            }
        }
        return copies.compactMap { copy in rank(copy).map { (copy, $0) } }
            .enumerated()
            .sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }
            .map { $0.element.0 }
    }
}

final class Engine: @unchecked Sendable {
    let config: InstallerConfig
    let places: Places
    let ownBundle: URL
    let teamID: String

    init(config: InstallerConfig, places: Places, ownBundle: URL, teamID: String) {
        self.config = config
        self.places = places
        self.ownBundle = ownBundle
        self.teamID = teamID
    }

    var payloadURL: URL { ownBundle.appendingPathComponent("Contents/Resources/\(config.payload)") }

    var destinationFolder: String {
        let fm = FileManager.default
        return InstallPlan.destinationFolder(systemApplications: places.systemApplications,
                                             userApplications: places.userApplications,
                                             systemWritable: fm.isWritableFile(atPath: places.systemApplications))
    }

    // MARK: Survey

    func survey() -> Survey {
        let destination = destinationFolder + "/\(config.appName).app"
        let images = mountedImages()
        let (ownVolume, ownImageFile) = ownDiskImage(images: images)
        let startupLinks = self.startupLinks()
        let context = InstallPlan.Context(ownBundle: ownBundle.path, ownVolume: ownVolume, destination: destination)

        let running = config.allBundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        var paths: [String] = []
        for app in running {
            if let url = app.bundleURL { paths.append(originalPath(of: url.path)) }
        }
        for id in config.allBundleIDs {
            paths += NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).map { originalPath(of: $0.path) }
            paths += spotlight("kMDItemCFBundleIdentifier == '\(id)'")
        }
        for folder in [places.systemApplications, places.userApplications] {
            for name in config.allBundleNames {
                let path = folder + "/" + name
                if FileManager.default.fileExists(atPath: path) { paths.append(path) }
            }
        }

        let supportFolders = config.allBundleIDs.map { places.applicationSupport + "/" + $0 }
        var copies: [FoundCopy] = []
        for path in InstallPlan.unique(paths.map { InstallPlan.onStartupDisk($0, startupLinks: startupLinks) }) {
            // The version an update kept for going back, in the update state's
            // folder, which goes to the Trash whole.
            if supportFolders.contains(where: { InstallPlan.isInside(path, $0) }) { continue }
            // Stale entries in Launch Services are left out where looking costs
            // nothing; in a protected folder the look waits for Install.
            if !places.isProtected(path) && !FileManager.default.fileExists(atPath: path) { continue }
            let (volume, readOnly) = volumeFacts(of: path)
            let isImage = volume.flatMap { images[$0] }.map(InstallPlan.isAppDiskImageFile) ?? false
            let disposition = InstallPlan.disposition(of: path, volume: volume, volumeReadOnly: readOnly,
                                                      volumeIsDiskImage: isImage, context: context)
            copies.append(FoundCopy(path: path, version: version(of: path), disposition: disposition))
        }

        var oldImages: [String] = []
        if !config.diskImageWords.isEmpty {
            for folder in places.diskImageFolders {
                let query = "kMDItemFSName == '*\(config.diskImageWords[0])*'cd && kMDItemFSName == '*.dmg'c"
                oldImages += spotlight(query, onlyIn: folder).filter { path in
                    let name = (path as NSString).lastPathComponent
                    return InstallPlan.isInside(path, folder)
                        && (path as NSString).deletingLastPathComponent == InstallPlan.normalized(folder)
                        && InstallPlan.isOldDiskImage(name: name, words: config.diskImageWords,
                                                      excluded: config.diskImageExcludedWords)
                        && InstallPlan.normalized(path) != ownImageFile.map(InstallPlan.normalized)
                }
            }
        }
        return Survey(copies: copies, diskImages: InstallPlan.unique(oldImages), running: running,
                      destination: destination, ownVolume: ownVolume, ownImageFile: ownImageFile)
    }

    /// The disk image the installer runs from, and its file.
    func ownDiskImage(images: [String: String]) -> (volume: String?, imageFile: String?) {
        guard let volume = InstallPlan.volumeMountPoint(of: originalPath(of: ownBundle.path)) else { return (nil, nil) }
        return (volume, images[volume])
    }

    /// The names in /Volumes that link to the startup disk ("Macintosh HD").
    func startupLinks() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        return Set(names.filter {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: "/Volumes/" + $0)) == "/"
        })
    }

    /// The downloaded original of a copy Gatekeeper runs from a read-only
    /// place of its own (App Translocation), or the path as given.
    func originalPath(of path: String) -> String {
        guard path.contains("/AppTranslocation/") else { return path }
        typealias Function = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return path }
        let function = unsafeBitCast(symbol, to: Function.self)
        guard let url = function(URL(fileURLWithPath: path) as CFURL, nil)?.takeRetainedValue() as URL? else {
            return path
        }
        return url.path
    }

    /// The mount point and whether it is read-only, without touching the copy
    /// itself: anything outside /Volumes is on the startup disk.
    func volumeFacts(of path: String) -> (String?, Bool) {
        guard let volume = InstallPlan.volumeMountPoint(of: path) else { return ("/", false) }
        let readOnly = (try? URL(fileURLWithPath: volume).resourceValues(forKeys: [.volumeIsReadOnlyKey]))?
            .volumeIsReadOnly ?? false
        return (volume, readOnly)
    }

    /// The copy's version, from Spotlight, or from its Info.plist where reading
    /// it asks nobody.
    func version(of path: String) -> String? {
        if let item = MDItemCreate(nil, path as CFString),
           let value = MDItemCopyAttribute(item, kMDItemVersion) as? String, !value.isEmpty {
            return value
        }
        guard !places.isProtected(path) || path.contains("/AppTranslocation/") else { return nil }
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String)
    }

    func spotlight(_ query: String, onlyIn folder: String? = nil) -> [String] {
        var arguments = [String]()
        if let folder { arguments += ["-onlyin", folder] }
        arguments.append(query)
        guard let output = run("/usr/bin/mdfind", arguments, timeout: 20).output else { return [] }
        return output.split(separator: "\n").map(String.init).filter { $0.hasPrefix("/") }
    }

    /// Mounted disk images: mount point → image file, from `hdiutil info`.
    func mountedImages() -> [String: String] {
        guard let data = run("/usr/bin/hdiutil", ["info", "-plist"], timeout: 20).data,
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = root["images"] as? [[String: Any]] else { return [:] }
        var mounted: [String: String] = [:]
        for image in images {
            guard let path = image["image-path"] as? String,
                  let entities = image["system-entities"] as? [[String: Any]] else { continue }
            for entity in entities {
                if let mount = entity["mount-point"] as? String { mounted[InstallPlan.normalized(mount)] = path }
            }
        }
        return mounted
    }

    // MARK: Installing

    enum Failure: LocalizedError {
        case payloadMissing
        case unpack(String)
        case notVerified(String)
        case place(String)

        var errorDescription: String? {
            switch self {
            case .payloadMissing: return "The installer is missing the app it installs."
            case .unpack(let why): return "The new copy couldn't be unpacked (\(why))."
            case .notVerified(let why): return "The new copy didn't check out (\(why))."
            case .place(let why): return "The new copy couldn't be put in the Applications folder (\(why))."
            }
        }
    }

    struct Outcome {
        var installedAt: String
        var removed: [String] = []
        var ejected: [String] = []
        var notRemoved: [String] = []
        var dockChanged = false
    }

    enum Result {
        case stillOpen
        case failed(String)
        case done(Outcome)
    }

    /// Everything Install does, in order. Nothing old is removed until the new
    /// copy is in place.
    func install(_ survey: Survey, progress: (String) -> Void) -> Result {
        let display = Words.version(config.version)
        note("Install \(config.appName) \(config.version) from \(ownBundle.path)")
        writeDefaults()
        // The running copies again, now: one may have opened since the look.
        let running = config.allBundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        guard quitRunning(running) else { return .stillOpen }
        progress("Installing \(config.appName) \(display)…")
        let placed: (staging: URL, replaced: URL?)
        do {
            placed = try placeNewCopy(at: survey.destination)
        } catch {
            note("Failed: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
        progress("Cleaning up old copies…")
        var outcome = Outcome(installedAt: survey.destination)
        cleanUp(survey, replaced: placed.replaced, staging: placed.staging, into: &outcome)
        // Again, in case the old copy wrote its own on the way out.
        writeDefaults()
        outcome.dockChanged = updateDock(oldPaths: survey.copies.map(\.path), installedAt: survey.destination)
        open(survey.destination)
        note("Done")
        return .done(outcome)
    }

    /// Asks every running copy to quit and waits for them. False when one is
    /// still open: it may be recording, and is never forced.
    func quitRunning(_ apps: [NSRunningApplication], timeout: TimeInterval = 30) -> Bool {
        // The process itself, not isTerminated, which only changes while the
        // main run loop turns, and this waits off it, or (--install-now)
        // instead of it.
        let alive: (NSRunningApplication) -> Bool = { app in
            kill(app.processIdentifier, 0) == 0 || errno == EPERM
        }
        let live = apps.filter(alive)
        guard !live.isEmpty else { return true }
        for app in live {
            note("Asking \(app.localizedName ?? "the app") (pid \(app.processIdentifier)) to quit")
            app.terminate()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !live.contains(where: alive) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let open = live.filter(alive)
        note("Still open after \(Int(timeout)) s: \(open.map { "pid \($0.processIdentifier)" }.joined(separator: ", "))")
        return open.isEmpty
    }

    func writeDefaults() {
        guard !config.defaults.isEmpty else { return }
        let domain = (places.defaultsDomain ?? config.bundleID) as CFString
        for (key, value) in config.defaults.sorted(by: { $0.key < $1.key }) {
            CFPreferencesSetAppValue(key as CFString, value as CFString, domain)
        }
        CFPreferencesAppSynchronize(domain)
        note("Set \(config.defaults.keys.sorted().joined(separator: ", ")) in \(domain)")
    }

    /// Unpacks, checks and places the new copy. Throws before anything old is
    /// touched; after it returns, the old copy that was at the destination is
    /// at `replaced`, beside nothing, waiting for the Trash.
    func placeNewCopy(at destination: String) throws -> (staging: URL, replaced: URL?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: payloadURL.path) else { throw Failure.payloadMissing }
        let folder = URL(fileURLWithPath: (destination as NSString).deletingLastPathComponent, isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Failure.place(error.localizedDescription)
        }
        let staging: URL
        do {
            staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        } catch {
            throw Failure.place(error.localizedDescription)
        }
        let result = run("/usr/bin/ditto", ["-x", "-k", "--noqtn", payloadURL.path, staging.path], timeout: 300)
        guard result.status == 0 else {
            try? fm.removeItem(at: staging)
            throw Failure.unpack(result.error ?? "ditto exit \(result.status)")
        }
        let staged = staging.appendingPathComponent("\(config.appName).app")
        _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged.path], timeout: 60)
        do {
            try verify(staged)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        note("Unpacked and checked \(config.appName) \(config.version)")

        if fm.fileExists(atPath: destination) {
            guard renamex_np(staged.path, destination, UInt32(RENAME_SWAP)) == 0 else {
                let why = String(cString: strerror(errno))
                try? fm.removeItem(at: staging)
                throw Failure.place(why)
            }
            note("Exchanged the new copy with the one at \(destination)")
            return (staging, staged)
        }
        guard rename(staged.path, destination) == 0 else {
            let why = String(cString: strerror(errno))
            try? fm.removeItem(at: staging)
            throw Failure.place(why)
        }
        note("Put the new copy at \(destination)")
        return (staging, nil)
    }

    /// A Developer ID release of this app from this team, at this version.
    func verify(_ app: URL) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else {
            throw Failure.notVerified("no Info.plist")
        }
        guard info["CFBundleIdentifier"] as? String == config.bundleID else {
            throw Failure.notVerified("bundle identifier \(info["CFBundleIdentifier"] ?? "none")")
        }
        guard info["CFBundleShortVersionString"] as? String == config.version else {
            throw Failure.notVerified("version \(info["CFBundleShortVersionString"] ?? "none")")
        }
        let requirement = """
            identifier "\(config.bundleID)" and anchor apple generic \
            and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
            and certificate leaf[subject.OU] = "\(teamID)"
            """
        var code: SecStaticCode?
        var parsed: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess, let parsed
        else { throw Failure.notVerified("signature unreadable") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(code, flags, parsed)
        guard status == errSecSuccess else { throw Failure.notVerified("signature check \(status)") }
    }

    /// Everything after the new copy is in place. Nothing here can undo it.
    func cleanUp(_ survey: Survey, replaced: URL?, staging: URL, into outcome: inout Outcome) {
        let fm = FileManager.default
        if let replaced {
            if trash(replaced.path) {
                outcome.removed.append(survey.destination)
            } else {
                // The old copy is out of the way already; delete what the
                // Trash would not take rather than leave it in a temporary
                // folder.
                try? fm.removeItem(at: replaced)
            }
        }
        try? fm.removeItem(at: staging)

        var volumes: [String] = []
        for copy in survey.copies {
            switch copy.disposition {
            case .trash:
                guard fm.fileExists(atPath: copy.path) else {
                    note("Already gone: \(copy.path)")
                    continue
                }
                if trash(copy.path) {
                    outcome.removed.append(copy.path)
                } else {
                    outcome.notRemoved.append(copy.path)
                }
            case .eject(let volume):
                if !volumes.contains(volume) { volumes.append(volume) }
            case .replace, .skip:
                continue
            }
        }
        for volume in volumes {
            let result = run("/usr/bin/hdiutil", ["detach", volume, "-quiet"], timeout: 60)
            if result.status == 0 {
                note("Ejected \(volume)")
                outcome.ejected.append(volume)
            } else {
                note("Couldn't eject \(volume): \(result.error ?? "exit \(result.status)")")
                outcome.notRemoved.append(volume)
            }
        }
        for image in survey.diskImages where fm.fileExists(atPath: image) {
            if trash(image) {
                outcome.removed.append(image)
            } else {
                outcome.notRemoved.append(image)
            }
        }
        // The update state: a version an old copy rolled back from, failures,
        // a probation, and the previous version kept for going back.
        for id in config.allBundleIDs {
            let support = places.applicationSupport + "/" + id
            if fm.fileExists(atPath: support) {
                if trash(support) { note("Cleared the update state in \(support)") }
            }
        }
        LSRegisterURL(URL(fileURLWithPath: outcome.installedAt) as CFURL, true)
    }

    func trash(_ path: String) -> Bool {
        let fm = FileManager.default
        if let folder = places.trashFolder {
            try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            var target = folder + "/" + (path as NSString).lastPathComponent
            var n = 2
            while fm.fileExists(atPath: target) {
                target = folder + "/\(n) " + (path as NSString).lastPathComponent
                n += 1
            }
            do {
                try fm.moveItem(atPath: path, toPath: target)
                note("Moved to the test Trash: \(path)")
                return true
            } catch {
                note("Couldn't move \(path) to the test Trash: \(error.localizedDescription)")
                return false
            }
        }
        do {
            try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            note("Moved to the Trash: \(path)")
            return true
        } catch {
            note("Couldn't move \(path) to the Trash: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: The Dock

    /// The Dock as it would be, and whether that differs.
    func dockPlan(oldPaths: [String], installedAt: String) -> InstallPlan.DockResult {
        let domain = places.dockDomain as CFString
        CFPreferencesAppSynchronize(domain)
        let persistent = CFPreferencesCopyAppValue("persistent-apps" as CFString, domain) as? [[String: Any]] ?? []
        let recent = CFPreferencesCopyAppValue("recent-apps" as CFString, domain) as? [[String: Any]] ?? []
        let tile = InstallPlan.dockTile(app: installedAt, label: config.appName, bundleID: config.bundleID)
        return InstallPlan.rewriteDock(persistent: persistent, recent: recent,
                                       bundleIDs: Set(config.allBundleIDs),
                                       bundleNames: Set(config.allBundleNames),
                                       oldPaths: Set(oldPaths.map(InstallPlan.normalized)),
                                       newTile: tile, addIfMissing: true)
    }

    func updateDock(oldPaths: [String], installedAt: String) -> Bool {
        let plan = dockPlan(oldPaths: oldPaths, installedAt: installedAt)
        guard plan.changed else {
            note("The Dock already opens the new copy")
            return false
        }
        let domain = places.dockDomain as CFString
        CFPreferencesSetAppValue("persistent-apps" as CFString, plan.persistent as CFArray, domain)
        CFPreferencesSetAppValue("recent-apps" as CFString, plan.recent as CFArray, domain)
        CFPreferencesAppSynchronize(domain)
        note("Pointed the Dock at \(installedAt)")
        if places.restartsDock {
            _ = run("/usr/bin/killall", ["Dock"], timeout: 10)
        }
        return true
    }

    // MARK: Opening it

    func open(_ path: String) {
        guard places.opensApp else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration) { _, error in
            if let error { self.note("Couldn't open \(path): \(error.localizedDescription)") }
        }
        note("Opened \(path)")
    }

    /// Ejects the installer's own disk image once this process has gone.
    func ejectOwnImageAfterExit(_ volume: String) {
        let script = """
            pid="$1"; volume="$2"
            i=0
            while kill -0 "$pid" 2>/dev/null; do
                i=$((i + 1))
                [ "$i" -gt 150 ] && exit 1
                sleep 0.2
            done
            /usr/bin/hdiutil detach "$volume" -quiet
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", String(ProcessInfo.processInfo.processIdentifier), volume]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    // MARK: Plumbing

    struct RunResult {
        var status: Int32
        var data: Data?
        var error: String?
        var output: String? { data.flatMap { String(data: $0, encoding: .utf8) } }
    }

    func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> RunResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            return RunResult(status: -1, data: nil, error: error.localizedDescription)
        }
        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outData = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            group.wait()
        }
        process.waitUntilExit()
        let message = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return RunResult(status: process.terminationStatus, data: outData,
                         error: (message?.isEmpty ?? true) ? nil : message)
    }

    func note(_ line: String) {
        let stamped = "\(ISO8601DateFormatter().string(from: Date()))  \(line)"
        let url = URL(fileURLWithPath: places.logFile)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data((stamped + "\n").utf8))
            try? handle.close()
        } else {
            try? Data((stamped + "\n").utf8).write(to: url)
        }
    }
}

// MARK: - Words

enum Words {
    /// "2.11.8cr" → "2.11.8".
    static func version(_ version: String) -> String {
        String(version.prefix { $0.isNumber || $0 == "." })
    }

    static func copyLine(_ copy: FoundCopy, appName: String, home: String) -> String {
        let name = ((copy.path as NSString).lastPathComponent as NSString).deletingPathExtension
        let version = copy.version.map { " " + Words.version($0) } ?? ""
        return "\(name)\(version), \(InstallPlan.placeDescription(of: copy.path, home: home, disposition: copy.disposition))"
    }

    static func imageLine(_ path: String, home: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let place = folder == home + "/Downloads" ? "Downloads" : folder == home + "/Desktop" ? "Desktop"
            : (folder as NSString).lastPathComponent
        return "\((path as NSString).lastPathComponent), in \(place)"
    }

    static func placeName(_ path: String, home: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return folder == home + "/Applications" ? "your Applications folder" : "the Applications folder"
    }
}

// MARK: - The window

@MainActor
final class Model: ObservableObject {
    enum Phase {
        case looking
        case tooOld(String)
        case alreadyNewer(String)
        case ready
        case working(String)
        case stillOpen
        case done(Engine.Outcome)
        case failed(String)
    }

    @Published var phase: Phase = .looking
    @Published var survey: Survey?
    let engine: Engine
    let icon: NSImage

    init(engine: Engine, icon: NSImage) {
        self.engine = engine
        self.icon = icon
    }

    var config: InstallerConfig { engine.config }
    var displayVersion: String { Words.version(config.version) }
    var isWorking: Bool { if case .working = phase { return true } else { return false } }

    func start() {
        let running = ProcessInfo.processInfo.operatingSystemVersion
        guard InstallPlan.meetsMinimum(running: running, minimum: config.minimumSystemVersion) else {
            let have = "\(running.majorVersion).\(running.minorVersion)"
            phase = .tooOld("This Mac has macOS \(have). \(config.appName) \(displayVersion) needs macOS "
                            + "\(config.minimumSystemVersion) or later, so it can't be installed here.")
            return
        }
        let engine = self.engine
        DispatchQueue.global(qos: .userInitiated).async {
            let survey = engine.survey()
            let installed = survey.copies.first { $0.disposition == .replace }?.version
            DispatchQueue.main.async {
                self.survey = survey
                if let installed, InstallPlan.isNewer(installed, than: engine.config.version) {
                    self.phase = .alreadyNewer("\(engine.config.appName) \(Words.version(installed)) is already in "
                        + "the Applications folder, which is newer than this installer's "
                        + "\(self.displayVersion). There's nothing to do.")
                } else {
                    self.phase = .ready
                }
            }
        }
    }

    func install() {
        guard let survey else { return }
        let engine = self.engine
        phase = .working(survey.running.isEmpty ? "Installing \(config.appName) \(displayVersion)…"
                                                : "Closing \(config.appName)…")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = engine.install(survey) { message in
                DispatchQueue.main.async { self.phase = .working(message) }
            }
            DispatchQueue.main.async {
                switch result {
                case .stillOpen: self.phase = .stillOpen
                case .failed(let message): self.phase = .failed(message)
                case .done(let outcome): self.phase = .done(outcome)
                }
            }
        }
    }

    func finish() {
        if let volume = survey?.ownVolume, engine.places.trashFolder == nil {
            engine.ejectOwnImageAfterExit(volume)
        }
        NSApp.terminate(nil)
    }
}

struct InstallerView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                Image(nsImage: model.icon)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            content
            HStack {
                Spacer()
                buttons
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        switch model.phase {
        case .done: return "\(model.config.appName) is installed"
        case .failed: return "\(model.config.appName) wasn't installed"
        case .tooOld: return "This Mac is too old for \(model.config.appName)"
        case .alreadyNewer: return "\(model.config.appName) is up to date"
        default: return "Install \(model.config.appName) \(model.displayVersion)"
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .looking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Looking for older copies…").foregroundStyle(.secondary)
            }
        case .tooOld(let message), .alreadyNewer(let message):
            Text(message).fixedSize(horizontal: false, vertical: true)
        case .ready:
            readyText
        case .working(let message):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(message)
            }
        case .stillOpen:
            Text("\(model.config.appName) is still open. If it's recording, stop the recording and quit "
                 + "\(model.config.appName), then click Try Again.")
                .fixedSize(horizontal: false, vertical: true)
        case .done(let outcome):
            doneText(outcome)
        case .failed(let message):
            Text("\(message)\n\nNothing was removed: your old copy is still there and works as before.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var readyText: some View {
        let name = model.config.appName
        let survey = model.survey
        let copies = survey?.removable ?? []
        let images = survey?.diskImages ?? []
        let home = model.engine.places.home
        VStack(alignment: .leading, spacing: 10) {
            if copies.isEmpty && images.isEmpty {
                Text("This puts \(name) in \(Words.placeName(survey?.destination ?? "", home: home)) and in your Dock.")
            } else {
                Text("This puts the new \(name) in \(Words.placeName(survey?.destination ?? "", home: home)) and in your Dock, "
                     + "and moves these old ones to the Trash:")
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(copies) { copy in
                        Text("•  " + Words.copyLine(copy, appName: name, home: home))
                    }
                    ForEach(images, id: \.self) { image in
                        Text("•  " + Words.imageLine(image, home: home))
                    }
                }
                .padding(.leading, 6)
            }
            if !(survey?.running.isEmpty ?? true) {
                Text("\(name) will close first.").foregroundStyle(.secondary)
            }
            Text("Your recordings and settings are kept.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func doneText(_ outcome: Engine.Outcome) -> some View {
        let name = model.config.appName
        let home = model.engine.places.home
        VStack(alignment: .leading, spacing: 10) {
            Text("It's in \(Words.placeName(outcome.installedAt, home: home)) and in your Dock"
                 + (model.engine.places.opensApp ? ", and it's opening now." : "."))
                .fixedSize(horizontal: false, vertical: true)
            if !outcome.notRemoved.isEmpty {
                Text("These couldn't be moved to the Trash. You can drag them there yourself:")
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(outcome.notRemoved, id: \.self) { path in
                        Text("•  " + path.replacingOccurrences(of: home, with: "~"))
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                    }
                }
                .padding(.leading, 6)
            }
            Text("From now on \(name) keeps itself up to date.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch model.phase {
        case .looking, .working:
            Button("Install") {}.disabled(true)
        case .ready:
            Button("Cancel") { NSApp.terminate(nil) }
                .keyboardShortcut(.cancelAction)
            Button("Install") { model.install() }
                .keyboardShortcut(.defaultAction)
        case .stillOpen:
            Button("Cancel") { NSApp.terminate(nil) }
                .keyboardShortcut(.cancelAction)
            Button("Try Again") { model.install() }
                .keyboardShortcut(.defaultAction)
        case .done:
            Button("Done") { model.finish() }
                .keyboardShortcut(.defaultAction)
        case .tooOld, .alreadyNewer, .failed:
            Button("Close") { NSApp.terminate(nil) }
                .keyboardShortcut(.defaultAction)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow?
    var model: Model?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let engine = makeEngine() else {
            let alert = NSAlert()
            alert.messageText = "This installer is damaged."
            alert.informativeText = "Ask for a new copy."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        NSApp.mainMenu = makeMenu(appName: "Install \(engine.config.appName)")
        let model = Model(engine: engine, icon: NSApp.applicationIconImage)
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 260),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Install \(engine.config.appName)"
        let host = NSHostingController(rootView: InstallerView(model: model))
        // The window follows the content's height as the words change.
        if #available(macOS 13.0, *) {
            host.sizingOptions = [.preferredContentSize]
        }
        window.contentViewController = host
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        model.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        (model?.isWorking ?? false) ? .terminateCancel : .terminateNow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        !(model?.isWorking ?? false)
    }
}

func makeMenu(appName: String) -> NSMenu {
    let menu = NSMenu()
    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    menu.addItem(appItem)
    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = editMenu
    menu.addItem(editItem)
    return menu
}

func makeEngine() -> Engine? {
    guard let info = Bundle.main.infoDictionary, let config = InstallerConfig(info: info),
          let team = info["DEInstallerTeamID"] as? String, !team.isEmpty else { return nil }
    return Engine(config: config, places: .current(), ownBundle: Bundle.main.bundleURL, teamID: team)
}

/// `--dry-run`: what Install would do, on stdout, touching nothing.
func dryRun() -> Int32 {
    guard let engine = makeEngine() else {
        print("No installer config in Info.plist")
        return 2
    }
    let config = engine.config
    let running = ProcessInfo.processInfo.operatingSystemVersion
    print("Installs \(config.appName) \(config.version) (\(config.bundleID)), needs macOS \(config.minimumSystemVersion)")
    if !InstallPlan.meetsMinimum(running: running, minimum: config.minimumSystemVersion) {
        print("This Mac is too old: macOS \(running.majorVersion).\(running.minorVersion)")
    }
    let survey = engine.survey()
    print("Destination: \(survey.destination)")
    print("Own disk image: \(survey.ownVolume ?? "none") (\(survey.ownImageFile ?? "no file"))")
    print("Running: \(survey.running.map { "\($0.localizedName ?? "?") pid \($0.processIdentifier)" })")
    print("Copies:")
    for copy in survey.copies {
        print("  \(copy.disposition)  \(copy.path)  \(copy.version ?? "?")")
    }
    print("Old disk images to the Trash: \(survey.diskImages)")
    print("Defaults to set: \(config.defaults)")
    let dock = engine.dockPlan(oldPaths: survey.copies.map(\.path), installedAt: survey.destination)
    print("Dock changes: \(dock.changed)")
    if dock.changed {
        print("  persistent-apps would be: \(dock.persistent.compactMap { InstallPlan.tilePath($0) })")
    }
    return 0
}

/// `--install-now`: Install, without the window, for test-installer.sh. The
/// survey is printed first, then what was done.
func installNow() -> Int32 {
    guard dryRun() == 0, let engine = makeEngine() else { return 2 }
    let running = ProcessInfo.processInfo.operatingSystemVersion
    guard InstallPlan.meetsMinimum(running: running, minimum: engine.config.minimumSystemVersion) else { return 4 }
    let survey = engine.survey()
    switch engine.install(survey, progress: { print("… \($0)") }) {
    case .stillOpen:
        print("Still open: nothing installed")
        return 3
    case .failed(let message):
        print("Failed: \(message)")
        return 1
    case .done(let outcome):
        print("Installed at \(outcome.installedAt)")
        print("Removed: \(outcome.removed)")
        print("Ejected: \(outcome.ejected)")
        print("Not removed: \(outcome.notRemoved)")
        print("Dock changed: \(outcome.dockChanged)")
        return 0
    }
}

@main
enum InstallerApp {
    static func main() {
        if CommandLine.arguments.contains("--dry-run") {
            exit(dryRun())
        }
        if CommandLine.arguments.contains("--install-now") {
            exit(installNow())
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
