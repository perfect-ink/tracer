import AudioToolbox
import SwiftUI
import VoltaNative

/// The whole screen while Live is on: the note being sung, large enough to
/// read from a mic stand, and the correction controls. No recording or editing
/// controls, so nothing here can interrupt a performance.
struct LiveView: View {
    var parameterTree: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    @ObservedObject var editor: TracerEditor
    /// The mode that turning Live off goes back to.
    let editorMode: Int

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                LiveToggle(mode: parameterTree.global.mode, editorMode: editorMode)
                    .fixedSize()
                ParameterToggle(param: parameterTree.live.lowLatency)
                    .toggleStyle(.voltaSwitch)
                    .fixedSize()
                    .tooltip("For singing through on stage: 5 ms behind instead of 32. The first moment of each note comes out as sung")
                VoiceRangeControl(lowest: parameterTree.live.voiceLowest, highest: parameterTree.live.voiceHighest,
                                  rawParameterTree: rawParameterTree, editor: editor)
                Spacer()
            }
            // As tall as the editor's toolbar, so the Live switch stays put.
            .frame(height: 28)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            PitchReadoutView(parameterTree: rawParameterTree, noteSize: 120, frequencySize: 16)
                .frame(maxHeight: .infinity)
            LiveControlsView(parameterTree: parameterTree, editor: editor)
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
        }
    }
}

/// Turns Live on, or back to the mode used before it. It sits in the same place
/// on both screens. Bound to the Mode parameter, so hosts can automate it.
struct LiveToggle: View {
    @ObservedObject var mode: ObservableAUParameter
    let editorMode: Int

    var body: some View {
        Toggle("Live", isOn: Binding(
            get: { TracerMode.isLive(mode) },
            set: { mode.value = AUValue($0 ? TracerMode.live : editorMode) }
        ))
        .toggleStyle(.voltaSwitch)
        .tooltip("Correct the vocal as it's sung")
    }
}

/// Values of the Mode parameter, matching TracerDSPKernel::Mode.
enum TracerMode {
    static let record = 0
    static let play = 1
    static let live = 2

    @MainActor static func index(_ mode: ObservableAUParameter) -> Int { Int(mode.value.rounded()) }
    @MainActor static func isLive(_ mode: ObservableAUParameter) -> Bool { index(mode) == live }
}
