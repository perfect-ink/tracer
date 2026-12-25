import SwiftUI
import VoltaNative

/// Knobs for the selected notes. Each knob shows the first selected note's
/// value and sets it on every selected note.
struct NoteControlsView: View {
    @ObservedObject var editor: TracerEditor

    private static let percent = KnobSpec(range: 0...1, defaultValue: 0, step: 0.01, displayScale: 100, unitSuffix: "%")
    private static let gain = KnobSpec(range: -24...12, defaultValue: 0, step: 0.5, unitSuffix: " dB", showsSign: true)
    private static let vibrato = KnobSpec(range: 0...2, defaultValue: 1, step: 0.01, displayScale: 100, unitSuffix: "%")
    private static let transition = KnobSpec(range: 0...0.5, defaultValue: TracedNote.defaultTransition, step: 0.005,
                                             displayScale: 1000, unitSuffix: " ms")
    private static let formant = KnobSpec(range: -12...12, defaultValue: 0, step: 0.5, unitSuffix: " st", showsSign: true)

    var body: some View {
        HStack(spacing: 16) {
            characterMenu
            noteKnobs
        }
    }

    /// Presets for how much correction the notes get, the same ones Live mode offers.
    private var characterMenu: some View {
        Menu("Character") {
            ForEach(LiveCharacter.all) { character in
                Button(character.name) { editor.apply(character) }
                    .help(character.summary)
            }
        }
        .fixedSize()
        .disabled(editor.notes.isEmpty)
        .help(editor.selection.isEmpty ? "Set how much correction all notes get" : "Set how much correction the selected notes get")
    }

    @ViewBuilder
    private var noteKnobs: some View {
        if let first = editor.selectedNotes.first {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(editor.selection.count == 1 ? TracedNote.name(ofPitch: first.pitch) : "\(editor.selection.count) notes")
                        .font(.system(size: 13, weight: .medium))
                    Text(String(format: "Sung %@", TracedNote.name(ofPitch: first.center)))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if editor.selectionHasDrawing {
                        // Under the name, so the knob row stays narrow enough for small windows.
                        Button("Reset Drawn Pitch") { editor.resetDrawnPitch() }
                            .buttonStyle(.voltaLink)
                            .help("Put the selected notes back on their traced pitch")
                            .padding(.top, 4)
                    }
                }
                .frame(width: 120, alignment: .leading)
                knob("Pitch Center", spec: Self.percent, value: first.centerAmount) { $0.centerAmount = $1 }
                knob("Pitch Drift", spec: Self.percent, value: first.driftAmount) { $0.driftAmount = $1 }
                knob("Vibrato", spec: Self.vibrato, value: first.vibratoAmount) { $0.vibratoAmount = $1 }
                knob("Transition", spec: Self.transition, value: first.transitionSeconds) { $0.transitionSeconds = $1 }
                knob("Gain", spec: Self.gain, value: first.gainDb) { $0.gainDb = $1 }
                knob("Formant", spec: Self.formant, value: first.formantSemitones) { $0.formantSemitones = $1 }
            }
        } else {
            Text("Select notes to adjust them. Drag to move, drag an edge to stretch, double-click to split.")
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
        }
    }

    private func knob(_ label: String, spec: KnobSpec, value: Double,
                      apply: @escaping (inout TracedNote, Double) -> Void) -> some View {
        VoltaKnob(label, spec: spec, value: Binding(
            get: { value },
            set: { newValue in editor.updateSelected(coalescing: label) { apply(&$0, newValue) } }
        ))
    }
}
