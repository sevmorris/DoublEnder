import AppKit
import SwiftUI

/// How this copy of DoublEnder Cloud is used:
///   - `.host`: permanent installation for a regular host; moves to the
///     Applications folder and keeps itself up to date automatically.
///   - `.guest`: temporary session for a one-time guest; runs from where it is
///     and installs no update by itself, but says when a newer version is out
///     (the menu's check, silent, at launch), and offers to uninstall itself
///     and point to the free Local recorder when quitting.
enum CloudSessionMode: String, CaseIterable, Identifiable, Equatable {
    case host
    case guest

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .host: return "Regular Host (Keep & auto-update)"
        case .guest: return "One-Time Guest (Offer to uninstall at quit)"
        }
    }
}

/// First-launch mode selection (`CloudSessionMode`) and the Guest mode's
/// self-uninstall flow at quit.
///
/// Nothing here may trap a guest in the app when they ask to quit, or strand a
/// recording that still needs to upload:
///   - A logout, restart or shutdown quits at once without asking.
///   - While any recording is still waiting on disk to be uploaded, the app
///     quits without offering to uninstall, so the next launch can still upload
///     it and the pending-upload list in defaults is kept.
///   - Moving the app to the Trash happens in this process before it exits,
///     where macOS holds the app responsible for its own bundle; when the app
///     is running from a mounted disk image, a small `sh` process detaches the
///     volume once this process has gone, as `UpdateRelauncher` does.
///   - Recordings on the Desktop are never touched.
enum GuestUninstall {

    static let sessionModeKey = "cloudSessionMode"

    /// The Applications folders a copy is installed in.
    static var applicationsFolders: [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    }
    static let publicRecorderURL = URL(string: "https://sevmorris.github.io/DoublEnder/")!

    /// True when the user has selected One-Time Guest mode. Reads `UserDefaults.app`
    /// directly so checking it at launch or quit never instantiates `RecorderViewModel`.
    static var isGuestSession: Bool {
        currentMode(in: .app) == .guest
    }

    /// The active mode, defaulting to `.host` when none has been stored yet.
    static func currentMode(in defaults: UserDefaults = .app) -> CloudSessionMode {
        guard let raw = defaults.string(forKey: sessionModeKey),
              let mode = CloudSessionMode(rawValue: raw) else {
            return .host
        }
        return mode
    }

    static func setMode(_ mode: CloudSessionMode, in defaults: UserDefaults = .app) {
        defaults.set(mode.rawValue, forKey: sessionModeKey)
    }

    /// The mode already chosen on an earlier launch, or `.host` inferred for an
    /// existing host upgrading from a version before `cloudSessionMode` existed,
    /// or `nil` on a brand-new first run so the launch flow asks once.
    ///
    /// Prior history is a move to Applications, a guest name, or an update
    /// this copy has been through (`hasUpdateHistory`, the update state on
    /// disk). Until 2026-11-19 only the first two counted, so a host who had
    /// put the app in Applications by hand and never typed a name was asked
    /// after upgrading, as if new.
    static func storedOrInferredMode(in defaults: UserDefaults = .app,
                                     appURL: URL = Bundle.main.bundleURL,
                                     applicationsFolders: [URL] = GuestUninstall.applicationsFolders,
                                     hasUpdateHistory: Bool = FileManager.default.fileExists(
                                         atPath: UpdateStateStore.app.url.path)) -> CloudSessionMode? {
        if let raw = defaults.string(forKey: sessionModeKey),
           let mode = CloudSessionMode(rawValue: raw) {
            return mode
        }
        let appDir = appURL.deletingLastPathComponent().standardizedFileURL.path
        let inApplications = applicationsFolders.contains {
            $0.standardizedFileURL.path == appDir
        }
        let hasPriorHistory = defaults.object(forKey: MoveToApplications.lastMoveKey) != nil
            || !(defaults.string(forKey: "lastGuestName") ?? "").isEmpty
            || hasUpdateHistory
        if inApplications && hasPriorHistory {
            setMode(.host, in: defaults)
            return .host
        }
        return nil
    }

    /// Words for the first-launch setup card, which asks Guest or Host.
    static func firstLaunchHostDescription(willMoveToApplications: Bool) -> String {
        willMoveToApplications
            ? "Moves to Applications and keeps itself up to date."
            : "Stays installed and keeps itself up to date."
    }

    static func firstLaunchGuestDescription() -> String {
        "Nothing to install. Offers to remove itself when you quit."
    }

    /// What the setup card says the producer sees, so a new guest knows before
    /// anything is reported. The recorder itself says nothing of it. It names
    /// what the heartbeat sends that a guest might mind (`SessionDiagnostics`);
    /// Help's "Session status" has the whole list.
    static func firstLaunchVisibilityNotice() -> String {
        "While it's open, your producer can see your recording status and mic levels, "
            + "and which mic and Mac you're using. Your audio leaves your Mac only when a recording uploads."
    }

    /// One card read as one thing by VoiceOver: its title, tag and body.
    static func firstLaunchCardLabel(title: String, tag: String, body: String) -> String {
        "\(title), \(tag.lowercased().replacingOccurrences(of: "&", with: "and")). \(body)"
    }

    /// Where the running copy is, which decides the words and what is removed.
    enum Origin: Equatable {
        /// Running directly from a mounted disk image. `imageFile` is the
        /// backing `.dmg` file when it lives in a writable folder, moved to the
        /// Trash before the volume is detached after exit.
        case diskImage(volume: URL, imageFile: URL?)
        /// Running from Gatekeeper's read-only translocation mount. `original`
        /// is the downloaded `.app` bundle, moved to the Trash; macOS unmounts
        /// the translocation copy when the process exits.
        case translocated(original: URL?)
        /// Running from a folder on disk (`Downloads`, `Applications`, `Desktop`).
        case installed(app: URL)
    }

    enum Choice: Equatable {
        case uninstall
        case uninstallAndGetLocal
        case keepAndQuit
    }

    /// What `perform` did.
    enum Outcome: Equatable {
        /// Keep & Quit: nothing touched.
        case kept
        /// The app (or its disk image) is in the Trash. `clearedSettings` is
        /// false when another installed copy shares the settings and the
        /// Application Support folder, which then stay.
        case removed(clearedSettings: Bool)
        /// The item at this URL could not be moved to the Trash (a copy in
        /// /Applications on a standard account, say), so it is still there,
        /// and the settings are kept. The guest is told.
        case notRemoved(URL)
    }

    struct Tools {
        var isTranslocated: (URL) -> Bool
        var originalLocation: (URL) -> URL?
        var diskImageVolume: (URL) -> URL?
        var diskImageFile: (URL) -> URL?
        var isWritableFolder: (URL) -> Bool
        /// False when the item could not be moved to the Trash.
        var trash: (URL) -> Bool
        var detachVolumeAfterExit: (URL) -> Void
        /// Another copy of this app installed in an Applications folder, which
        /// shares this one's settings and Application Support folder.
        var otherCopyInstalled: () -> Bool
        /// Moves this app's Application Support folder (the update state, and
        /// any version kept for going back) to the Trash.
        var trashSupportFolder: () -> Void
        var clearDefaults: () -> Void
        var openURL: (URL) -> Void
    }

    // MARK: - Deciding

    /// Whether a quit should offer to uninstall the app.
    static func shouldOffer(isGuestSession: Bool, forSystem: Bool, recorderOpen: Bool,
                            hasUnuploadedTakes: Bool, alreadyOffered: Bool = false) -> Bool {
        isGuestSession && !forSystem && recorderOpen && !hasUnuploadedTakes && !alreadyOffered
    }

    /// A copy translocated from a disk image counts as on the disk image.
    /// macOS translocates an app opened from a quarantined image as well as
    /// one in Downloads, and its original is then on the read-only volume,
    /// where it cannot go to the Trash. Until 2026-11-19 that original was
    /// what the uninstall tried to trash: it failed, the guest was told so,
    /// and the image stayed mounted.
    static func origin(of app: URL, tools: Tools) -> Origin {
        var onImage = app
        if tools.isTranslocated(app) {
            let original = tools.originalLocation(app)
            guard let original, tools.diskImageVolume(original) != nil else {
                return .translocated(original: original)
            }
            onImage = original
        }
        if let volume = tools.diskImageVolume(onImage) {
            let imageFile = tools.diskImageFile(volume).flatMap { file in
                tools.isWritableFolder(file.deletingLastPathComponent()) ? file : nil
            }
            return .diskImage(volume: volume, imageFile: imageFile)
        }
        return .installed(app: app)
    }

    /// The quit question's words.
    static func explanation(for origin: Origin, appName: String) -> String {
        let action: String
        switch origin {
        case .diskImage(_, let imageFile?):
            _ = imageFile
            action = "If you're finished with your session, \(appName) can eject its disk image and move it to the Trash."
        case .diskImage(_, nil):
            action = "If you're finished with your session, \(appName) can eject its disk image."
        case .translocated, .installed:
            action = "If you're finished with your session, \(appName) can move itself to the Trash."
        }
        return "\(action) Your recordings on the Desktop are kept.\n\n"
            + "If you'd like to use DoublEnder for your own recordings, you can get the free local version."
    }

    /// `response` is nil when the question could not open: the quit goes ahead
    /// without removing anything.
    static func choice(for response: NSApplication.ModalResponse?) -> Choice {
        switch response {
        case .alertFirstButtonReturn?:
            return .uninstall
        case .alertSecondButtonReturn?:
            return .uninstallAndGetLocal
        default:
            return .keepAndQuit
        }
    }

    // MARK: - Uninstalling

    /// Carries out the guest's choice.
    ///
    /// The settings and the Application Support folder go only once the app
    /// is in the Trash, and only when no other installed copy shares them.
    /// Until 2026-11-19 a trash that failed went unnoticed: the settings were
    /// wiped and the app quit, so the guest believed it was gone, and the next
    /// launch asked Host or Guest again. The support folder was never removed.
    @discardableResult
    static func perform(_ choice: Choice, origin: Origin, tools: Tools) -> Outcome {
        guard choice != .keepAndQuit else { return .kept }
        if choice == .uninstallAndGetLocal {
            tools.openURL(publicRecorderURL)
        }
        switch origin {
        case .installed(let app):
            guard tools.trash(app) else { return .notRemoved(app) }
        case .translocated(let original):
            if let original, !tools.trash(original) { return .notRemoved(original) }
        case .diskImage(let volume, let imageFile):
            // The volume is ejected after the exit whether or not its image
            // file can go: the app on it is not run again from there.
            tools.detachVolumeAfterExit(volume)
            if let imageFile, !tools.trash(imageFile) { return .notRemoved(imageFile) }
        }
        // Asked after the trash, so this copy, if it was in Applications, is
        // gone and not counted.
        guard !tools.otherCopyInstalled() else { return .removed(clearedSettings: false) }
        tools.trashSupportFolder()
        tools.clearDefaults()
        return .removed(clearedSettings: true)
    }

    /// The words when the trash failed.
    static func notRemovedMessage(for item: URL) -> String {
        "\u{201C}\(item.lastPathComponent)\u{201D} couldn't be moved to the Trash, so it's still where it was. "
            + "You can drag it to the Trash yourself; your Mac may ask for an administrator's password. "
            + "Your recordings on the Desktop are kept."
    }

    // MARK: - Backing disk image

    /// Finds the `.dmg` file backing a mounted volume `/Volumes/...` in the
    /// plist output of `hdiutil info -plist`.
    static func diskImageFile(forVolume volume: URL, infoPlistData: Data) -> URL? {
        guard let root = try? PropertyListSerialization.propertyList(from: infoPlistData, format: nil) as? [String: Any],
              let images = root["images"] as? [[String: Any]] else { return nil }
        let targetMount = volume.standardizedFileURL.path
        for image in images {
            guard let imagePath = image["image-path"] as? String, !imagePath.isEmpty,
                  let entities = image["system-entities"] as? [[String: Any]] else { continue }
            let matchesVolume = entities.contains { entity in
                guard let mountPoint = entity["mount-point"] as? String else { return false }
                return URL(fileURLWithPath: mountPoint).standardizedFileURL.path == targetMount
            }
            if matchesVolume {
                return URL(fileURLWithPath: imagePath)
            }
        }
        return nil
    }

    /// $1: PID to wait for. $2: the volume to eject once the process has gone.
    /// $3: the ejector, `/usr/bin/hdiutil` outside of tests.
    static let detachScript = """
        pid="$1"; volume="$2"; ejector="$3"
        i=0
        while kill -0 "$pid" 2>/dev/null; do
            i=$((i + 1))
            [ "$i" -eq 50 ] && kill -KILL "$pid" 2>/dev/null
            [ "$i" -gt 150 ] && exit 1
            sleep 0.2
        done
        "$ejector" detach "$volume" -quiet
        """

    @discardableResult
    static func prepareDetach(volume: URL, after pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                              ejector: String = "/usr/bin/hdiutil") throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", detachScript, "sh", String(pid), volume.path, ejector]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}

// MARK: - The real thing

extension GuestUninstall.Tools {
    static func live(bundleID: String, defaults: UserDefaults = .app,
                     applicationsFolders: [URL] = GuestUninstall.applicationsFolders,
                     appName: String = Bundle.main.bundleURL.lastPathComponent,
                     supportFolder: URL = UpdateStateStore.app.url.deletingLastPathComponent()) -> Self {
        let fm = FileManager.default
        return Self(
            isTranslocated: { SelfUpdater.isTranslocated($0) },
            originalLocation: { MoveToApplications.originalLocation(ofTranslocated: $0) },
            diskImageVolume: { app in
                guard let values = try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeURLKey]),
                      values.volumeIsReadOnly == true, let volume = values.volume,
                      volume.path.hasPrefix("/Volumes/") else { return nil }
                return volume
            },
            diskImageFile: { volume in
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                process.arguments = ["info", "-plist"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    return nil
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                return GuestUninstall.diskImageFile(forVolume: volume, infoPlistData: data)
            },
            isWritableFolder: { fm.isWritableFile(atPath: $0.path) },
            trash: { (try? fm.trashItem(at: $0, resultingItemURL: nil)) != nil },
            detachVolumeAfterExit: { volume in
                _ = try? GuestUninstall.prepareDetach(volume: volume)
            },
            otherCopyInstalled: {
                applicationsFolders.contains { folder in
                    let copy = folder.appendingPathComponent(appName)
                    // The plist itself, not Bundle(url:), which keeps the
                    // first answer for a path for as long as the app runs.
                    let plist = copy.appendingPathComponent("Contents/Info.plist")
                    guard let info = NSDictionary(contentsOf: plist) else { return false }
                    return info["CFBundleIdentifier"] as? String == bundleID
                }
            },
            trashSupportFolder: {
                guard fm.fileExists(atPath: supportFolder.path) else { return }
                _ = try? fm.trashItem(at: supportFolder, resultingItemURL: nil)
            },
            clearDefaults: {
                guard !bundleID.isEmpty else { return }
                defaults.removePersistentDomain(forName: bundleID)
            },
            openURL: { NSWorkspace.shared.open($0) })
    }
}

// MARK: - Themed First-Launch Setup / Installer Window

private let setupBg        = Color(red: 0x0D/255, green: 0x08/255, blue: 0x00/255)
private let setupBorder    = Color(red: 0xFF/255, green: 0xB3/255, blue: 0x47/255).opacity(0.45)
private let setupAmber     = Color(red: 0xFF/255, green: 0xD5/255, blue: 0x80/255)
private let setupIcon      = Color(red: 0xF5/255, green: 0xA6/255, blue: 0x23/255)
private let setupBodyText  = Color(red: 0xF0/255, green: 0xE0/255, blue: 0xC0/255)
private let setupMutedText = Color(red: 0xE8/255, green: 0xD8/255, blue: 0xC0/255).opacity(0.60)
private let setupFieldBg   = Color(red: 0x1A/255, green: 0x0A/255, blue: 0x00/255)

struct CloudSetupView: View {
    let appName: String
    let willMoveToApplications: Bool
    let onChoose: (CloudSessionMode) -> Void

    var body: some View {
        // Two groups with a wide gap between them: what this is, then the choice.
        VStack(spacing: 26) {
            VStack(spacing: 10) {
                Image(systemName: "waveform.badge.mic")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(setupIcon)
                    .shadow(color: setupIcon.opacity(0.60), radius: 8)
                    .accessibilityHidden(true)

                Text(appName.uppercased())
                    .font(.system(size: 12, weight: .bold))
                    .tracking(1.8)
                    .foregroundColor(setupAmber)
                    .shadow(color: setupIcon.opacity(0.85), radius: 6)

                Text(GuestUninstall.firstLaunchVisibilityNotice())
                    .font(.system(size: 12))
                    .foregroundColor(setupBodyText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }

            VStack(spacing: 10) {
                Text("Are you a guest or a host?")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(setupBodyText)

                // Guest first and the default: almost everyone who sees this is
                // a guest, seeing it once.
                SetupChoiceCard(
                    title: "Guest",
                    tag: "ONE SESSION",
                    detail: GuestUninstall.firstLaunchGuestDescription(),
                    isDefault: true
                ) { onChoose(.guest) }

                SetupChoiceCard(
                    title: "Host",
                    tag: "KEEP & UPDATE",
                    detail: GuestUninstall.firstLaunchHostDescription(willMoveToApplications: willMoveToApplications),
                    isDefault: false
                ) { onChoose(.host) }

                Text("You can change this later in Settings.")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(setupMutedText)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(width: 400)
        .background(WindowDragArea())
        .background(setupBg)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(setupBorder, lineWidth: 1.5)
        )
        .shadow(color: Color(red: 0xC9/255, green: 0x6A/255, blue: 0x00/255).opacity(0.30), radius: 20)
        .preferredColorScheme(.dark)
    }
}

/// One of the setup card's two choices. The default one is tinted, has a full
/// border and answers Return.
private struct SetupChoiceCard: View {
    let title: String
    let tag: String
    let detail: String
    let isDefault: Bool
    let action: () -> Void

    @State private var hovering = false

    private var fill: Color {
        if isDefault { return setupIcon.opacity(hovering ? 0.24 : 0.15) }
        return setupIcon.opacity(hovering ? 0.09 : 0)
    }

    private var border: Color {
        if isDefault { return hovering ? setupAmber : setupIcon }
        return setupIcon.opacity(hovering ? 0.85 : 0.40)
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(setupAmber)
                    Spacer(minLength: 8)
                    Text(tag)
                        .font(.system(size: 10, weight: .bold))
                        .tracking(1.4)
                        .foregroundColor(setupIcon.opacity(0.70))
                }
                HStack(alignment: .lastTextBaseline) {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundColor(setupBodyText)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if isDefault {
                        Text("↩")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(setupIcon)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 6).fill(fill))
            .background(RoundedRectangle(cornerRadius: 6).fill(setupFieldBg))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(isDefault ? .defaultAction : nil)
        .focusEffectDisabled()
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.15)) { hovering = inside }
        }
        .accessibilityLabel(GuestUninstall.firstLaunchCardLabel(title: title, tag: tag, body: detail))
        // SwiftUI has no "default button" trait, so VoiceOver is told in words.
        .accessibilityHint(isDefault ? "Default button. Press Return to choose it." : "")
    }
}

@MainActor
enum CloudSetupPrompt {
    static func present(appName: String, willMoveToApplications: Bool) -> CloudSessionMode {
        var selected: CloudSessionMode = .guest
        let window = UploadConfirmationWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = CloudSetupView(
            appName: appName,
            willMoveToApplications: willMoveToApplications
        ) { [weak window] mode in
            selected = mode
            NSApp.stopModal()
            window?.orderOut(nil)
        }
        window.contentViewController = NSHostingController(rootView: view)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.level = .modalPanel
        if let content = window.contentViewController?.view {
            window.setContentSize(content.fittingSize)
        }
        if let screen = NSScreen.main {
            let sf = screen.visibleFrame
            let wf = window.frame
            window.setFrameOrigin(NSPoint(x: sf.midX - wf.width / 2, y: sf.midY - wf.height / 2))
        } else {
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.runModal(for: window)
        return selected
    }
}

#Preview("First launch, moves to Applications") {
    CloudSetupView(appName: "DoublEnder Cloud", willMoveToApplications: true) { _ in }
}

#Preview("First launch, already in place") {
    CloudSetupView(appName: "DoublEnder Cloud", willMoveToApplications: false) { _ in }
}
