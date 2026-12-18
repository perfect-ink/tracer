import SwiftUI
import VoltaNative

/// Shown after picking a file for Import Audio: how to clean up and join the
/// notes before tracing. The choices are remembered for next time, except the
/// gate, which starts from Record mode's.
struct ImportSheet: View {
    let fileName: String
    let start: (ImportSettings) -> Void
    let cancel: () -> Void

    @AppStorage("importLowCutHz") private var lowCut = 80.0
    @AppStorage("importHighCutHz") private var highCut = 20_000.0
    @AppStorage("importLegatoMs") private var legato = 0.0
    @State private var gate: Double

    // The knobs' far ends mean off.
    private static let lowCutOff = 20.0
    private static let highCutOff = 20_000.0
    private static let lowCutSpec = KnobSpec(range: lowCutOff...1000, defaultValue: 80, step: 1,
                                             unitSuffix: " Hz", isLogarithmic: true)
    private static let highCutSpec = KnobSpec(range: 1000...highCutOff, defaultValue: highCutOff, step: 10,
                                              unitSuffix: " Hz", isLogarithmic: true)
    private static let gateSpec = KnobSpec(range: -80...0, defaultValue: -40, step: 1, unitSuffix: " dB")
    private static let legatoSpec = KnobSpec(range: 0...500, defaultValue: 0, step: 5, unitSuffix: " ms")

    init(fileName: String, gateDb: Double, start: @escaping (ImportSettings) -> Void, cancel: @escaping () -> Void) {
        self.fileName = fileName
        self.start = start
        self.cancel = cancel
        _gate = State(initialValue: gateDb)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Import \(fileName)")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("The filters only clean up what Tracer listens to. The audio itself is kept as it is.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                VoltaKnob("Low Cut", spec: Self.lowCutSpec, value: $lowCut)
                    .help("Removes rumble and hum below this. All the way left is off.")
                VoltaKnob("High Cut", spec: Self.highCutSpec, value: $highCut)
                    .help("Removes hiss and sibilance above this. All the way right is off.")
                VoltaKnob("Gate", spec: Self.gateSpec, value: $gate)
                    .help("Quieter sounds than this are ignored")
                VoltaKnob("Legato", spec: Self.legatoSpec, value: $legato)
                    .help("Joins notes separated by gaps up to this long. 0 is off.")
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Import") { start(settings) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .background(Color.voltaCanvas)
        .voltaControls()
    }

    private var settings: ImportSettings {
        ImportSettings(lowCutHz: lowCut <= Self.lowCutOff ? 0 : lowCut,
                       highCutHz: highCut >= Self.highCutOff ? 0 : highCut,
                       gateDb: gate,
                       legatoMs: legato)
    }
}
