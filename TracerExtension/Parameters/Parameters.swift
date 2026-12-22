import Foundation
import AudioToolbox

/// Names for the live-correction key and scale parameters. The scale order
/// matches `scale::ScaleType` in Scale.hpp; append new scales at the end so
/// saved presets keep their meaning.
enum LiveScaleNames {
    static let notes = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    static let scales = ["Chromatic", "Major", "Minor", "Harmonic Minor", "Dorian", "Phrygian", "Lydian",
                         "Mixolydian", "Locrian", "Major Pentatonic", "Minor Pentatonic", "Blues", "Custom"]
    static let customIndex = scales.count - 1
    static let majorIndex = 1
    static let minorIndex = 2
    /// What Live mode does when no key is held on the MIDI input.
    static let midiFallbacks = ["Scale", "Pass Through"]
    /// Harmony intervals, as the steps parameter's values 0...14 (7 = off).
    static let harmonySteps = ["Octave Below", "7th Below", "6th Below", "5th Below", "4th Below", "3rd Below",
                               "2nd Below", "Off", "2nd Above", "3rd Above", "4th Above", "5th Above",
                               "6th Above", "7th Above", "Octave Above"]
    static let harmonyOff = 7

    /// The identifier of the Custom scale's on/off parameter for one pitch class (0 = C).
    static func noteIdentifier(_ pitchClass: Int) -> String { "scaleNote\(pitchClass)" }
}

let TracerParameterSpecs = ParameterTreeSpec {
    ParameterGroupSpec(identifier: "global", name: "Global") {
        ParameterSpec(
            address: .gateThreshold,
            identifier: "gateThreshold",
            name: "Gate Threshold",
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
            valueStrings: ["Record", "Play", "Live"]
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
            defaultValue: 0.0,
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
        ParameterGroupSpec(identifier: "harmony", name: "Harmony", children: [1, 2].flatMap { voice -> [NodeSpec] in
            let first = voice == 1 ? TracerParameterAddress.harmony1Steps.rawValue : TracerParameterAddress.harmony2Steps.rawValue
            return [
                ParameterSpec(
                    address: first,
                    identifier: "harmony\(voice)Steps",
                    name: "Harmony \(voice)",
                    units: .indexed,
                    valueRange: 0.0...AUValue(LiveScaleNames.harmonySteps.count - 1),
                    defaultValue: AUValue(LiveScaleNames.harmonyOff),
                    valueStrings: LiveScaleNames.harmonySteps
                ),
                ParameterSpec(
                    address: first + 1,
                    identifier: "harmony\(voice)Level",
                    name: "Harmony \(voice) Level",
                    units: .decibels,
                    valueRange: -40.0...6.0,
                    defaultValue: -6.0
                ),
                ParameterSpec(
                    address: first + 2,
                    identifier: "harmony\(voice)Pan",
                    name: "Harmony \(voice) Pan",
                    units: .pan,
                    valueRange: -100.0...100.0,
                    defaultValue: voice == 1 ? -50.0 : 50.0
                ),
            ]
        })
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
