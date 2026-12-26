import AudioToolbox
import Combine
import SwiftUI
import VoltaNative

/// Capture mode's controls: the collapsible Note Detection section, whether
/// capturing leaves existing notes alone, and whether pitch bends go out with
/// the MIDI notes.
struct ParameterControlsView: View {
    var parameterTree: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    let editor: TracerEditor

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            NoteDetectionView(global: parameterTree.global, rawParameterTree: rawParameterTree, editor: editor)
            VStack(alignment: .leading, spacing: 12) {
                OverNotesPicker(param: parameterTree.global.keepNotes)
                ParameterToggle(param: parameterTree.global.pitchBendEnable)
            }
            .fixedSize()
            .padding(.top, 2)
        }
    }
}

/// What capturing over notes that are already there does, bound to the Keep Notes parameter.
private struct OverNotesPicker: View {
    static let title = "Capturing over notes"
    @ObservedObject var param: ObservableAUParameter
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.secondary)
            VoltaSegmentedControl(Self.title, options: [
                VoltaOption("Keep", value: true),
                VoltaOption("Replace", value: false),
            ], selection: $param.boolValue)
        }
        .help("Keep leaves your notes as they are and only adds notes where there are none. Replace captures them again. You can switch while capturing")
    }
}

/*
 Note Detection, in two groups: Parameters decide what counts as a note, and
 Input cleans up what the pitch detector hears. None of them changes the
 sound that plays. Turning one finds the captured notes again, except notes
 that have been edited. Collapsed, it shows only its title and the input level.
 */
struct NoteDetectionView: View {
    /// The section's name in one place, so it's easy to change.
    static let title = "Note Detection"

    private enum KnobGroup: String, CaseIterable {
        case parameters = "Parameters"
        case input = "Input"
    }

    var global: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    let editor: TracerEditor
    @AppStorage("noteDetectionExpanded") private var expanded = true
    /// The group shown when there isn't room for both.
    @State private var shownGroup = KnobGroup.parameters
    @State private var fitsBothGroups = false
    /// What both groups need side by side.
    private static let bothGroupsWidth: CGFloat = 830
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(VoltaDesign.animation) { expanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(Self.title)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.voltaHover)
                .accessibilityLabel(expanded ? "Hide \(Self.title)" : "Show \(Self.title)")
                InputLevelMeter(rawParameterTree: rawParameterTree)
                FindingNotesSpinner(editor: editor)
            }
            if expanded {
                Text("Only affects how notes are found, not your sound.")
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .textSelection(.enabled)
                // Both groups side by side when they fit, otherwise one at a time.
                if fitsBothGroups {
                    HStack(alignment: .top, spacing: 32) {
                        ForEach(KnobGroup.allCases, id: \.self) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(group.rawValue)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.secondary)
                                knobs(group)
                            }
                        }
                    }
                    // A stack would offer both groups the same width, squeezing the wider one.
                    .fixedSize()
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        VoltaSegmentedControl("\(Self.title) settings",
                                              options: KnobGroup.allCases.map { VoltaOption($0.rawValue, value: $0) },
                                              selection: $shownGroup)
                        // As tall as the taller group, so switching doesn't move the roll.
                        ZStack(alignment: .topLeading) {
                            knobs(.parameters).hidden()
                            knobs(shownGroup)
                        }
                    }
                }
            }
        }
        // The shared panel (faint fill and hairline border) sets it apart from
        // the controls that change the sound, open or collapsed.
        .switchesLayout($fitsBothGroups, atWidth: Self.bothGroupsWidth)
        .voltaPanel()
    }

    private func knobs(_ group: KnobGroup) -> some View {
        HStack(alignment: .top, spacing: 16) {
            switch group {
            case .parameters:
                knob(global.minimumNote)
                    .help("Notes shorter than this are left out")
                knob(global.noteSplit)
                    .help("How readily a change of pitch starts a new note. Turn it down for fewer, longer notes, or up to catch quick ones")
                knob(global.joinGaps)
                    .help("Joins two notes at the same pitch when the gap between them is no longer than this. 0 is off")
                knob(global.sensitivity)
                    .help("How sure the detector must be before it calls something a note. Higher ignores breaths and noise")
                NoteRangeKnob(param: global.lowestNote, onEdit: editor.noteDetectionChanged)
                    .help("The singer's lowest note. Lower pitches are ignored, which stops octave mistakes")
                NoteRangeKnob(param: global.highestNote, onEdit: editor.noteDetectionChanged)
                    .help("The singer's highest note. Higher pitches are ignored")
            case .input:
                knob(global.gateThreshold)
                    .help("Quieter than this is treated as silence")
                knob(global.inputLowCut)
                    .help("Removes rumble and hum below this, which can be heard as low notes")
                knob(global.inputHighCut)
                    .help("Removes hiss and sibilance above this")
            }
        }
    }

    /// A knob that finds the captured notes again as it's turned.
    private func knob(_ param: ObservableAUParameter) -> some View {
        ParameterKnob(param: param, onEdit: editor.noteDetectionChanged)
    }
}

/// Shown while the captured notes are being found again, when that takes a moment.
private struct FindingNotesSpinner: View {
    @ObservedObject var editor: TracerEditor

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .opacity(editor.isFindingNotes ? 1 : 0)
            .accessibilityLabel("Finding notes")
            .accessibilityHidden(!editor.isFindingNotes)
    }
}

/// A range knob with the note's name under it, such as C2.
private struct NoteRangeKnob: View {
    @ObservedObject var param: ObservableAUParameter
    let onEdit: () -> Void
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        VStack(spacing: 2) {
            ParameterKnob(param: param, onEdit: onEdit)
            Text(TracedNote.name(of: Int(param.value.rounded())))
                .font(.caption)
                .foregroundStyle(palette.secondary)
        }
    }
}

/// The level the detector hears, as a thin bar, polled like the pitch readout.
private struct InputLevelMeter: View {
    let rawParameterTree: AUParameterTree
    @State private var levelDb: Float = -120
    @Environment(\.voltaAccent) private var accent
    @Environment(\.voltaPalette) private var palette

    private let timer = Timer.publish(every: 1.0 / 20.0, on: .main, in: .common).autoconnect()

    /// -60 dB and below is empty; 0 dB is full.
    private var fraction: CGFloat { CGFloat(min(1, max(0, (levelDb + 60) / 60))) }

    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(palette.text.opacity(0.08))
            .frame(width: 80, height: 4)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(accent)
                    .frame(width: 80 * fraction, height: 4)
            }
            .onReceive(timer) { _ in
                levelDb = rawParameterTree.parameter(withAddress: TracerParameterAddress.inputLevel.rawValue)?.value ?? -120
            }
            .accessibilityElement()
            .accessibilityLabel("Input level")
            .accessibilityValue(levelDb <= -119 ? "Silent" : String(format: "%.0f dB", levelDb))
            .help("The level the detector hears")
    }
}
