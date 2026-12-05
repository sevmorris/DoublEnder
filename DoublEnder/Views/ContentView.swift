import SwiftUI

// MARK: - ContentView (Local build)

struct ContentView: View {
    @ObservedObject private var viewModel = RecorderViewModel.shared
    @State private var isStopping = false
    @StateObject private var popovers = FaceplatePopoverManager()

    private var isRecordingState: Bool {
        if case .recording = viewModel.state { return true }
        return false
    }

    var body: some View {
        ZStack {
            FaceplateViewportBackground()
                .padding(FaceplateDesign.viewportInsets)

            content
                .padding(FaceplateDesign.viewportInsets)

            Image("de_faceplate")
                .resizable()
                .frame(width: FaceplateDesign.windowSize.width, height: FaceplateDesign.windowSize.height)
                .allowsHitTesting(false)

            FaceplateScreenGlow()

            Image(isRecordingState ? "de_red-led_on" : "de_red-led_off")
                .resizable()
                .scaledToFit()
                .frame(width: FaceplateDesign.ledSize, height: FaceplateDesign.ledSize)
                .position(FaceplateDesign.redLEDPosition)
                .allowsHitTesting(isRecordingState)
                .help(isRecordingState ? "Recording in progress" : "")

            FaceplateWindowControls()
        }
        .frame(width: FaceplateDesign.windowSize.width, height: FaceplateDesign.windowSize.height)
        .background(WindowDragArea())
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case .selectingMic, .ready, .recording:
            RecorderMainPanel(viewModel: viewModel, popovers: popovers, isStopping: $isStopping)
        case .error(let message):
            FaceplateErrorView(message: message, onRetry: { viewModel.reset() })
        }
    }
}
