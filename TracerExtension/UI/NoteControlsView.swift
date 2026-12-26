import SwiftUI
import VoltaNative

/// Character and the knobs for the selected notes, or for the whole take when
/// none are selected (notes captured later get the same settings). Each knob
/// shows the first selected note's value and sets it on every selected note.
struct NoteControlsView: View {
    @ObservedObject var editor: TracerEditor

    private static let percent = KnobSpec(range: 0...1, defaultValue: 0, step: 0.01, displayScale: 100, unitSuffix: "%")
    private static let gain = KnobSpec(range: -24...24, defaultValue: 0, step: 0.5, unitSuffix: " dB", showsSign: true)
    private static let vibrato = KnobSpec(range: 0...2, defaultValue: 1, step: 0.01, displayScale: 100, unitSuffix: "%")
    private static let transition = KnobSpec(range: 0...0.5, defaultValue: TracedNote.defaultTransition, step: 0.005,
                                             displayScale: 1000, unitSuffix: " ms")
    private static let formant = KnobSpec(range: -12...12, defaultValue: 0, step: 0.5, unitSuffix: " st", showsSign: true)

    /// The note whose values the knobs show; for the whole take, a stand-in with its settings.
    private var shown: TracedNote { editor.selectedNotes.first ?? editor.takeStandIn }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                CharacterMenu(current: characterName, offersNone: true) { editor.apply($0?.correction ?? .asSung) }
                    .tooltip(editor.selection.isEmpty
                          ? "Set the knobs beside it for every note, and for notes you capture later"
                          : "Set the knobs beside it for the selected notes")
                noteName
            }
            .frame(width: 200, alignment: .leading)
            knob("Pitch Center", spec: Self.percent, value: shown.centerAmount) { $0.centerAmount = $1 }
            knob("Pitch Drift", spec: Self.percent, value: shown.driftAmount) { $0.driftAmount = $1 }
            knob("Vibrato", spec: Self.vibrato, value: shown.vibratoAmount) { $0.vibratoAmount = $1 }
            knob("Transition", spec: Self.transition, value: shown.transitionSeconds) { $0.transitionSeconds = $1 }
            knob("Formant", spec: Self.formant, value: shown.formantSemitones) { $0.formantSemitones = $1 }
            // Set apart: Character leaves it alone.
            knob("Gain", spec: Self.gain, value: shown.gainDb) { $0.gainDb = $1 }
                .padding(.leading, 16)
        }
    }

    private var characterName: String? {
        let selected = editor.selectedNotes
        let correction = shown.correction
        guard selected.allSatisfy({ $0.correction == correction }) else { return nil }
        return correction == .asSung ? CharacterMenu.none : LiveCharacter.named(for: correction)
    }

    /// Which notes the knobs change.
    private var noteName: some View {
        HStack(spacing: 6) {
            if let first = editor.selectedNotes.first {
                Text(editor.selection.count == 1 ? TracedNote.name(ofPitch: first.pitch) : "\(editor.selection.count) notes")
                    .font(.system(size: 13, weight: .medium))
                if editor.selectionHasDrawing {
                    Button("Reset Drawn Pitch") { editor.resetDrawnPitch() }
                        .buttonStyle(.voltaLink)
                        .tooltip("Put the selected notes back on their traced pitch")
                } else if editor.selection.count == 1, let other = first.otherOctave, other != 0 {
                    octaveChoice(of: first, other: other)
                } else {
                    if editor.selection.count == 1 {
                        Text("Sung \(TracedNote.name(ofPitch: first.center))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    octaveButton("chevron.up", semitones: 12,
                                 help: "It was sung an octave higher than Tracer heard. You hear it at the same pitch")
                    octaveButton("chevron.down", semitones: -12,
                                 help: "It was sung an octave lower than Tracer heard. You hear it at the same pitch")
                }
            } else {
                Text("All notes")
                    .font(.system(size: 13, weight: .medium))
            }
        }
        .lineLimit(1)
    }

    /// For a note that might be an octave off: which of the two it is.
    private func octaveChoice(of note: TracedNote, other: Double) -> some View {
        HStack(spacing: 4) {
            Text("Sung")
            Button(TracedNote.name(of: note.sungNote)) { editor.confirmHeardOctave() }
                .buttonStyle(.voltaLink)
                .tooltip("Tracer heard it right: take the mark off")
            Text("or")
            Button("\(TracedNote.name(of: note.sungNote + Int(other)))?") { editor.moveHeardOctave(bySemitones: other) }
                .buttonStyle(.voltaLink)
                .tooltip("It was sung in this octave. You hear it at the same pitch")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private func octaveButton(_ symbol: String, semitones: Double, help: String) -> some View {
        Button { editor.moveHeardOctave(bySemitones: semitones) } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.voltaHover)
        .tooltip(help)
        .accessibilityLabel(help)
    }

    private func knob(_ label: String, spec: KnobSpec, value: Double,
                      apply: @escaping (inout TracedNote, Double) -> Void) -> some View {
        VoltaKnob(label, spec: spec, value: Binding(
            get: { value },
            set: { newValue in editor.updateNotes(coalescing: label) { apply(&$0, newValue) } }
        ))
    }
}
