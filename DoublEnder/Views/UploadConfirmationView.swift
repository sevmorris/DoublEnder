import SwiftUI
import AppKit

// Warm amber palette — mirrors the faceplate screen aesthetic.
/// Near-black warm background (#0D0800) — same as screen interior.
private let dlgBackground = Color(red: 0x0D/255, green: 0x08/255, blue: 0x00/255)
/// Amber card-edge stroke.
private let dlgBorder     = Color(red: 0xFF/255, green: 0xB3/255, blue: 0x47/255).opacity(0.45)
/// Warm amber (#FFD580) — title text, matches clock-digit colour.
private let dlgAmber      = Color(red: 0xFF/255, green: 0xD5/255, blue: 0x80/255)
/// Primary amber (#F5A623) — icon tint, button border + label.
private let dlgIcon       = Color(red: 0xF5/255, green: 0xA6/255, blue: 0x23/255)
/// Warm off-white body text (#F0E0C0).
private let dlgBodyText   = Color(red: 0xF0/255, green: 0xE0/255, blue: 0xC0/255)
/// Muted amber (#A0600A) — filename, secondary-weight info.
private let dlgFilename   = Color(red: 0xA0/255, green: 0x60/255, blue: 0x0A/255)
/// Very dark warm field background (#1A0A00).
private let dlgFieldBg    = Color(red: 0x1A/255, green: 0x0A/255, blue: 0x00/255)

/// Shared themed confirmation content for Local save and Cloud upload dialogs.
private struct ThemedConfirmationView: View {
    let iconName: String
    let title: String
    let message: String
    var fileName: String? = nil
    /// An extra line under the file name, such as why the take stopped.
    var note: String? = nil
    /// A second button beside OK.
    var secondary: (label: String, action: () -> Void)? = nil
    var acknowledgeLabel = "OK"
    let onAcknowledge: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            icon(iconName)
            titleText(title)
            bodyText(message)
            if let fileName {
                fileNameText(fileName)
            }
            if let note {
                bodyText(note)
            }
            HStack(spacing: 10) {
                pillButton(acknowledgeLabel) { onAcknowledge() }
                if let secondary {
                    pillButton(secondary.label, action: secondary.action)
                }
            }
            .padding(.top, 2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 22)
        // 240 tall, or taller when a note needs the room: the window is sized
        // to fit (centerOnAppScreen).
        .frame(width: 380)
        .frame(minHeight: 240)
        // Above the fill, which would take the click itself, so a drag on
        // the dialog's empty area moves it.
        .background(WindowDragArea())
        .background(dlgBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(dlgBorder, lineWidth: 1.5)
        )
        .shadow(color: Color(red: 0xC9/255, green: 0x6A/255, blue: 0x00/255).opacity(0.30), radius: 20)
        .preferredColorScheme(.dark)
    }

    private func icon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(dlgIcon)
            .shadow(color: dlgIcon.opacity(0.60), radius: 8)
    }

    private func titleText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold))
            .tracking(1.8)
            .foregroundColor(dlgAmber)
            .shadow(color: Color(red: 0xF5/255, green: 0xA6/255, blue: 0x23/255).opacity(0.85), radius: 6)
            .shadow(color: Color(red: 0xC8/255, green: 0x78/255, blue: 0x00/255).opacity(0.40), radius: 16)
    }

    private func bodyText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .tracking(0.3)
            .foregroundColor(dlgBodyText)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func fileNameText(_ name: String) -> some View {
        Text(name)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundColor(dlgFilename)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func pillButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .tracking(1.5)
                .foregroundColor(dlgIcon)
                .padding(.horizontal, 18)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 4).fill(dlgFieldBg))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(dlgIcon, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// Borderless windows refuse key/main status by default, which would block
/// the OK button and keyboard focus in the modal.
final class UploadConfirmationWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Presents a blocking themed confirmation on the main thread.
private enum ThemedConfirmation {
    static func present(
        iconName: String, title: String, message: String, fileName: String, note: String? = nil
    ) {
        let window = UploadConfirmationWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = ThemedConfirmationView(
            iconName: iconName,
            title: title,
            message: message,
            fileName: fileName,
            note: note
        ) { [weak window] in
            NSApp.stopModal()
            window?.orderOut(nil)
        }
        window.contentViewController = NSHostingController(rootView: view)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.level = .modalPanel
        centerOnAppScreen(window)

        ModalGate.run {
            window.makeKeyAndOrderFront(nil)
            NSApp.runModal(for: window)
        }
    }

    /// Size `window` to its content and centre it on the same screen that the
    /// main app window occupies, falling back to the primary screen (m17 —
    /// multi-monitor placement).
    fileprivate static func centerOnAppScreen(_ window: NSWindow) {
        // Taking the hosting controller left the window the size of the
        // controller's view, which SwiftUI hasn't laid out yet: 0×0. It grows
        // to fit only after the first layout, from its bottom-left corner, so
        // centring it as it is put that corner in the middle of the screen.
        if let content = window.contentViewController?.view {
            window.setContentSize(content.fittingSize)
        }
        let screen = NSApp.windows
            .first(where: { !$0.isMiniaturized && $0.isVisible && $0 !== window })?.screen
            ?? NSScreen.main
        guard let screen else { window.center(); return }
        let sf = screen.visibleFrame
        let wf = window.frame
        window.setFrameOrigin(NSPoint(x: sf.midX - wf.width / 2, y: sf.midY - wf.height / 2))
    }
}

/// Local recording-save confirmation — same app-controlled modal as Cloud so
/// success is always visible even when notification permissions are denied.
enum RecordingSavedConfirmation {
    /// `note`, when given, is shown under the file name: why the take
    /// stopped, when the app rather than the user stopped it.
    static func present(fileName: String, note: String? = nil) {
        ThemedConfirmation.present(
            iconName: "checkmark.circle.fill",
            title: "DoublEnder",
            message: "Recording saved to Desktop.",
            fileName: fileName,
            note: note
        )
    }
}

/// Told at launch for each AAC take that a crash or a power cut ended, and that
/// was kept up to its last fragment (`TakeInProgress`). The public DoublEnder
/// only: DoublEnder Cloud offers such a take for upload instead.
enum RecoveredTakeConfirmation {
    static let message = "A recording that was cut off when DoublEnder quit has been recovered."
    static let note = "It's on the Desktop, and may be up to 2 seconds short."

    static func present(fileName: String) {
        ThemedConfirmation.present(
            iconName: "arrow.counterclockwise.circle.fill",
            title: "DoublEnder",
            message: message,
            fileName: fileName,
            note: note
        )
    }
}

/// A small panel over whatever the guest is doing, on every Space and over a
/// full-screen call. It takes nothing from the call: the app doesn't activate
/// and the keyboard stays where it is. It isn't modal, so it holds up no quit,
/// update or upload, and it has no sound, since the mic would record one.
private enum FloatingNotice {
    private final class Panel: NSPanel {
        /// Borderless windows refuse key status, and a click on a button needs it.
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    /// `raised` lifts it above the middle of the screen, clear of another notice.
    static func show(_ view: ThemedConfirmationView, raised: CGFloat = 0) -> NSPanel {
        let panel = Panel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = NSHostingController(rootView: view)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .modalPanel
        // An NSPanel hides itself when its app isn't active, which here is always.
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let content = panel.contentViewController?.view {
            panel.setContentSize(content.fittingSize)
        }
        // The screen the guest is working on, not the one the app sits on: the
        // app may well be out of sight on another display.
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: min(frame.midY - panel.frame.height / 2 + raised, frame.maxY - panel.frame.height)
            ))
        } else {
            panel.center()
        }
        panel.orderFrontRegardless()
        return panel
    }

    /// The panel outlives the click that closes it.
    static func close(_ panel: NSPanel) {
        panel.orderOut(nil)
        DispatchQueue.main.async { _ = panel }
    }
}

#if GCS_ENABLED
/// Asks the guest to send their diagnostic log to the producer.
enum ProducerLogRequest {
    private(set) static var panel: NSPanel?

    static let message = "Your producer asks for DoublEnder's diagnostic log, to help with a problem. "
        + "It lists what the app has done, and can include your file names and the names of your devices. "
        + "It has none of your audio."

    static func present(onSend: @escaping () -> Void, onDecline: @escaping () -> Void) {
        dismiss()
        let view = ThemedConfirmationView(
            iconName: "doc.text.fill",
            title: "Send diagnostic log?",
            message: message,
            secondary: (label: "DON'T SEND", action: {
                dismiss()
                onDecline()
            }),
            acknowledgeLabel: "SEND"
        ) {
            dismiss()
            onSend()
        }
        panel = FloatingNotice.show(view, raised: -160)
    }

    static func dismiss() {
        guard let closing = panel else { return }
        panel = nil
        FloatingNotice.close(closing)
    }
}

/// Reminds the guest to start recording, when the producer sees on the
/// dashboard that they haven't. RECORD brings the recorder forward and then
/// `onRecord` starts the take as PRESS TO RECORD does, name prompt and all, so
/// nothing records without the guest's click. A newer reminder replaces it.
enum ProducerRecordReminder {
    private(set) static var panel: NSPanel?

    static let message = "Seven is ready for you to start recording."

    static func present(onRecord: @escaping () -> Void, onNotYet: @escaping () -> Void) {
        dismiss()
        let view = ThemedConfirmationView(
            iconName: "record.circle",
            title: "Ready to record?",
            message: message,
            secondary: (label: "NOT YET", action: {
                dismiss()
                onNotYet()
            }),
            acknowledgeLabel: "RECORD"
        ) {
            dismiss()
            showRecorder()
            onRecord()
        }
        // Above the middle, clear of a log request.
        panel = FloatingNotice.show(view, raised: 160)
    }

    static func dismiss() {
        guard let closing = panel else { return }
        panel = nil
        FloatingNotice.close(closing)
    }
}

/// Suggests another of the Mac's inputs, which the producer picked on the
/// dashboard. SWITCH brings the recorder forward, where the new input's name
/// and meter show, and `onSwitch` picks it as the faceplate's picker does.
/// Nothing changes otherwise. A newer suggestion replaces it.
enum ProducerInputSuggestion {
    private(set) static var panel: NSPanel?

    static func message(offered: String, current: String?) -> String {
        let suggestion = "Seven suggests recording from \(offered)."
        guard let current else { return suggestion }
        return "\(suggestion) DoublEnder is recording from \(current) now."
    }

    static func present(offered: String, current: String?,
                        onSwitch: @escaping () -> Void, onKeep: @escaping () -> Void) {
        dismiss()
        let view = ThemedConfirmationView(
            iconName: "mic.fill",
            title: "Switch microphone?",
            message: message(offered: offered, current: current),
            secondary: (label: "KEEP CURRENT", action: {
                dismiss()
                onKeep()
            }),
            acknowledgeLabel: "SWITCH"
        ) {
            dismiss()
            showRecorder()
            onSwitch()
        }
        panel = FloatingNotice.show(view)
    }

    static func dismiss() {
        guard let closing = panel else { return }
        panel = nil
        FloatingNotice.close(closing)
    }
}
#endif

/// Brings DoublEnder and its recorder forward, from a floating notice: the
/// input picker, RECORD and STOP are all on the faceplate. Out of the Dock
/// too, if the guest minimized it, which `makeKeyAndOrderFront` alone won't do.
private func showRecorder() {
    NSApp.activate(ignoringOtherApps: true)
    NSApp.windows.lazy.compactMap { $0 as? FaceplateWindow }.first?.bringToFront()
}

/// Tells a guest that a take has gone without a voice. A guest recording a call
/// has the call in front and the app behind it, so this floats above every app,
/// on every Space and over a full-screen call. It takes nothing from the call:
/// the app doesn't activate and the keyboard stays where it is, so a guest mid-
/// sentence in another window loses nothing. It isn't modal, and it has no sound,
/// since the mic would record one if it works.
enum NoVoiceAlert {
    private(set) static var panel: NSPanel?

    static func present(heardEarlier: Bool) {
        dismiss()
        let view = ThemedConfirmationView(
            iconName: "mic.slash.fill",
            title: "DoublEnder",
            message: message(heardEarlier: heardEarlier),
            secondary: (label: "OPEN DOUBLENDER", action: {
                dismiss()
                showRecorder()
            })
        ) {
            dismiss()
        }
        panel = FloatingNotice.show(view)
    }

    /// Nothing happens if it isn't up. Called from its own buttons, so the panel
    /// outlives the click that closes it.
    static func dismiss() {
        guard let closing = panel else { return }
        panel = nil
        FloatingNotice.close(closing)
    }

    static func message(heardEarlier: Bool) -> String {
        if heardEarlier {
            return "Still recording, but no voice for \(VoiceDetector.warnAfterVoiceSeconds / 60) minutes. "
                + "Check your microphone, or stop if you're finished."
        }
        return "Recording, but no voice heard in \(VoiceDetector.warnBeforeVoiceSeconds / 60) minutes. "
            + "Check that the right microphone is selected and turned up."
    }
}

#if GCS_ENABLED
/// Upload-result confirmation for the DoublEnder Cloud build.
enum UploadConfirmation {
    /// `note` as for `RecordingSavedConfirmation`. `keptLocally` is false when
    /// a successful upload deleted the Desktop copy (`UploadedTake`).
    static func present(success: Bool, fileName: String, note: String? = nil, keptLocally: Bool = true) {
        ThemedConfirmation.present(
            iconName: success ? "checkmark.icloud.fill" : "exclamationmark.icloud.fill",
            title: "DoublEnder Cloud",
            message: UploadedTake.confirmationMessage(success: success, keptLocally: keptLocally),
            fileName: fileName,
            note: note
        )
    }

    /// Exposed for PendingUploadPrompt centreing.
    fileprivate static func centerOnAppScreen(_ window: NSWindow) {
        ThemedConfirmation.centerOnAppScreen(window)
    }
}

// MARK: - Pending-upload launch prompt

/// Shown at launch when a prior session left an upload unfinished. Two
/// choices, themed to match the confirmation/recovery dialogs.
struct PendingUploadView: View {
    let fileName: String
    /// How many takes are waiting, `fileName` the first.
    var count = 1
    let onUpload: () -> Void
    let onSkip: () -> Void

    /// The question, for one take or several. SKIP keeps them for next time.
    static func question(count: Int) -> String {
        count == 1
            ? "A recording wasn't uploaded last session. Upload it now? Skip keeps it for next time."
            : "\(count) recordings weren't uploaded last session. Upload them now? Skip keeps them for next time."
    }

    static func names(first: String, count: Int) -> String {
        count > 1 ? "\(first) and \(count - 1) more" : first
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            icon("arrow.up.circle")
            title("DoublEnder Cloud")
            bodyText(Self.question(count: count))
            fileNameText(Self.names(first: fileName, count: count))
            HStack(spacing: 10) {
                pillButton("UPLOAD") { onUpload() }
                pillButton("SKIP") { onSkip() }
            }
            .padding(.top, 2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 22)
        .frame(width: 380, height: 240)
        // Above the fill, which would take the click itself, so a drag on
        // the dialog's empty area moves it.
        .background(WindowDragArea())
        .background(dlgBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(dlgBorder, lineWidth: 1.5)
        )
        .shadow(color: Color(red: 0xC9/255, green: 0x6A/255, blue: 0x00/255).opacity(0.30), radius: 20)
        .preferredColorScheme(.dark)
    }

    private func icon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(dlgIcon)
            .shadow(color: dlgIcon.opacity(0.60), radius: 8)
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold))
            .tracking(1.8)
            .foregroundColor(dlgAmber)
            .shadow(color: Color(red: 0xF5/255, green: 0xA6/255, blue: 0x23/255).opacity(0.85), radius: 6)
            .shadow(color: Color(red: 0xC8/255, green: 0x78/255, blue: 0x00/255).opacity(0.40), radius: 16)
    }

    private func bodyText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .tracking(0.3)
            .foregroundColor(dlgBodyText)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func fileNameText(_ name: String) -> some View {
        Text(name)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundColor(dlgFilename)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func pillButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .tracking(1.5)
                .foregroundColor(dlgIcon)
                .padding(.horizontal, 18)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 4).fill(dlgFieldBg))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(dlgIcon, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// Presents the pending-upload prompt as a blocking modal and returns
/// `true` if the user chose Upload, `false` if Skip. Call on the main actor.
enum PendingUploadPrompt {
    static func present(fileName: String, count: Int = 1) -> Bool {
        var choseUpload = false
        let window = UploadConfirmationWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = PendingUploadView(
            fileName: fileName,
            count: count,
            onUpload: { [weak window] in
                choseUpload = true
                NSApp.stopModal()
                window?.orderOut(nil)
            },
            onSkip: { [weak window] in
                choseUpload = false
                NSApp.stopModal()
                window?.orderOut(nil)
            }
        )
        window.contentViewController = NSHostingController(rootView: view)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.level = .modalPanel
        UploadConfirmation.centerOnAppScreen(window)

        ModalGate.run {
            window.makeKeyAndOrderFront(nil)
            NSApp.runModal(for: window)
        }
        return choseUpload
    }
}
#endif
