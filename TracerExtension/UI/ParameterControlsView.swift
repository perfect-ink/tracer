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

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            NoteDetectionView(global: parameterTree.global, rawParameterTree: rawParameterTree)
            VStack(alignment: .leading, spacing: 10) {
                ParameterToggle(param: parameterTree.global.keepNotes)
                    .help("Capturing again leaves your notes as they are and only adds notes where there are none. Turn it off to replace them")
                ParameterToggle(param: parameterTree.global.pitchBendEnable)
            }
            .padding(.top, 2)
        }
    }
}

/*
 Note Detection: settings that clean up what the pitch detector hears, so
 notes are found more reliably. None of them changes the sound that plays.
 Collapsed, it shows only its title and the input level.
 */
struct NoteDetectionView: View {
    /// The section's name in one place, so it's easy to change.
    static let title = "Note Detection"

    var global: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    @AppStorage("noteDetectionExpanded") private var expanded = true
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
            }
            if expanded {
                Text("Only affects how notes are found, not your sound.")
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .textSelection(.enabled)
                HStack(alignment: .top, spacing: 16) {
                    ParameterKnob(param: global.gateThreshold)
                        .help("Quieter than this is treated as silence")
                    ParameterKnob(param: global.sensitivity)
                        .help("How sure the detector must be before it calls something a note. Higher ignores breaths and noise")
                    ParameterKnob(param: global.inputLowCut)
                        .help("Removes rumble and hum below this, which can be heard as low notes")
                    ParameterKnob(param: global.inputHighCut)
                        .help("Removes hiss and sibilance above this")
                    NoteRangeKnob(param: global.lowestNote)
                        .help("The singer's lowest note. Lower pitches are ignored, which stops octave mistakes")
                    NoteRangeKnob(param: global.highestNote)
                        .help("The singer's highest note. Higher pitches are ignored")
                }
            }
        }
        // The shared panel (faint fill and hairline border) sets it apart from
        // the controls that change the sound, open or collapsed.
        .frame(maxWidth: .infinity, alignment: .leading)
        .voltaPanel()
    }
}

/// A range knob with the note's name under it, such as C2.
private struct NoteRangeKnob: View {
    @ObservedObject var param: ObservableAUParameter
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        VStack(spacing: 2) {
            ParameterKnob(param: param)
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
