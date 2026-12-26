import SwiftUI
import VoltaNative

/// Shown after picking a file for Import Audio: where the file goes, how to
/// clean up and join the notes before tracing, and whether to keep its audio.
/// The choices are remembered for next time, except the gate, which starts
/// from Record mode's.
struct ImportSheet: View {
    let fileName: String
    let start: (ImportSettings) -> Void
    let cancel: () -> Void

    @AppStorage("importLowCutHz") private var lowCut = 80.0
    @AppStorage("importHighCutHz") private var highCut = 20_000.0
    @AppStorage("importLegatoMs") private var legato = 0.0
    @AppStorage("importLowestNote") private var lowestNote = 36
    @AppStorage("importHighestNote") private var highestNote = 96
    @AppStorage("importMinimumNoteMs") private var minimumNote = 60.0
    @AppStorage("importAtPlayhead") private var atPlayhead = false
    @AppStorage("importAddToExisting") private var addToExisting = false
    @AppStorage("importNotesOnly") private var notesOnly = false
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
    // Shorter notes than 60 ms are always dropped as blips.
    private static let minimumSpec = KnobSpec(range: 60...1000, defaultValue: 60, step: 5, unitSuffix: " ms")
    private static let noteOptions = (24...108).map { VoltaOption(TracedNote.name(of: $0), value: $0) }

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
            HStack(spacing: 12) {
                VoltaSegmentedControl("Place at", options: [
                    VoltaOption("Song Start", value: false),
                    VoltaOption("Playhead", value: true),
                ], selection: $atPlayhead)
                .tooltip("Where the file starts on the timeline")
                VoltaSegmentedControl("Existing notes", options: [
                    VoltaOption("Replace", value: false),
                    VoltaOption("Add", value: true),
                ], selection: $addToExisting)
                .tooltip("Replace the notes already sung over the same stretch, or keep them")
            }
            HStack(spacing: 16) {
                VoltaKnob("Low Cut", spec: Self.lowCutSpec, value: $lowCut)
                    .tooltip("Removes rumble and hum below this. All the way left is off.")
                VoltaKnob("High Cut", spec: Self.highCutSpec, value: $highCut)
                    .tooltip("Removes hiss and sibilance above this. All the way right is off.")
                VoltaKnob("Gate", spec: Self.gateSpec, value: $gate)
                    .tooltip("Quieter sounds than this are ignored")
                VoltaKnob("Legato", spec: Self.legatoSpec, value: $legato)
                    .tooltip("Joins notes separated by gaps up to this long. 0 is off.")
                VoltaKnob("Min Length", spec: Self.minimumSpec, value: $minimumNote)
                    .tooltip("Shorter notes are dropped")
            }
            HStack(spacing: 8) {
                Text("Notes from")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                VoltaSelect("Lowest note", options: Self.noteOptions, selection: $lowestNote)
                    .frame(width: 76)
                Text("to")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                VoltaSelect("Highest note", options: Self.noteOptions, selection: $highestNote)
                    .frame(width: 76)
                    .tooltip("Pitches outside this range, such as breaths and squeaks, are ignored")
            }
            Toggle("Notes only, without keeping the audio", isOn: $notesOnly)
                .toggleStyle(.voltaSwitch)
                .font(.system(size: 12))
                .tooltip("For a MIDI export: the notes are traced but the audio isn't stored, which keeps the project small")
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Import") { start(settings) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(Color.voltaCanvas)
        .voltaControls()
    }

    private var settings: ImportSettings {
        ImportSettings(lowCutHz: lowCut <= Self.lowCutOff ? 0 : lowCut,
                       highCutHz: highCut >= Self.highCutOff ? 0 : highCut,
                       gateDb: gate,
                       legatoMs: legato,
                       lowestNote: min(lowestNote, highestNote),
                       highestNote: max(lowestNote, highestNote),
                       minimumNoteMs: minimumNote,
                       placeAtPlayhead: atPlayhead,
                       addToExisting: addToExisting,
                       notesOnly: notesOnly)
    }
}
