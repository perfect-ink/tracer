import SwiftUI
import VoltaNative

struct ContentView: View {
    @StateObject private var harness = AudioEngineHarness()

    var body: some View {
        VStack(spacing: 0) {
            transportBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            VoltaDivider()
            if let pluginView = harness.pluginView {
                PluginViewHost(controller: pluginView)
            } else {
                VoltaSpinner()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .voltaControls()
        .task { await harness.load() }
    }

    private var transportBar: some View {
        HStack(spacing: 10) {
            Button {
                Task { await harness.record() }
            } label: {
                Label("Record", systemImage: "record.circle")
            }
            .disabled(harness.transportState != .stopped)
            .help("Record the mic from the top. Use headphones to hear playback.")

            Button {
                Task { await harness.play() }
            } label: {
                Label("Play", systemImage: "play.fill")
            }
            .disabled(harness.transportState != .stopped || harness.recordedLength == 0)
            .help("Play the edited recording in a loop")

            Button {
                harness.stopTransport()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.voltaProminent)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(harness.transportState == .stopped)

            Spacer()

            if let lastError = harness.lastError {
                Text(lastError)
                    .foregroundStyle(.red)
                    .font(.caption)
            } else {
                Text("Also a system MIDI source named \u{201C}Tracer\u{201D}.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Shows the Audio Unit's own editor view inside the app.
private struct PluginViewHost: NSViewControllerRepresentable {
    let controller: NSViewController

    func makeNSViewController(context: Context) -> NSViewController { controller }
    func updateNSViewController(_ controller: NSViewController, context: Context) {}
}
