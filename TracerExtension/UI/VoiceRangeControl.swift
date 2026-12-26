import AudioToolbox
import Combine
import SwiftUI
import VoltaNative

/// Live mode's voice range: one of the usual ones, chosen notes, or one Tracer
/// learns from the captured notes or by listening to the singer.
struct VoiceRangeControl: View {
    @ObservedObject var lowest: ObservableAUParameter
    @ObservedObject var highest: ObservableAUParameter
    let rawParameterTree: AUParameterTree
    @ObservedObject var editor: TracerEditor
    @Environment(\.voltaPalette) private var palette

    /// Set while learning from the singer, with the range to go back to.
    @State private var listening: (listener: VoiceRangeListener, before: VoiceRange)?
    private let timer = Timer.publish(every: 1.0 / 20.0, on: .main, in: .common).autoconnect()

    private static let noteOptions = (VoiceRange.any.lowest...VoiceRange.any.highest).map {
        VoltaOption(TracedNote.name(of: $0), value: $0)
    }

    private var range: VoiceRange {
        VoiceRange(lowest: Int(lowest.value.rounded()), highest: Int(highest.value.rounded()))
    }

    private func set(_ range: VoiceRange) {
        lowest.value = AUValue(range.lowest)
        highest.value = AUValue(range.highest)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("Voice")
                .font(.caption)
                .foregroundStyle(palette.secondary)
            if let listening {
                Text(listening.listener.range?.notes ?? "Sing your lowest and highest notes")
                    .font(.system(size: 12))
                Button("Done") { finish(with: listening.listener.range) }
                    .buttonStyle(.voltaLink)
                    .disabled(listening.listener.range == nil)
                Button("Cancel") { finish(with: nil) }
                    .buttonStyle(.voltaLink)
            } else {
                choice
            }
        }
        .lineLimit(1)
        .fixedSize()
        .tooltip("Tells Live roughly how low and high the singer goes, so it hears fewer notes in the wrong octave. A range that doesn't fit the voice makes it worse; Any is safe")
        .onReceive(timer) { _ in listen() }
        .onDisappear { if listening != nil { finish(with: nil) } }
    }

    @ViewBuilder
    private var choice: some View {
        let learned = VoiceRange.learned(from: editor.notes)
        Menu(range.name) {
            item("Any", .any)
            ForEach(VoiceRange.named, id: \.name) { item("\($0.name)  \($0.range.notes)", $0.range) }
            Divider()
            Button("Learn from Captured Notes") { learned.map(set) }
                .disabled(learned == nil)
            Button("Learn While I Sing") { startListening() }
        }
        .frame(width: 110, alignment: .leading)
        if range == .any {
            if let learned {
                Button("Learn from Your Notes") { set(learned) }
                    .buttonStyle(.voltaLink)
                    .tooltip("Your captured notes suggest \(learned.notes)")
            } else {
                Button("Learn My Voice") { startListening() }
                    .buttonStyle(.voltaLink)
                    .tooltip("Sing your lowest and highest notes and Tracer sets the range")
            }
        } else {
            VoltaSelect("Lowest note", options: Self.noteOptions, selection: Binding(
                get: { range.lowest }, set: { set(VoiceRange(lowest: $0, highest: max($0, range.highest))) }
            ))
            .frame(width: 84)
            VoltaSelect("Highest note", options: Self.noteOptions, selection: Binding(
                get: { range.highest }, set: { set(VoiceRange(lowest: min($0, range.lowest), highest: $0)) }
            ))
            .frame(width: 84)
        }
    }

    private func item(_ title: String, _ value: VoiceRange) -> some View {
        // A toggle in a menu gets a checkmark when it's on.
        Toggle(title, isOn: Binding(get: { range == value }, set: { _ in set(value) }))
    }

    // MARK: - Learning from the singer

    private func startListening() {
        listening = (VoiceRangeListener(), range)
        set(.any)  // the old range mustn't sway what's heard
    }

    private func finish(with learned: VoiceRange?) {
        guard let before = listening?.before else { return }
        listening = nil
        set(learned ?? before)
    }

    /// Reads the detected pitch, which has no notification (see PitchReadoutView).
    private func listen() {
        guard listening != nil,
              let active = rawParameterTree.parameter(withAddress: TracerParameterAddress.noteActive.rawValue),
              let frequency = rawParameterTree.parameter(withAddress: TracerParameterAddress.detectedFrequency.rawValue)
        else { return }
        let isSinging = active.value >= 0.5 && frequency.value > 0
        listening?.listener.hear(isSinging ? 69 + 12 * log2(Double(frequency.value) / 440) : nil)
    }
}
