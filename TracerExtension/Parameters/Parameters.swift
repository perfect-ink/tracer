import Foundation
import AudioToolbox

/// Names for the live-correction key and scale parameters. The scale order
/// matches `scale::ScaleType` in Scale.hpp; append new scales at the end so
/// saved presets keep their meaning.
enum LiveScaleNames {
    static let notes = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    static let scales = ["Chromatic", "Major", "Minor", "Harmonic Minor", "Dorian", "Phrygian", "Lydian",
                         "Mixolydian", "Locrian", "Major Pentatonic", "Minor Pentatonic", "Blues", "Custom", "Auto"]
    /// Indices into `scales`, matching scale::ScaleType.
    static let customIndex = 12
    /// Live mode works the key out from the singing.
    static let autoIndex = 13
    static let majorIndex = 1
    static let minorIndex = 2
    /// What Live mode does when no key is held on the MIDI input.
    static let midiFallbacks = ["Scale", "Pass Through"]

    /// The identifier of the Custom scale's on/off parameter for one pitch class (0 = C).
    static func noteIdentifier(_ pitchClass: Int) -> String { "scaleNote\(pitchClass)" }
}

let TracerParameterSpecs = ParameterTreeSpec {
    ParameterGroupSpec(identifier: "global", name: "Global") {
        ParameterSpec(
            address: .gateThreshold,
            identifier: "gateThreshold",
            name: "Gate",
            units: .decibels,
            valueRange: -80.0...0.0,
            defaultValue: -40.0
        )
        ParameterSpec(
            address: .sensitivity,
            identifier: "sensitivity",
            name: "Sensitivity",
            units: .generic,
            valueRange: 0.0...1.0,
            defaultValue: 0.5
        )
        ParameterSpec(
            address: .mode,
            identifier: "mode",
            name: "Mode",
            units: .indexed,
            valueRange: 0.0...2.0,
            defaultValue: 0.0,
            valueStrings: ["Capture", "Play", "Live"]
        )
        // Note Detection: what the detector hears, never the sound.
        ParameterSpec(
            address: .inputLowCut,
            identifier: "inputLowCut",
            name: "Low Cut",
            units: .hertz,
            valueRange: 20.0...400.0,
            defaultValue: 60.0
        )
        ParameterSpec(
            address: .inputHighCut,
            identifier: "inputHighCut",
            name: "High Cut",
            units: .hertz,
            valueRange: 1000.0...16000.0,
            defaultValue: 16000.0
        )
        ParameterSpec(
            address: .lowestNote,
            identifier: "lowestNote",
            name: "Lowest Note",
            units: .midiNoteNumber,
            valueRange: 24.0...72.0,
            defaultValue: 36.0
        )
        ParameterSpec(
            address: .highestNote,
            identifier: "highestNote",
            name: "Highest Note",
            units: .midiNoteNumber,
            valueRange: 48.0...96.0,
            defaultValue: 84.0
        )
        ParameterSpec(
            address: .noteSplit,
            identifier: "noteSplit",
            name: "Note Split",
            units: .generic,
            valueRange: 0.0...1.0,
            defaultValue: 0.5
        )
        ParameterSpec(
            address: .minimumNote,
            identifier: "minimumNote",
            name: "Min Length",
            units: .milliseconds,
            valueRange: 60.0...500.0,
            defaultValue: 60.0
        )
        ParameterSpec(
            address: .joinGaps,
            identifier: "joinGaps",
            name: "Join Gaps",
            units: .milliseconds,
            valueRange: 0.0...500.0,
            defaultValue: 0.0
        )
        ParameterSpec(
            address: .keepNotes,
            identifier: "keepNotes",
            name: "Keep Notes",
            units: .boolean,
            valueRange: 0.0...1.0,
            defaultValue: 1.0
        )
        ParameterSpec(
            address: .pitchBendEnable,
            identifier: "pitchBendEnable",
            name: "Pitch Bend",
            units: .boolean,
            valueRange: 0.0...1.0,
            defaultValue: 1.0
        )
    }
    ParameterGroupSpec(identifier: "live", name: "Live Correction") {
        ParameterSpec(
            address: .liveKey,
            identifier: "key",
            name: "Key",
            units: .indexed,
            valueRange: 0.0...11.0,
            defaultValue: 0.0,
            valueStrings: LiveScaleNames.notes
        )
        ParameterSpec(
            address: .liveScale,
            identifier: "scale",
            name: "Scale",
            units: .indexed,
            valueRange: 0.0...AUValue(LiveScaleNames.scales.count - 1),
            defaultValue: AUValue(LiveScaleNames.autoIndex),
            valueStrings: LiveScaleNames.scales
        )
        ParameterSpec(
            address: .retuneSpeed,
            identifier: "retuneSpeed",
            name: "Retune Speed",
            units: .milliseconds,
            valueRange: 0.0...400.0,
            defaultValue: 20.0
        )
        ParameterSpec(
            address: .humanize,
            identifier: "humanize",
            name: "Humanize",
            units: .percent,
            valueRange: 0.0...100.0,
            defaultValue: 0.0
        )
        ParameterSpec(
            address: .formant,
            identifier: "formant",
            name: "Formant",
            units: .relativeSemiTones,
            valueRange: -12.0...12.0,
            defaultValue: 0.0
        )
        ParameterSpec(
            address: .lowLatency,
            identifier: "lowLatency",
            name: "Low Latency",
            units: .boolean,
            valueRange: 0.0...1.0,
            defaultValue: 0.0
        )
        ParameterSpec(
            address: .midiFallback,
            identifier: "midiFallback",
            name: "Without MIDI",
            units: .indexed,
            valueRange: 0.0...1.0,
            defaultValue: 0.0,
            valueStrings: LiveScaleNames.midiFallbacks
        )
        // The widest range means any voice.
        ParameterSpec(
            address: .voiceLowest,
            identifier: "voiceLowest",
            name: "Voice Lowest",
            units: .midiNoteNumber,
            valueRange: AUValue(VoiceRange.any.lowest)...AUValue(VoiceRange.any.highest),
            defaultValue: AUValue(VoiceRange.any.lowest)
        )
        ParameterSpec(
            address: .voiceHighest,
            identifier: "voiceHighest",
            name: "Voice Highest",
            units: .midiNoteNumber,
            valueRange: AUValue(VoiceRange.any.lowest)...AUValue(VoiceRange.any.highest),
            defaultValue: AUValue(VoiceRange.any.highest)
        )
        ParameterGroupSpec(identifier: "scaleNotes", name: "Custom Scale", children: (0..<12).map { pitchClass in
            ParameterSpec(
                address: TracerParameterAddress.scaleNoteC.rawValue + AUParameterAddress(pitchClass),
                identifier: LiveScaleNames.noteIdentifier(pitchClass),
                name: LiveScaleNames.notes[pitchClass],
                units: .boolean,
                valueRange: 0.0...1.0,
                defaultValue: 1.0
            )
        })
    }
    ParameterGroupSpec(identifier: "meters", name: "Meters") {
        ParameterSpec(
            address: .detectedNote,
            identifier: "detectedNote",
            name: "Detected Note",
            units: .midiNoteNumber,
            valueRange: 0.0...127.0,
            defaultValue: 0.0,
            flags: [.flag_IsReadable, .flag_MeterReadOnly]
        )
        ParameterSpec(
            address: .detectedFrequency,
            identifier: "detectedFrequency",
            name: "Detected Frequency",
            units: .hertz,
            valueRange: 0.0...2000.0,
            defaultValue: 0.0,
            flags: [.flag_IsReadable, .flag_MeterReadOnly]
        )
        ParameterSpec(
            address: .inputLevel,
            identifier: "inputLevel",
            name: "Input Level",
            units: .decibels,
            valueRange: -120.0...0.0,
            defaultValue: -120.0,
            flags: [.flag_IsReadable, .flag_MeterReadOnly]
        )
        ParameterSpec(
            address: .noteActive,
            identifier: "noteActive",
            name: "Note Active",
            units: .boolean,
            valueRange: 0.0...1.0,
            defaultValue: 0.0,
            flags: [.flag_IsReadable, .flag_MeterReadOnly]
        )
    }
}

extension ParameterSpec {
    init(
        address: TracerParameterAddress,
        identifier: String,
        name: String,
        units: AudioUnitParameterUnit,
        valueRange: ClosedRange<AUValue>,
        defaultValue: AUValue,
        unitName: String? = nil,
        flags: AudioUnitParameterOptions = [AudioUnitParameterOptions.flag_IsWritable, AudioUnitParameterOptions.flag_IsReadable],
        valueStrings: [String]? = nil,
        dependentParameters: [NSNumber]? = nil
    ) {
        self.init(address: address.rawValue,
                  identifier: identifier,
                  name: name,
                  units: units,
                  valueRange: valueRange,
                  defaultValue: defaultValue,
                  unitName: unitName,
                  flags: flags,
                  valueStrings: valueStrings,
                  dependentParameters: dependentParameters)
    }
}
