import SwiftUI
import VoltaNative

/// Where the quantize choices are remembered, shared with the piano roll's
/// Command-drag snapping.
enum QuantizeSettings {
    static let divisionKey = "quantizeDivision"
    static let amountKey = "quantizeAmount"
    static let keepLengthKey = "quantizeKeepLength"
    static let defaultDivision = 16
}

/// The Quantize bar: grid size, how far to move, and whether notes keep their length.
struct QuantizeView: View {
    @ObservedObject var editor: TracerEditor
    let close: () -> Void

    @AppStorage(QuantizeSettings.divisionKey) private var division = QuantizeSettings.defaultDivision
    @AppStorage(QuantizeSettings.amountKey) private var amount = 1.0
    @AppStorage(QuantizeSettings.keepLengthKey) private var keepLength = false

    private static let amountSpec = KnobSpec(range: 0...1, defaultValue: 1, step: 0.01, displayScale: 100, unitSuffix: "%")

    var body: some View {
        EditBarLayout(editor: editor, verb: "Quantize") {
            editor.quantize(division: division, amount: amount, keepLength: keepLength)
        } close: {
            close()
        } controls: {
            VoltaSegmentedControl("Grid", options: TracerEditor.quantizeDivisions.map { VoltaOption("1/\($0)", value: $0) },
                                  selection: $division)
                .tooltip("Grid size at the host tempo. Command-drag a note to snap it to this grid too.")
            VoltaKnob("Amount", spec: Self.amountSpec, value: $amount)
                .tooltip("How far each start moves towards its grid line")
            Toggle("Keep note lengths", isOn: $keepLength)
                .toggleStyle(.voltaSwitch)
                .font(.system(size: 12))
                .fixedSize()
                .tooltip("Move each note's end with its start. Off keeps the ends and stretches the notes.")
        }
    }
}
