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
    private var isAuto: Bool { Int(scale.value.rounded()) == LiveScaleNames.autoIndex }

    /// What Auto has settled on, such as "G major", or that it's still listening.
    private var autoKeyText: String {
        guard let key = editor.liveAutoKey else { return "Listening for the key" }
        return "\(LiveScaleNames.notes[key.tonic]) \(key.minor ? "minor" : "major")"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    VoltaSelect("Key", options: LiveScaleNames.notes.enumerated().map { VoltaOption($1, value: $0) },
                                selection: indexBinding(key))
                        .frame(width: 72)
                        .disabled(isAuto)
                        .help(isAuto ? "Auto works the key out from the singing" : "")
                    VoltaSelect("Scale", options: LiveScaleNames.scales.enumerated().map { VoltaOption($1, value: $0) },
                                selection: indexBinding(scale))
                        .frame(width: 160)
                    if isAuto {
                        Text(autoKeyText)
                            .font(.caption)
                            .foregroundStyle(palette.secondary)
                            .textSelection(.enabled)
                    }
                    if !editor.notes.isEmpty {
                        Button("Detect") { detectKey() }
                            .help("Set the key and scale from the traced notes")
                    }
                    Menu("Character") {
                        ForEach(LiveCharacter.all) { character in
                            Button(character.name) { apply(character) }
                        }
                    }
                    .fixedSize()
                    .help("Set Retune Speed, Humanize and Formant to a starting point")
                    ParameterToggle(param: live.lowLatency)
                        .toggleStyle(.voltaSwitch)
                        .help("For singing through on stage: 5 ms behind instead of 32. The first moment of each note comes out as sung")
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
        }
    }

    /// The 12 notes, lit where the key and scale allow them. Clicking a note
    /// turns the current scale into a Custom one with that note switched.
    private var noteRow: some View {
        let mask: UInt16?
        if isCustom {
            mask = nil
        } else if isAuto {
            // Light the settled key's notes, or all of them while listening.
            mask = editor.liveAutoKey.map {
                editor.scalePitchClasses(key: $0.tonic, scale: $0.minor ? LiveScaleNames.minorIndex : LiveScaleNames.majorIndex)
            } ?? 0x0FFF
        } else {
            mask = editor.scalePitchClasses(key: Int(key.value.rounded()), scale: Int(scale.value.rounded()))
        }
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
