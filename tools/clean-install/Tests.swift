import Foundation

// The clean installer's rules (InstallPlan.swift), checked without touching
// the disk. CI builds and runs it (.github/workflows/ci.yml, "Clean installer"):
//
//   swiftc -parse-as-library -o /tmp/plan-tests InstallPlan.swift Tests.swift && /tmp/plan-tests

var failures = 0
var checks = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", line: Int = #line) {
    expect(a == b, "\(message) — got \(a), expected \(b)", line: line)
}

// MARK: Config

func test_config() {
    let info: [String: Any] = [
        "DEInstallerAppName": "DoublEnder Cloud",
        "DEInstallerBundleID": "io.github.sevmorris.DoublEnderCloud",
        "DEInstallerVersion": "2.11.8cr",
        "DEInstallerMinimumSystemVersion": "15.0",
        "DEInstallerPayload": "DoublEnder Cloud.zip",
        "DEInstallerLegacyBundleIDs": ["io.github.sevmorris.DoublEnderClient"],
        "DEInstallerLegacyAppNames": ["DoublEnder Client"],
        "DEInstallerDefaults": ["cloudSessionMode": "host"],
        "DEInstallerDiskImageWords": ["doublender", "cloud"],
    ]
    let config = InstallerConfig(info: info)
    expect(config != nil, "a full config reads")
    expectEqual(config?.allBundleIDs ?? [], ["io.github.sevmorris.DoublEnderCloud", "io.github.sevmorris.DoublEnderClient"])
    expectEqual(config?.allBundleNames ?? [], ["DoublEnder Cloud.app", "DoublEnder Client.app"])
    expectEqual(config?.defaults ?? [:], ["cloudSessionMode": "host"])
    var missing = info
    missing["DEInstallerVersion"] = nil
    expect(InstallerConfig(info: missing) == nil, "a config without a version is refused")
}

// MARK: macOS and versions

func test_versions() {
    let sequoia = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
    let sonoma = OperatingSystemVersion(majorVersion: 14, minorVersion: 7, patchVersion: 2)
    let tahoe = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
    expect(InstallPlan.meetsMinimum(running: sequoia, minimum: "15.0"), "15.0 meets 15.0")
    expect(InstallPlan.meetsMinimum(running: tahoe, minimum: "15.0"), "26.1 meets 15.0")
    expect(!InstallPlan.meetsMinimum(running: sonoma, minimum: "15.0"), "14.7.2 does not meet 15.0")
    expect(!InstallPlan.meetsMinimum(running: sequoia, minimum: "15.1"), "15.0 does not meet 15.1")
    expect(InstallPlan.meetsMinimum(running: sonoma, minimum: "fifteen"), "an unreadable minimum passes")

    expect(InstallPlan.isNewer("2.12.0cr", than: "2.11.8cr"), "2.12.0 is newer than 2.11.8")
    expect(InstallPlan.isNewer("2.11.10cr", than: "2.11.8cr"), "numbers compare as numbers")
    expect(!InstallPlan.isNewer("2.11.8cr", than: "2.11.8cr"), "the same version is not newer")
    expect(!InstallPlan.isNewer("2.11.8lr", than: "2.11.8cr"), "the suffix does not count")
    expect(!InstallPlan.isNewer("1.5.33cr", than: "2.11.8cr"), "an old version is not newer")
    expect(!InstallPlan.isNewer("", than: "2.11.8cr"), "no version is not newer")
}

// MARK: Dispositions

func test_dispositions() {
    let context = InstallPlan.Context(
        ownBundle: "/private/var/folders/xy/T/AppTranslocation/ABC/d/Install DoublEnder Cloud.app",
        ownVolume: "/Volumes/Install DoublEnder Cloud",
        destination: "/Applications/DoublEnder Cloud.app")
    func of(_ path: String, volume: String? = "/", readOnly: Bool = false, image: Bool = false) -> InstallPlan.Disposition {
        InstallPlan.disposition(of: path, volume: volume, volumeReadOnly: readOnly, volumeIsDiskImage: image,
                                context: context)
    }
    expectEqual(of("/Applications/DoublEnder Cloud.app"), .replace, "the copy in Applications is replaced")
    expectEqual(of("/Applications/DoublEnder Cloud.app/"), .replace, "a trailing slash is the same copy")
    expectEqual(of("/Users/host/Downloads/DoublEnder Cloud.app"), .trash, "a download goes to the Trash")
    expectEqual(of("/Users/host/Desktop/DoublEnder Cloud 2.app"), .trash, "a second copy goes to the Trash")
    expectEqual(of("/Applications/DoublEnder Client.app"), .trash, "the old name goes to the Trash")
    expectEqual(of("/Volumes/DoublEnder Cloud/DoublEnder Cloud.app", volume: "/Volumes/DoublEnder Cloud", readOnly: true,
                   image: true),
                .eject(volume: "/Volumes/DoublEnder Cloud"), "an old disk image is ejected")
    expectEqual(of("/Volumes/USB Stick/DoublEnder Cloud.app", volume: "/Volumes/USB Stick", readOnly: true),
                .skip(.readOnly), "a read-only drive that is not a disk image is never ejected")
    expectEqual(of("/Volumes/Backups of Mac/2026-12-01/Data/Applications/DoublEnder Cloud.app",
                   volume: "/Volumes/Backups of Mac", readOnly: true),
                .skip(.readOnly), "a Time Machine backup is never ejected")
    expectEqual(of("/Volumes/Backup/Apps/DoublEnder Cloud.app", volume: "/Volumes/Backup", readOnly: false),
                .trash, "a copy on a writable drive goes to that drive's Trash")
    expectEqual(of("/Volumes/Install DoublEnder Cloud/whatever.app", volume: "/Volumes/Install DoublEnder Cloud",
                   readOnly: true, image: true),
                .skip(.installer), "the installer's own disk image is left alone")
    expectEqual(of(context.ownBundle + "/Contents/Resources/x.app"), .skip(.installer), "the installer's own bundle")
    expectEqual(of("/private/var/folders/q/T/AppTranslocation/1/d/DoublEnder Cloud.app"), .skip(.translocated),
                "a translocated copy stands for its original")
    expectEqual(of("/Users/host/.Trash/DoublEnder Cloud.app"), .skip(.inTrash), "the Trash is left alone")
    expectEqual(of("/Volumes/Backup/.Trashes/501/DoublEnder Cloud.app", volume: "/Volumes/Backup"), .skip(.inTrash),
                "a drive's Trash is left alone")
    expectEqual(of("/Users/dev/Library/Developer/Xcode/DerivedData/D-abc/Build/Products/Release/DoublEnder Cloud.app"),
                .skip(.buildOutput), "Xcode's builds are left alone")
    expectEqual(of("/Users/dev/Projects/DoublEnder/build/Build/Products/Release/DoublEnder Cloud.app"),
                .skip(.buildOutput), "release.sh's build is left alone")
    expectEqual(of("/System/Volumes/Preboot/x/DoublEnder Cloud.app", volume: "/System/Volumes/Preboot", readOnly: true),
                .skip(.readOnly), "a read-only place that is not a disk image is left alone")

    let notFromImage = InstallPlan.Context(ownBundle: "/Users/host/Downloads/Install DoublEnder Cloud.app",
                                           ownVolume: nil, destination: "/Users/host/Applications/DoublEnder Cloud.app")
    expectEqual(InstallPlan.disposition(of: "/Users/host/Applications/DoublEnder Cloud.app", volume: "/",
                                        volumeReadOnly: false, context: notFromImage),
                .replace, "the destination in ~/Applications is replaced")
    expectEqual(InstallPlan.disposition(of: "/Applications/DoublEnder Cloud.app", volume: "/",
                                        volumeReadOnly: false, context: notFromImage),
                .trash, "with ~/Applications the destination, a copy in /Applications goes")

    expectEqual(InstallPlan.unique(["/a/b.app", "/a/b.app/", "/a/./b.app", "/c.app"]), ["/a/b.app", "/c.app"],
                "paths are listed once")
    expect(InstallPlan.isAppDiskImageFile("/Users/host/Downloads/DoublEnder-Cloud.DMG"), "a .dmg can be ejected")
    expect(!InstallPlan.isAppDiskImageFile("/Volumes/NAS/Mac.sparsebundle"), "a Time Machine sparse bundle cannot")
    expect(!InstallPlan.isAppDiskImageFile("/Users/host/old.sparseimage"), "nor a sparse image")
    expectEqual(InstallPlan.volumeMountPoint(of: "/Volumes/DoublEnder Cloud/DoublEnder Cloud.app") ?? "",
                "/Volumes/DoublEnder Cloud")
    expect(InstallPlan.volumeMountPoint(of: "/Applications/DoublEnder Cloud.app") == nil, "no mount point off /Volumes")
    expectEqual(InstallPlan.onStartupDisk("/Volumes/Macintosh HD/Applications/DoublEnder Cloud.app",
                                          startupLinks: ["Macintosh HD"]),
                "/Applications/DoublEnder Cloud.app", "a path through the startup disk's link is the startup disk's")
    expectEqual(InstallPlan.onStartupDisk("/Volumes/Backup/DoublEnder Cloud.app", startupLinks: ["Macintosh HD"]),
                "/Volumes/Backup/DoublEnder Cloud.app", "another volume's path is kept")
    expect(!InstallPlan.isInside("/Applications/DoublEnder Cloud.app2", "/Applications/DoublEnder Cloud.app"),
           "a name that only starts the same is not inside")
}

// MARK: Disk images

func test_diskImages() {
    let words = ["doublender", "cloud"]
    expect(InstallPlan.isOldDiskImage(name: "DoublEnder-Cloud.dmg", words: words, excluded: []), "the link's name")
    expect(InstallPlan.isOldDiskImage(name: "DoublEnder-Cloud (2).dmg", words: words, excluded: []), "a second download")
    expect(InstallPlan.isOldDiskImage(name: "DoublEnder-Cloud-v2.5.3cr.dmg", words: words, excluded: []), "a versioned one")
    expect(InstallPlan.isOldDiskImage(name: "doublender cloud.DMG", words: words, excluded: []), "any case")
    expect(!InstallPlan.isOldDiskImage(name: "DoublEnder-v2.11.8lr.dmg", words: words, excluded: []), "Local's is kept")
    expect(!InstallPlan.isOldDiskImage(name: "DoublEnder-Cloud.zip", words: words, excluded: []), "only disk images")
    expect(!InstallPlan.isOldDiskImage(name: "anything.dmg", words: [], excluded: []), "no words, nothing matches")
    expect(InstallPlan.isOldDiskImage(name: "DoublEnder-v2.dmg", words: ["doublender"], excluded: ["cloud"]),
           "Local's words match Local's image")
    expect(!InstallPlan.isOldDiskImage(name: "DoublEnder-Cloud.dmg", words: ["doublender"], excluded: ["cloud"]),
           "Local's words leave Cloud's image")
}

/// An old disk image is never the reason macOS asks about a folder.
func test_diskImageQuestions() {
    let protected = ["/Users/host/Desktop", "/Users/host/Documents", "/Users/host/Downloads"]
    let download = "/Users/host/Downloads/DoublEnder-Cloud.dmg"
    let desktop = "/Users/host/Desktop/DoublEnder-Cloud.dmg"
    func plan(_ images: [String], _ copies: [String]) -> (going: [String], left: [String]) {
        InstallPlan.diskImages(images, removing: copies, protectedFolders: protected)
    }
    expectEqual(plan([download], []).left, [download], "alone in Downloads, it stays")
    expectEqual(plan([download], []).going, [], "and nothing goes")
    expectEqual(plan([download], ["/Applications/DoublEnder Cloud.app"]).left, [download],
                "an old copy elsewhere doesn't make Downloads worth asking about")
    let both = plan([download, desktop], ["/Users/host/Downloads/DoublEnder Cloud.app"])
    expectEqual(both.going, [download], "with an old copy in Downloads, its disk images go too")
    expectEqual(both.left, [desktop], "but not the Desktop's, which would be a second question")
    expectEqual(plan([download], ["/Users/host/Downloads/Old/DoublEnder Cloud.app"]).going, [download],
                "a copy deeper in Downloads is the same question")
    expectEqual(plan([download], ["/Users/host/Downloads2/DoublEnder Cloud.app"]).left, [download],
                "a folder whose name only starts the same is another folder")
    expectEqual(plan(["/Users/Shared/DoublEnder-Cloud.dmg"], []).going, ["/Users/Shared/DoublEnder-Cloud.dmg"],
                "where macOS never asks, it goes")
}

// MARK: Where it goes

func test_destination() {
    expectEqual(InstallPlan.destinationFolder(systemApplications: "/Applications", userApplications: "/Users/h/Applications",
                                              systemWritable: true), "/Applications")
    expectEqual(InstallPlan.destinationFolder(systemApplications: "/Applications", userApplications: "/Users/h/Applications",
                                              systemWritable: false), "/Users/h/Applications")
}

// MARK: The Dock

func test_dock() {
    func tile(_ path: String, id: String? = nil, book: Bool = true) -> [String: Any] {
        var data: [String: Any] = [
            "file-data": ["_CFURLString": URL(fileURLWithPath: path, isDirectory: true).absoluteString,
                          "_CFURLStringType": 15],
            "file-label": ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
            "file-type": 41,
        ]
        if let id { data["bundle-identifier"] = id }
        if book { data["book"] = Data([1, 2, 3]) }
        return ["GUID": Int.random(in: 1...1_000_000), "tile-data": data, "tile-type": "file-tile"]
    }
    let ids: Set<String> = ["io.github.sevmorris.DoublEnderCloud", "io.github.sevmorris.DoublEnderClient"]
    let names: Set<String> = ["DoublEnder Cloud.app", "DoublEnder Client.app"]
    let installed = "/Applications/DoublEnder Cloud.app"
    let newTile = InstallPlan.dockTile(app: installed, label: "DoublEnder Cloud", bundleID: "io.github.sevmorris.DoublEnderCloud")
    let safari = tile("/Applications/Safari.app", id: "com.apple.Safari")
    let mail = tile("/System/Applications/Mail.app", id: "com.apple.mail")
    let old = tile("/Users/host/Downloads/DoublEnder Cloud.app", id: "io.github.sevmorris.DoublEnderCloud")

    expectEqual(InstallPlan.tilePath(old), "/Users/host/Downloads/DoublEnder Cloud.app", "a tile's path reads")
    expectEqual(InstallPlan.tilePath(["tile-data": ["file-data": ["_CFURLString": "/Applications/X.app/", "_CFURLStringType": 0]]]),
                "/Applications/X.app", "a plain path reads")

    var r = InstallPlan.rewriteDock(persistent: [safari, old, mail], recent: [], bundleIDs: ids, bundleNames: names,
                                    oldPaths: [], newTile: newTile, addIfMissing: true)
    expect(r.changed, "an old tile is a change")
    expectEqual(r.persistent.count, 3, "the old tile is replaced, not added to")
    expectEqual(InstallPlan.tilePath(r.persistent[1]), installed, "the new tile is where the old one was")
    expect(((r.persistent[1]["tile-data"] as? [String: Any])?["book"]) == nil, "the new tile has no bookmark")
    expectEqual(InstallPlan.tilePath(r.persistent[0]), "/Applications/Safari.app", "other tiles stay put")

    let byName = tile("/Users/host/Desktop/DoublEnder Client.app")
    let second = tile("/Applications/DoublEnder Cloud.app", id: "io.github.sevmorris.DoublEnderCloud")
    r = InstallPlan.rewriteDock(persistent: [byName, safari, second], recent: [old, mail], bundleIDs: ids,
                                bundleNames: names, oldPaths: [], newTile: newTile, addIfMissing: true)
    expectEqual(r.persistent.count, 2, "two tiles for the app become one")
    expectEqual(InstallPlan.tilePath(r.persistent[0]), installed, "the first one is replaced")
    expectEqual(r.recent.count, 1, "the recent apps lose the old copy")
    expectEqual(InstallPlan.tilePath(r.recent[0]), "/System/Applications/Mail.app", "and keep the rest")

    let byPath = tile("/Users/host/Downloads/Renamed.app")
    r = InstallPlan.rewriteDock(persistent: [byPath], recent: [], bundleIDs: ids, bundleNames: names,
                                oldPaths: ["/Users/host/Downloads/Renamed.app"], newTile: newTile, addIfMissing: true)
    expectEqual(r.persistent.count, 1, "a renamed copy is found by its path")
    expectEqual(InstallPlan.tilePath(r.persistent[0]), installed)

    r = InstallPlan.rewriteDock(persistent: [safari, mail], recent: [], bundleIDs: ids, bundleNames: names,
                                oldPaths: [], newTile: newTile, addIfMissing: true)
    expect(r.changed, "adding a tile is a change")
    expectEqual(r.persistent.count, 3, "with none, the new tile is added")
    expectEqual(InstallPlan.tilePath(r.persistent[2]), installed, "at the end")

    r = InstallPlan.rewriteDock(persistent: [safari, mail], recent: [], bundleIDs: ids, bundleNames: names,
                                oldPaths: [], newTile: newTile, addIfMissing: false)
    expect(!r.changed, "with nothing to replace and nothing to add, nothing changes")

    r = InstallPlan.rewriteDock(persistent: [safari, newTile], recent: [], bundleIDs: ids, bundleNames: names,
                                oldPaths: [], newTile: newTile, addIfMissing: true)
    expect(!r.changed, "a run after an install leaves the Dock alone")

    let local = tile("/Applications/DoublEnder.app", id: "io.github.sevmorris.DoublEnder")
    r = InstallPlan.rewriteDock(persistent: [local, old], recent: [], bundleIDs: ids, bundleNames: names,
                                oldPaths: [], newTile: newTile, addIfMissing: true)
    expectEqual(InstallPlan.tilePath(r.persistent[0]), "/Applications/DoublEnder.app", "the Local recorder's tile stays")
    expectEqual(r.persistent.count, 2)
}

@main
enum PlanTests {
    static func main() {
        test_config()
        test_versions()
        test_dispositions()
        test_diskImages()
        test_destination()
        test_diskImageQuestions()
        test_dock()
        print("\(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
