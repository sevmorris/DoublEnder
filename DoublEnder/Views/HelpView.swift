import SwiftUI

// Warm amber palette — matches ContentView / CloudContentView so the help
// window reads as part of the same product, not a generic system document.
/// Near-black warm background (#0D0800) — same as the chassis screen.
private let helpSurface   = Color(red: 0x0D/255, green: 0x08/255, blue: 0x00/255)
/// Warm off-white body text (#F0E0C0) — readable on the dark warm surface.
private let helpText      = Color(red: 0xF0/255, green: 0xE0/255, blue: 0xC0/255)
/// Warm amber (#FFD580) — section headings, matches clock-digit colour.
private let helpAccent    = Color(red: 0xFF/255, green: 0xD5/255, blue: 0x80/255)
/// Muted amber-tinted off-white for subtitle / definition detail.
private let helpSecondary = Color(red: 0xE8/255, green: 0xD8/255, blue: 0xC0/255).opacity(0.55)

struct HelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header

                section("Overview") {
                    #if GCS_ENABLED
                    text("""
                    DoublEnder Cloud is a minimal audio recorder for macOS. Pick your \
                    microphone, hit record, and your file is saved to your Desktop and \
                    uploaded to your producer's cloud bucket automatically.
                    """)
                    text("""
                    Designed for podcast guests who shouldn't need to know anything about \
                    audio — or how the file gets to their producer. No accounts, no \
                    file-sharing services, no manual upload step.
                    """)
                    #else
                    text("""
                    DoublEnder is a minimal audio recorder for macOS. Pick your microphone, \
                    hit record, and get an AAC file on your Desktop. That's the whole app.
                    """)
                    text("""
                    Designed for podcast guests who shouldn't need to know anything about \
                    audio. No setup, no account, no cloud. Record your side of the \
                    conversation and send the file back to your host.
                    """)
                    #endif
                }

                dividerRow

                section("Permissions") {
                    text("""
                    The first time DoublEnder opens, macOS asks for two things: \
                    microphone access, so it can record, and access to your Desktop, \
                    where it saves recordings and looks for any left by a crash. \
                    Click Allow for both. If you denied one by accident, turn \
                    DoublEnder back on in System Settings → Privacy & Security → \
                    Microphone, or → Files and Folders for the Desktop.
                    """)
                }

                dividerRow

                section("Quick Start") {
                    #if GCS_ENABLED
                    steps([
                        "Click the mic icon (left) to pick your input device. When you speak, the level meter lights up so you can see audio is coming in.",
                        "Click the RECORD button. DoublEnder asks who is recording: type your name and click Start Recording. Your name becomes the file's name, and DoublEnder remembers it for next time.",
                        "The timer counts up, the button fills deep orange-red, and the red LED marked RECORDING lights up.",
                        "Click the button again to stop. Your file saves to the Desktop and uploads automatically. The blue LED marked CLOUD indicates when the cloud connection is ready.",
                        "A confirmation dialog appears when the upload finishes. Once your producer's storage confirms the recording arrived intact, it is removed from your Desktop."
                    ])
                    #else
                    steps([
                        "Click the mic icon (left) to pick your input device. When you speak, the level meter lights up so you can see audio is coming in.",
                        "Click the RECORD button to start. The timer counts up, the button fills deep orange-red, and the red LED marked RECORDING lights up.",
                        "Click the button again to stop. Your file is saved to the Desktop.",
                        "A confirmation dialog appears with the saved filename. If notifications are enabled, a banner also offers Reveal in Finder."
                    ])
                    #endif
                }

                dividerRow

                section("Audio Processing") {
                    text("""
                    DoublEnder does no audio processing. What the mic captures is what \
                    hits the file — no compressor, no limiter, no noise gate, no EQ. \
                    Audio flows from the capture device straight into the writer with \
                    only the unavoidable AAC encode (when recording m4a) in between.
                    """)
                    text("""
                    The level meter is a visual activity indicator — it lights up when \
                    audio is coming in so you know the mic is working. DoublEnder has \
                    no gain control; adjust levels on your mic or in System Settings \
                    if you need to.
                    """)
                }

                dividerRow

                section("Settings") {
                    text("""
                    Tap the gear icon (right of the level meter) to open settings. \
                    The gear is disabled while recording — you can't change settings \
                    mid-session.
                    """)
                    #if GCS_ENABLED
                    definition("Filename", "Override the prefix on saved files. A timestamp suffix is always appended automatically. With cloud upload on, files take the name you give when you start recording instead, so the field is greyed out until you switch cloud upload off. Resets each time DoublEnder opens.")
                    #else
                    definition("Filename", "Override the prefix on saved files. A timestamp suffix is always appended automatically. Resets each time DoublEnder opens.")
                    #endif
                    definition("Notes", "Optional text written into the recording as description metadata. View it in Finder → Get Info → More Info. Not stored in WAV files, and not kept after DoublEnder quits.")
                    definition("Format", "Choose AAC / M4A (256 kbps, smaller) or WAV (24-bit PCM, uncompressed). Defaults to AAC, and DoublEnder remembers your choice.")
                    #if GCS_ENABLED
                    definition("Mode", "Switch between Regular Host (keeps DoublEnder Cloud installed and automatically up to date) and One-Time Guest (installs no update by itself, says when a newer version is out, and offers to uninstall when you quit).")
                    #endif
                }

                dividerRow

                section("Output File") {
                    #if GCS_ENABLED
                    text("""
                    Recordings are saved to your Desktop under the name you give \
                    when you start recording, as .m4a — AAC audio, 256 kbps, mono. \
                    With cloud upload off, they're named DoublEnder_<date>.m4a, \
                    with the prefix you set under Filename. If you pick WAV in \
                    settings, the file is saved as .wav (24-bit PCM, \
                    uncompressed) instead.
                    """)
                    #else
                    text("""
                    Recordings are saved to your Desktop as \
                    DoublEnder_<date>.m4a — AAC audio, 256 kbps, mono. If you \
                    pick WAV in settings, the file is saved as .wav (24-bit \
                    PCM, uncompressed) instead. The prefix follows whatever \
                    you set under Filename.
                    """)
                    #endif
                    text("""
                    When a recording finishes, a confirmation dialog appears with \
                    the saved filename. If notifications are enabled, a system \
                    banner also appears with a Reveal in Finder action.
                    """)
                    text("""
                    The file is ready to send as-is. It plays in QuickTime Player \
                    and any podcast editing app.
                    """)
                }

                dividerRow

                section("While You Record") {
                    definition("No voice heard", "If two minutes of a recording go by with no voice in it, or ten minutes after the last one, a pop-up appears over your other apps. Check that the right microphone is selected and isn't muted, or stop if you're finished; OPEN DOUBLENDER brings the recorder forward. The recording carries on either way, and the pop-up goes away when DoublEnder hears a voice again. If a recording ends without a voice in it, its confirmation says so.")
                    definition("Microphone disconnected", "If your microphone disconnects while you record, DoublEnder stops and saves the recording, switches to another input and tells you which. If it disconnects between recordings, DoublEnder switches and tells you the same way. Check the input before you record again.")
                    definition("Switch to a USB input?", "When a USB audio device is connected, DoublEnder offers to switch to it, and names the microphone it is recording from now. Switch if your microphone is that device, or is connected through it; otherwise keep the one you're on.")
                    definition("Which microphone?", "When you open DoublEnder with three or more microphones connected, or with your laptop closed and more than one to choose from, it asks which one to record from. The one it started on is selected; choose another, or keep it. A Bluetooth headset is marked: it records at phone-call quality.")
                }

                #if GCS_ENABLED
                dividerRow

                section("Cloud Upload") {
                    text("""
                    Every recording uploads automatically to your producer's bucket \
                    after saving. A progress indicator runs during the upload and a \
                    confirmation dialog appears when it finishes.
                    """)
                    definition("Connection status", "The blue LED marked CLOUD indicates cloud readiness: solid blue when the network is reachable and the embedded credential is present, off otherwise. You can still record offline: the file is saved to the Desktop, and the upload is tried a few more times. If it still fails, tap RETRY UPLOAD on the recorder once you're back online. While DoublEnder stays open, it also tries again by itself, up to three times, when the connection comes back after dropping, once you've closed the \"Upload failed\" message. That includes recordings you put off with LATER.")
                    definition("Your copy", "Your file is saved to the Desktop first, then uploaded. Once your producer's storage confirms it arrived intact, DoublEnder deletes it from the Desktop, and the confirmation says \"Uploaded, and removed from this Mac.\" A recording that didn't upload, or that you put off with LATER, stays. With cloud upload off, nothing is uploaded and every recording stays.")
                    definition("Pending uploads", "If an upload fails or is interrupted (network drop, app quit, retries exhausted), the next launch offers to retry it. The original file always stays on your Desktop until the upload succeeds.")
                    definition("Session status", "While DoublEnder Cloud is open, your producer's dashboard shows how the session is going, including before you record, so a wrong microphone can be caught in time. It goes quiet after an hour with nothing happening. The dashboard shows the name you entered (before you record, the one last entered on this Mac), whether you're recording or uploading, how far an upload has got and whether it succeeded, how many recordings are still waiting to upload, the app version, your Mac's model and macOS version, what kind of microphone you use and its audio format, the other microphones DoublEnder could record from, how loud it is (as numbers, never the sound), whether a voice is being picked up, and how your last take ended. It never gets your audio, your Mac's or account's name, your file names, or the name of a Bluetooth headset or iPhone, unless you choose to send your diagnostic log. Your producer can also be emailed when something goes wrong, with your name and the problem. Switching cloud features off stops all of it.")
                    definition("Reminded to record", "If your producer sees on the dashboard that you haven't started recording, they can send a reminder. It appears over your other apps within about 5 seconds, with no sound and without taking over your keyboard. RECORD brings DoublEnder forward and starts a take the usual way, asking for your name first; NOT YET closes it. Your producer sees which you chose, and when you start recording. Nothing records until you do.")
                    definition("Microphone suggested by your producer", "If your producer sees on the dashboard that another microphone connected to your Mac would be better, they can suggest it while you're ready to record. It appears over your other apps within about 5 seconds, naming that microphone and the one you're on. SWITCH brings DoublEnder forward and records from it, the same as choosing it yourself; KEEP CURRENT closes it. Your producer sees which you chose. Nothing changes unless you click SWITCH, and never during a take.")
                    definition("Retried by your producer","If an upload fails and RETRY UPLOAD is on the recorder, your producer can press it for you from the dashboard. Once you choose LATER, your producer can't.")
                    definition("Diagnostic log", "Your producer can ask for DoublEnder's diagnostic log. Nothing is sent unless you click SEND. The log lists what the app has done since you opened it, and can include your file names and the names of your devices, never your audio. Your producer's dashboard deletes it after 30 days.")
                    definition("Stopped by your producer", "If a recording is left running, your producer can stop it from the dashboard, within about 5 seconds. It's the same as pressing STOP: the file is saved and uploaded, and the confirmation tells you it happened.")
                }
                #endif

                dividerRow

                section("Recovery & Quit Protection") {
                    text("""
                    DoublEnder won't let you lose a recording by mistake.
                    """)
                    definition("Quitting mid-record", "Pressing ⌘Q or ⌘W, or the close button at the top left of the faceplate, while recording shows a confirmation. Choose Stop & Save to finalize the file, Quit Without Saving to discard it, or Cancel to keep going.")
                    definition("Crash recovery", "If the app exits unexpectedly while a recording is in progress, an AAC recording is kept up to about two seconds before it stopped, and the next launch recovers it. For a WAV recording, the next launch offers to recover the audio as a WAV file or delete it. If the original recording finalized cleanly before the crash, a Keep Saved option appears instead so the intact file is left untouched.")
                }

                dividerRow

                section("Updates & Guest Cleanup") {
                    text("""
                    Choose DoublEnder → Check for Updates… from the app menu to \
                    look for a new version. In Regular Host mode, DoublEnder also \
                    performs a quiet check at launch and while open. Update and \
                    Relaunch installs the new version and reopens the app; if a \
                    recording is under way, it waits for the recording to finish.
                    """)
                    #if GCS_ENABLED
                    text("""
                    In One-Time Guest mode, DoublEnder Cloud installs no update by \
                    itself, but if you keep it and a newer version comes out, it \
                    says so when it opens. When you quit after your \
                    recording has uploaded, it offers to move itself to the Trash \
                    (or eject its disk image) so nothing is left behind on your Mac. \
                    Your recordings on the Desktop are always kept. If you'd like to \
                    keep a simple recorder for your own use, choose Uninstall & Get \
                    DoublEnder when quitting, or Help → Get DoublEnder (Local Recorder) \
                    at any time.
                    """)
                    #endif
                }

                dividerRow

                VStack(alignment: .leading, spacing: 6) {
                    Text("If DoublEnder saves you time, consider buying me a coffee.")
                        .foregroundColor(helpText)
                        .fixedSize(horizontal: false, vertical: true)
                    Link("ko-fi.com/sevmo", destination: URL(string: "https://ko-fi.com/sevmo")!)
                        .font(.body)
                        .foregroundColor(helpAccent)
                }

                Spacer()
            }
            .padding(30)
        }
        .frame(width: 520, height: 640)
        .background(helpSurface)
        .preferredColorScheme(.dark)  // M11: match the rest of the app's dark palette
    }

    // MARK: - Components

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            #if GCS_ENABLED
            Text("DoublEnder Cloud Help")
                .font(.largeTitle.bold())
                .foregroundColor(helpText)
            Text("Cloud-Connected Audio Recorder for macOS")
                .font(.title3)
                .foregroundColor(helpSecondary)
            #else
            Text("DoublEnder Help")
                .font(.largeTitle.bold())
                .foregroundColor(helpText)
            Text("Simple Audio Recorder for macOS")
                .font(.title3)
                .foregroundColor(helpSecondary)
            #endif
        }
    }

    private var dividerRow: some View {
        Divider()
            .padding(.vertical, 4)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.title2.bold())
                .foregroundColor(helpAccent)
            content()
        }
    }

    private func text(_ string: String) -> some View {
        Text(string)
            .foregroundColor(helpText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func steps(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(index + 1).")
                        .font(.body.bold())
                        .foregroundColor(helpAccent)
                        .frame(width: 20, alignment: .trailing)
                    Text(item)
                        .foregroundColor(helpText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func definition(_ term: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(term)
                .font(.body.bold())
                .foregroundColor(helpText)
            Text(detail)
                .foregroundColor(helpSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 4)
    }
}

#Preview {
    HelpView()
}
