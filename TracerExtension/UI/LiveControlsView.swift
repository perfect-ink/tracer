import AudioToolbox
import SwiftUI
import VoltaNative

/// Live mode: key and scale, the notes they allow, what to do without a
/// MIDI key held, and the correction knobs.
/// Every control is an AU parameter, so hosts can automate and save them.
struct LiveControlsView: View {
    var live: ObservableAUParameterGroup
    @ObservedObject var key: ObservableAUParameter
    @ObservedObject var scale: ObservableAUParameter
    @ObservedObject var midiFallback: ObservableAUParameter
    @ObservedObject var editor: TracerEditor
    @Environment(\.voltaPalette) private var palette

    @MainActor
    init(parameterTree: ObservableAUParameterGroup, editor: TracerEditor) {
        live = parameterTree.live
        key = live.key
        scale = live.scale
        midiFallback = live.midiFallback
        self.editor = editor
    }

    private var scaleNotes: ObservableAUParameterGroup { live.scaleNotes }
    private var isCustom: Bool { Int(scale.value.rounded()) == LiveScaleNames.customIndex }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    VoltaSelect("Key", options: LiveScaleNames.notes.enumerated().map { VoltaOption($1, value: $0) },
                                selection: indexBinding(key))
                        .frame(width: 72)
                    VoltaSelect("Scale", options: LiveScaleNames.scales.enumerated().map { VoltaOption($1, value: $0) },
                                selection: indexBinding(scale))
                        .frame(width: 160)
                    Button("Detect") { detectKey() }
                        .disabled(editor.notes.isEmpty)
                        .help("Set the key and scale from the traced notes")
                    Menu("Character") {
                        ForEach(LiveCharacter.all) { character in
                            Button(character.name) { apply(character) }
                        }
                    }
                    .fixedSize()
                    .help("Set Retune Speed, Humanize and Formant to a starting point")
                    ParameterToggle(param: live.lowLatency)
                        .toggleStyle(.voltaSwitch)
                        .help("Reacts sooner, but can't follow pitches below about 190 Hz")
                }
                HStack(spacing: 12) {
                    noteRow
                    HStack(spacing: 6) {
                        Text("Without MIDI")
                            .font(.caption)
                            .foregroundStyle(palette.secondary)
                        VoltaSelect("Without MIDI",
                                    options: LiveScaleNames.midiFallbacks.enumerated().map { VoltaOption($1, value: $0) },
                                    selection: indexBinding(midiFallback))
                            .frame(width: 120)
                    }
                    .help("A key held on Tracer's MIDI input sets the note to sing; this is what happens when none is held")
                }
            }
            ParameterKnob(param: live.retuneSpeed)
            ParameterKnob(param: live.humanize)
            ParameterKnob(param: live.formant)
            VoltaDivider().frame(height: 48)
            HarmonyVoiceView(voice: 1, harmony: live.harmony)
            HarmonyVoiceView(voice: 2, harmony: live.harmony)
        }
    }

    /// The 12 notes, lit where the key and scale allow them. Clicking a note
    /// turns the current scale into a Custom one with that note switched.
    private var noteRow: some View {
        let mask = isCustom ? nil : editor.scalePitchClasses(key: Int(key.value.rounded()), scale: Int(scale.value.rounded()))
        return HStack(spacing: 2) {
            ForEach(0..<12, id: \.self) { pitchClass in
                ScaleNoteButton(param: scaleNotes.children[LiveScaleNames.noteIdentifier(pitchClass)] as! ObservableAUParameter,
                                title: LiveScaleNames.notes[pitchClass],
                                presetOn: mask.map { $0 & (1 << pitchClass) != 0 }) {
                    toggle(pitchClass, presetMask: mask)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Scale notes")
    }

    private func detectKey() {
        guard let detected = editor.detectedKey() else { return }
        key.value = AUValue(detected.tonic)
        scale.value = AUValue(detected.minor ? LiveScaleNames.minorIndex : LiveScaleNames.majorIndex)
    }

    private func apply(_ character: LiveCharacter) {
        live.retuneSpeed.value = character.retuneMs
        live.humanize.value = character.humanize
        live.formant.value = character.formant
    }

    private func toggle(_ pitchClass: Int, presetMask: UInt16?) {
        if let presetMask {
            for note in 0..<12 {
                param(note).value = presetMask & (1 << note) != 0 ? 1 : 0
            }
            scale.value = AUValue(LiveScaleNames.customIndex)
        }
        let note = param(pitchClass)
        note.value = note.value >= 0.5 ? 0 : 1
    }

    private func param(_ pitchClass: Int) -> ObservableAUParameter {
        scaleNotes.children[LiveScaleNames.noteIdentifier(pitchClass)] as! ObservableAUParameter
    }

    private func indexBinding(_ param: ObservableAUParameter) -> Binding<Int> {
        Binding(get: { Int(param.value.rounded()) }, set: { param.value = AUValue($0) })
    }
}

/// One note of the scale row: filled with the accent when the note is allowed.
private struct ScaleNoteButton: View {
    @ObservedObject var param: ObservableAUParameter
    let title: String
    /// The preset scale's answer; nil for Custom, which reads the parameter.
    let presetOn: Bool?
    let action: () -> Void

    @Environment(\.voltaAccent) private var accent
    @Environment(\.voltaPalette) private var palette
    @State private var hovering = false

    var body: some View {
        let isOn = presetOn ?? (param.value >= 0.5)
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isOn ? Color.white : (hovering ? palette.text : palette.secondary))
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 4)
                    .fill(isOn ? accent.opacity(hovering ? 0.85 : 1) : palette.text.opacity(hovering ? 0.08 : 0.04)))
                .contentShape(RoundedRectangle(cornerRadius: 4))
                .textSelection(.disabled)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(VoltaDesign.animation, value: hovering)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .help(isOn ? "\(title) is in the scale" : "\(title) is left out")
    }
}

/// One harmony voice: its interval from the sung note, in scale steps, and,
/// once it's on, its level and pan.
private struct HarmonyVoiceView: View {
    @ObservedObject var steps: ObservableAUParameter
    let level: ObservableAUParameter
    let pan: ObservableAUParameter
    let voice: Int

    @MainActor
    init(voice: Int, harmony: ObservableAUParameterGroup) {
        self.voice = voice
        steps = harmony.children["harmony\(voice)Steps"] as! ObservableAUParameter
        level = harmony.children["harmony\(voice)Level"] as! ObservableAUParameter
        pan = harmony.children["harmony\(voice)Pan"] as! ObservableAUParameter
    }

    private var isOn: Bool { Int(steps.value.rounded()) != LiveScaleNames.harmonyOff }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VoltaSelect("Harmony \(voice)",
                        options: LiveScaleNames.harmonySteps.enumerated().map { VoltaOption($1, value: $0) },
                        selection: Binding(get: { Int(steps.value.rounded()) }, set: { steps.value = AUValue($0) }))
                .frame(width: 120)
                .help("A harmony this many notes of the scale above or below the sung note")
            if isOn {
                HStack(spacing: 8) {
                    ParameterKnob(param: level)
                    ParameterKnob(param: pan)
                }
            }
        }
    }
}
