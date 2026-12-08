import Foundation

// The clean installer's decisions, with nothing here touching the disk, the
// Dock or another process, so Tests.swift can check each rule on its own.
// Installer.swift does what these say.

/// What the installer was built to install, from the keys
/// make-clean-installer.sh writes into its Info.plist.
struct InstallerConfig: Equatable {
    /// "DoublEnder Cloud": the bundle is "<appName>.app".
    var appName: String
    var bundleID: String
    var version: String
    var minimumSystemVersion: String
    /// The zipped app inside the installer's Resources.
    var payload: String
    /// Earlier names of the same app, removed with it ("DoublEnder Client").
    var legacyBundleIDs: [String]
    var legacyAppNames: [String]
    /// Set in the app's domain before the old copy quits and after the new one
    /// is in place. Cloud's installer sets cloudSessionMode to host: a copy left
    /// in Guest mode never installs an update by itself.
    var defaults: [String: String]
    /// An old disk image's name holds every one of these words (any case), and
    /// none of `diskImageExcludedWords`.
    var diskImageWords: [String]
    var diskImageExcludedWords: [String]

    var allBundleIDs: [String] { [bundleID] + legacyBundleIDs }
    var allBundleNames: [String] { ([appName] + legacyAppNames).map { "\($0).app" } }

    init(appName: String, bundleID: String, version: String, minimumSystemVersion: String, payload: String,
         legacyBundleIDs: [String] = [], legacyAppNames: [String] = [], defaults: [String: String] = [:],
         diskImageWords: [String] = [], diskImageExcludedWords: [String] = []) {
        self.appName = appName
        self.bundleID = bundleID
        self.version = version
        self.minimumSystemVersion = minimumSystemVersion
        self.payload = payload
        self.legacyBundleIDs = legacyBundleIDs
        self.legacyAppNames = legacyAppNames
        self.defaults = defaults
        self.diskImageWords = diskImageWords
        self.diskImageExcludedWords = diskImageExcludedWords
    }

    init?(info: [String: Any]) {
        guard let appName = info["DEInstallerAppName"] as? String, !appName.isEmpty,
              let bundleID = info["DEInstallerBundleID"] as? String, !bundleID.isEmpty,
              let version = info["DEInstallerVersion"] as? String, !version.isEmpty,
              let minimum = info["DEInstallerMinimumSystemVersion"] as? String, !minimum.isEmpty,
              let payload = info["DEInstallerPayload"] as? String, !payload.isEmpty else { return nil }
        self.init(appName: appName, bundleID: bundleID, version: version, minimumSystemVersion: minimum,
                  payload: payload,
                  legacyBundleIDs: info["DEInstallerLegacyBundleIDs"] as? [String] ?? [],
                  legacyAppNames: info["DEInstallerLegacyAppNames"] as? [String] ?? [],
                  defaults: info["DEInstallerDefaults"] as? [String: String] ?? [:],
                  diskImageWords: info["DEInstallerDiskImageWords"] as? [String] ?? [],
                  diskImageExcludedWords: info["DEInstallerDiskImageExcludedWords"] as? [String] ?? [])
    }
}

enum InstallPlan {

    // MARK: - macOS

    /// "15.0" → (15, 0, 0). nil for anything that is not dotted numbers.
    static func systemVersion(_ string: String) -> OperatingSystemVersion? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        let numbers = parts.map { $0! } + [0, 0]
        return OperatingSystemVersion(majorVersion: numbers[0], minorVersion: numbers[1], patchVersion: numbers[2])
    }

    /// True when `running` is at least `minimum`. A minimum that can't be read
    /// passes: the app's own LSMinimumSystemVersion still stands behind it.
    static func meetsMinimum(running: OperatingSystemVersion, minimum: String) -> Bool {
        guard let minimum = systemVersion(minimum) else { return true }
        let a = [running.majorVersion, running.minorVersion, running.patchVersion]
        let b = [minimum.majorVersion, minimum.minorVersion, minimum.patchVersion]
        return !a.lexicographicallyPrecedes(b)
    }

    // MARK: - Versions

    /// True when `a` is a later release than `b`, by their numbers alone:
    /// "2.12.0cr" is newer than "2.11.8cr", and "2.11.8lr" is not newer
    /// than "2.11.8cr".
    static func isNewer(_ a: String, than b: String) -> Bool {
        let number: (String) -> String = { String($0.prefix { $0.isNumber || $0 == "." }) }
        let (x, y) = (number(a), number(b))
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x.compare(y, options: .numeric) == .orderedDescending
    }

    // MARK: - Old copies

    /// Where a found copy is, as the installer sees it.
    struct Context: Equatable {
        /// The installer's own bundle, wherever macOS runs it from.
        var ownBundle: String
        /// The disk image the installer was opened from, when it was.
        var ownVolume: String?
        /// Where the new copy goes: "/Applications/DoublEnder Cloud.app".
        var destination: String
    }

    enum Disposition: Equatable {
        /// The copy at the destination: the new one is exchanged with it in
        /// one step, and the old one goes to the Trash.
        case replace
        /// To the Trash.
        case trash
        /// On a mounted disk image: ejected once the copy on it has quit.
        case eject(volume: String)
        /// Left alone, and why.
        case skip(Skip)
    }

    enum Skip: String, Equatable {
        /// Gatekeeper's read-only copy of a download; the original is what counts.
        case translocated
        /// Inside the installer, or on the disk image it was opened from.
        case installer
        case inTrash
        /// An Xcode build, on a developer's Mac.
        case buildOutput
        /// A read-only place that is not a disk image.
        case readOnly
    }

    /// What happens to a copy at `path`, on `volume` (its mount point).
    /// `volumeIsDiskImage` is true only for a volume mounted from a `.dmg`
    /// file: a read-only disk of any other kind (a locked drive, a Time
    /// Machine backup, whose sparse bundle is a disk image too) is never
    /// ejected.
    static func disposition(of path: String, volume: String?, volumeReadOnly: Bool,
                            volumeIsDiskImage: Bool = false, context: Context) -> Disposition {
        let path = normalized(path)
        if isInside(path, normalized(context.ownBundle)) { return .skip(.installer) }
        if let own = context.ownVolume, let volume, normalized(own) == normalized(volume) {
            return .skip(.installer)
        }
        if path.contains("/AppTranslocation/") { return .skip(.translocated) }
        let components = path.split(separator: "/")
        if components.contains(".Trash") || components.contains(".Trashes") { return .skip(.inTrash) }
        if path.contains("/DerivedData/") || path.contains("/Build/Products/") { return .skip(.buildOutput) }
        if path == normalized(context.destination) { return .replace }
        if volumeReadOnly {
            if volumeIsDiskImage, let volume, normalized(volume).hasPrefix("/Volumes/") {
                return .eject(volume: normalized(volume))
            }
            return .skip(.readOnly)
        }
        return .trash
    }

    /// "/a/b/" and "/a/./b" → "/a/b". Not resolving links, which would touch
    /// the file: one in Downloads would ask for access before anyone clicked.
    static func normalized(_ path: String) -> String {
        var standardized = (path as NSString).standardizingPath
        while standardized.count > 1 && standardized.hasSuffix("/") { standardized.removeLast() }
        return standardized
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    /// The found paths once each, in the order first found.
    static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.map(normalized).filter { seen.insert($0).inserted }
    }

    /// True for a mounted image's file that an app's own disk image could be:
    /// a `.dmg`, not a sparse bundle or sparse image (Time Machine's).
    static func isAppDiskImageFile(_ path: String) -> Bool {
        path.lowercased().hasSuffix(".dmg")
    }

    /// The mount point of a path under /Volumes ("/Volumes/X"), or nil.
    static func volumeMountPoint(of path: String) -> String? {
        let parts = normalized(path).split(separator: "/", maxSplits: 2)
        guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
        return "/\(parts[0])/\(parts[1])"
    }

    /// The path on the startup disk when it is written through a link to it
    /// in /Volumes ("/Volumes/Macintosh HD/Applications/X.app" →
    /// "/Applications/X.app"); `startupLinks` are the names in /Volumes that
    /// link to "/".
    static func onStartupDisk(_ path: String, startupLinks: Set<String>) -> String {
        let path = normalized(path)
        guard let mount = volumeMountPoint(of: path),
              startupLinks.contains((mount as NSString).lastPathComponent) else { return path }
        let rest = String(path.dropFirst(mount.count))
        return rest.isEmpty ? "/" : rest
    }

    // MARK: - Old disk images

    /// True for a file name that looks like one of this app's disk images.
    static func isOldDiskImage(name: String, words: [String], excluded: [String]) -> Bool {
        let lower = name.lowercased()
        guard lower.hasSuffix(".dmg"), !words.isEmpty else { return false }
        return words.allSatisfy { lower.contains($0.lowercased()) }
            && !excluded.contains { lower.contains($0.lowercased()) }
    }

    // MARK: - Where it goes

    /// /Applications when this account can write there, else ~/Applications.
    static func destinationFolder(systemApplications: String, userApplications: String,
                                  systemWritable: Bool) -> String {
        systemWritable ? systemApplications : userApplications
    }

    /// Words for where a copy is, for the list on screen: "in Applications",
    /// "in Downloads", "on the disk image “DoublEnder Cloud”".
    static func placeDescription(of path: String, home: String, disposition: Disposition) -> String {
        if case .eject(let volume) = disposition {
            return "on the disk image \u{201C}\((volume as NSString).lastPathComponent)\u{201D}"
        }
        let folder = (normalized(path) as NSString).deletingLastPathComponent
        let home = normalized(home)
        if folder == "/Applications" { return "in Applications" }
        if folder == home + "/Applications" { return "in your Applications folder" }
        if folder == home { return "in your home folder" }
        if isInside(folder, home) {
            let relative = String(folder.dropFirst(home.count + 1))
            return "in \(relative)"
        }
        return "in \(folder)"
    }

    // MARK: - The Dock

    /// The Dock's tiles for this app, rewritten so the one in the Dock opens
    /// the new copy.
    ///
    /// A tile pointing at an old copy would otherwise open nothing, or, since a
    /// tile's bookmark follows the file, open the old copy from the Trash. So
    /// the first tile for the app, by bundle identifier, bundle name or path,
    /// is replaced where it stands with a new one (no bookmark, which the Dock
    /// writes again when it restarts), any other is dropped, and the recent
    /// apps lose theirs. With none, the new tile goes at the end, when
    /// `addIfMissing`.
    struct DockResult {
        var persistent: [[String: Any]]
        var recent: [[String: Any]]
        var changed: Bool
    }

    static func rewriteDock(persistent: [[String: Any]], recent: [[String: Any]],
                            bundleIDs: Set<String>, bundleNames: Set<String>, oldPaths: Set<String>,
                            newTile: [String: Any], addIfMissing: Bool) -> DockResult {
        let isOurs: ([String: Any]) -> Bool = { tile in
            if let id = tileBundleID(tile), bundleIDs.contains(id) { return true }
            guard let path = tilePath(tile) else { return false }
            return bundleNames.contains((path as NSString).lastPathComponent) || oldPaths.contains(path)
        }
        var newPersistent: [[String: Any]] = []
        var placed = false
        for tile in persistent {
            if isOurs(tile) {
                if !placed {
                    newPersistent.append(newTile)
                    placed = true
                }
            } else {
                newPersistent.append(tile)
            }
        }
        if !placed && addIfMissing { newPersistent.append(newTile) }
        let newRecent = recent.filter { !isOurs($0) }
        let changed = !(newPersistent as NSArray).isEqual(to: persistent)
            || !(newRecent as NSArray).isEqual(to: recent)
        return DockResult(persistent: newPersistent, recent: newRecent, changed: changed)
    }

    static func dockTile(app path: String, label: String, bundleID: String) -> [String: Any] {
        [
            "tile-type": "file-tile",
            "tile-data": [
                "file-data": [
                    "_CFURLString": URL(fileURLWithPath: path, isDirectory: true).absoluteString,
                    "_CFURLStringType": 15,
                ] as [String: Any],
                "file-label": label,
                "file-type": 41,
                "bundle-identifier": bundleID,
            ] as [String: Any],
        ]
    }

    static func tileBundleID(_ tile: [String: Any]) -> String? {
        (tile["tile-data"] as? [String: Any])?["bundle-identifier"] as? String
    }

    /// The tile's file path: a file URL (type 15) or a plain path (type 0).
    static func tilePath(_ tile: [String: Any]) -> String? {
        guard let data = tile["tile-data"] as? [String: Any],
              let file = data["file-data"] as? [String: Any],
              let string = file["_CFURLString"] as? String else { return nil }
        let type = (file["_CFURLStringType"] as? Int) ?? 15
        if type == 0 { return normalized(string) }
        guard let url = URL(string: string), url.isFileURL else { return nil }
        return normalized(url.path)
    }
}
