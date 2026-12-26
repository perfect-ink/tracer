import AudioToolbox
import Combine
import SwiftUI
import VoltaNative

/*
 The key and scale shared by Live mode and Snap to Key: the Key and Scale
 selects, what Auto has settled on or which key the chosen Custom notes
 make, and Detect. The 12-note row is ScaleNoteRow, below.
 Every control is an AU parameter, so hosts can automate and save them.
 */
struct KeyScaleControls: View {
    @ObservedObject var key: ObservableAUParameter
    @ObservedObject var scale: ObservableAUParameter
    var scaleNotes: ObservableAUParameterGroup
    @ObservedObject var editor: TracerEditor
    /// Whether Auto goes by the traced notes until it has heard a key, as Snap to Key does.
    private let usesNotesKey: Bool

    @MainActor
    init(parameterTree: ObservableAUParameterGroup, editor: TracerEditor, usesNotesKey: Bool = false) {
        key = parameterTree.live.key
        scale = parameterTree.live.scale
        scaleNotes = parameterTree.live.scaleNotes
        self.editor = editor
        self.usesNotesKey = usesNotesKey
    }

    private var isAuto: Bool { Int(scale.value.rounded()) == LiveScaleNames.autoIndex }

    var body: some View {
        HStack(spacing: 8) {
            VoltaSelect("Key", options: LiveScaleNames.notes.enumerated().map { VoltaOption($1, value: $0) },
                        selection: indexBinding(key))
                .frame(width: 72)
                .disabled(isAuto)
                .tooltip(isAuto ? "Auto works the key out from the singing" : "")
            VoltaSelect("Scale", options: LiveScaleNames.scales.enumerated().map { VoltaOption($1, value: $0) },
                        selection: indexBinding(scale))
                .frame(width: 160)
            KeyNameText(scale: scale, scaleNotes: scaleNotes, editor: editor, usesNotesKey: usesNotesKey)
            if !editor.notes.isEmpty {
                Button("Detect") { detectKey() }
                    .fixedSize()
                    .tooltip("Set the key and scale from the traced notes")
            }
        }
    }

    private func detectKey() {
        guard let detected = editor.detectedKey() else { return }
        key.value = AUValue(detected.tonic)
        scale.value = AUValue(detected.minor ? LiveScaleNames.minorIndex : LiveScaleNames.majorIndex)
    }

    private func indexBinding(_ param: ObservableAUParameter) -> Binding<Int> {
        Binding(get: { Int(param.value.rounded()) }, set: { param.value = AUValue($0) })
    }
}

/// Under Auto, the key it has settled on; under Custom, the key the chosen
/// notes make (or the keys that hold them). Nothing otherwise.
private struct KeyNameText: View {
    @ObservedObject var scale: ObservableAUParameter
    var scaleNotes: ObservableAUParameterGroup
    @ObservedObject var editor: TracerEditor
    let usesNotesKey: Bool
    @Environment(\.voltaPalette) private var palette
    /// The chosen Custom notes (bit 0 = C), kept current as they're clicked.
    @State private var customMask: UInt16

    @MainActor
    init(scale: ObservableAUParameter, scaleNotes: ObservableAUParameterGroup, editor: TracerEditor, usesNotesKey: Bool) {
        self.scale = scale
        self.scaleNotes = scaleNotes
        self.editor = editor
        self.usesNotesKey = usesNotesKey
        // Read here, not in onAppear: with no name to show there's no view to appear.
        _customMask = State(initialValue: Self.mask(of: scaleNotes))
    }

    @MainActor
    private static func noteParams(of scaleNotes: ObservableAUParameterGroup) -> [ObservableAUParameter] {
        (0..<12).map { scaleNotes.children[LiveScaleNames.noteIdentifier($0)] as! ObservableAUParameter }
    }

    @MainActor
    private static func mask(of scaleNotes: ObservableAUParameterGroup) -> UInt16 {
        noteParams(of: scaleNotes).enumerated().reduce(0) { $1.element.value >= 0.5 ? $0 | 1 << $1.offset : $0 }
    }

    private var text: String? {
        let index = Int(scale.value.rounded())
        if index == LiveScaleNames.autoIndex {
            return editor.autoKey(orNotes: usesNotesKey).map { "\(LiveScaleNames.notes[$0.tonic]) \($0.minor ? "minor" : "major")" }
                ?? "Listening for the key"
        }
        if index == LiveScaleNames.customIndex {
            return editor.keyName(forNotes: customMask)
        }
        return nil
    }

    var body: some View {
        Group {
            if let text {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .tooltip(text)
            }
        }
        .onReceive(Publishers.MergeMany(Self.noteParams(of: scaleNotes).map { $0.objectWillChange })) { _ in
            // objectWillChange fires before the value changes.
            DispatchQueue.main.async { customMask = Self.mask(of: scaleNotes) }
        }
    }
}

/// The 12 notes, lit where the key and scale allow them. Clicking a note
/// turns the current scale into a Custom one with that note switched.
struct ScaleNoteRow: View {
    @ObservedObject var key: ObservableAUParameter
    @ObservedObject var scale: ObservableAUParameter
    var scaleNotes: ObservableAUParameterGroup
    @ObservedObject var editor: TracerEditor
    /// As in KeyScaleControls.
    private let usesNotesKey: Bool

    @MainActor
    init(parameterTree: ObservableAUParameterGroup, editor: TracerEditor, usesNotesKey: Bool = false) {
        key = parameterTree.live.key
        scale = parameterTree.live.scale
        scaleNotes = parameterTree.live.scaleNotes
        self.editor = editor
        self.usesNotesKey = usesNotesKey
    }

    private var isCustom: Bool { Int(scale.value.rounded()) == LiveScaleNames.customIndex }
    private var isAuto: Bool { Int(scale.value.rounded()) == LiveScaleNames.autoIndex }

    var body: some View {
        let mask: UInt16?
        if isCustom {
            mask = nil
        } else if isAuto {
            // Light the settled key's notes, or all of them while listening.
            mask = editor.autoKey(orNotes: usesNotesKey).map {
                editor.scalePitchClasses(key: $0.tonic, scale: $0.minor ? LiveScaleNames.minorIndex : LiveScaleNames.majorIndex)
            } ?? 0x0FFF
        } else {
            mask = editor.scalePitchClasses(key: Int(key.value.rounded()), scale: Int(scale.value.rounded()))
        }
        return HStack(spacing: 2) {
            ForEach(0..<12, id: \.self) { pitchClass in
                ScaleNoteButton(param: param(pitchClass),
                                title: LiveScaleNames.notes[pitchClass],
                                presetOn: mask.map { $0 & (1 << pitchClass) != 0 }) {
                    toggle(pitchClass, presetMask: mask)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Scale notes")
        .tooltip("Click notes to choose your own: Tracer names the key they make")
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
        .tooltip(isOn ? "\(title) is in the scale" : "\(title) is left out")
    }
}
