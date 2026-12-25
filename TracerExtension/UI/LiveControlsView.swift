import AudioToolbox
import SwiftUI
import VoltaNative

/// Live mode: key and scale, the notes they allow, what to do without a
/// MIDI key held, and the correction knobs.
/// Every control is an AU parameter, so hosts can automate and save them.
struct LiveControlsView: View {
    var parameterTree: ObservableAUParameterGroup
    var live: ObservableAUParameterGroup
    @ObservedObject var midiFallback: ObservableAUParameter
    @ObservedObject var editor: TracerEditor
    @Environment(\.voltaPalette) private var palette

    @MainActor
    init(parameterTree: ObservableAUParameterGroup, editor: TracerEditor) {
        self.parameterTree = parameterTree
        live = parameterTree.live
        midiFallback = live.midiFallback
        self.editor = editor
    }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    KeyScaleControls(parameterTree: parameterTree, editor: editor, showsNotes: false)
                    Menu("Character") {
                        ForEach(LiveCharacter.all) { character in
                            Button(character.name) { apply(character) }
                                .help(character.summary)
                        }
                    }
                    .fixedSize()
                    .help("Set Retune Speed, Humanize and Formant to a starting point")
                    ParameterToggle(param: live.lowLatency)
                        .toggleStyle(.voltaSwitch)
                        .help("For singing through on stage: 5 ms behind instead of 32. The first moment of each note comes out as sung")
                }
                HStack(spacing: 12) {
                    ScaleNoteRow(parameterTree: parameterTree, editor: editor)
                    HStack(spacing: 6) {
                        Text("Without MIDI")
                            .font(.caption)
                            .foregroundStyle(palette.secondary)
                        VoltaSelect("Without MIDI",
                                    options: LiveScaleNames.midiFallbacks.enumerated().map { VoltaOption($1, value: $0) },
                                    selection: Binding(get: { Int(midiFallback.value.rounded()) },
                                                       set: { midiFallback.value = AUValue($0) }))
                            .frame(width: 120)
                    }
                    .help("A key held on Tracer's MIDI input sets the note to sing; this is what happens when none is held")
                }
            }
            ParameterKnob(param: live.retuneSpeed)
            ParameterKnob(param: live.humanize)
            ParameterKnob(param: live.formant)
        }
    }

    private func apply(_ character: LiveCharacter) {
        live.retuneSpeed.value = character.retuneMs
        live.humanize.value = character.humanize
        live.formant.value = character.formant
    }
}
