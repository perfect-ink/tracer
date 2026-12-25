import AudioToolbox

/// Character presets, from a little correction to the hard-tuned robot
/// sound. In Live mode one sets the Live knobs; in Play it sets the selected
/// notes' (or the whole take's) Pitch Center, Drift, Vibrato, Transition and
/// Formant. Either way the person can carry on from there, and which one is
/// in use is read back from those values. Formant is Auto-Tune's throat length in semitones:
/// negative sounds like a longer throat (bigger, deeper), positive shorter.
struct LiveCharacter: Identifiable {
    let name: String
    /// What it does, for the menu's tooltip.
    let summary: String
    // Live mode.
    let retuneMs: AUValue
    let humanize: AUValue
    let formant: AUValue
    // Captured notes (see TracedNote).
    let centerAmount: Double
    let driftAmount: Double
    let vibratoAmount: Double
    let transitionSeconds: Double

    var id: String { name }

    static let all = [
        LiveCharacter(name: "A Little", summary: "Nudges notes towards pitch and leaves the singing as it was",
                      retuneMs: 90, humanize: 60, formant: 0,
                      centerAmount: 0.4, driftAmount: 0.1, vibratoAmount: 1, transitionSeconds: 0.08),
        LiveCharacter(name: "Natural", summary: "In tune, with the singer's slides and vibrato kept",
                      retuneMs: 60, humanize: 40, formant: 0,
                      centerAmount: 0.8, driftAmount: 0.3, vibratoAmount: 1, transitionSeconds: 0.06),
        LiveCharacter(name: "Ballad", summary: "In tune, with slow glides and a little more vibrato",
                      retuneMs: 45, humanize: 50, formant: 0,
                      centerAmount: 1, driftAmount: 0.4, vibratoAmount: 1.15, transitionSeconds: 0.09),
        LiveCharacter(name: "Pop", summary: "Tight, modern pop tuning that still sounds sung",
                      retuneMs: 25, humanize: 20, formant: 0,
                      centerAmount: 1, driftAmount: 0.7, vibratoAmount: 0.85, transitionSeconds: 0.04),
        LiveCharacter(name: "A Lot", summary: "Every note held right on pitch",
                      retuneMs: 10, humanize: 5, formant: 0,
                      centerAmount: 1, driftAmount: 0.9, vibratoAmount: 0.5, transitionSeconds: 0.025),
        LiveCharacter(name: "Hard Tune", summary: "The robotic effect: instant jumps between notes, no vibrato",
                      retuneMs: 0, humanize: 0, formant: 0,
                      centerAmount: 1, driftAmount: 1, vibratoAmount: 0, transitionSeconds: 0),
        LiveCharacter(name: "Deeper", summary: "In tune, with a deeper, bigger-throated voice",
                      retuneMs: 30, humanize: 20, formant: -3,
                      centerAmount: 1, driftAmount: 0.5, vibratoAmount: 1, transitionSeconds: 0.05),
        LiveCharacter(name: "Younger", summary: "In tune, with a lighter, younger-sounding voice",
                      retuneMs: 30, humanize: 20, formant: 3,
                      centerAmount: 1, driftAmount: 0.5, vibratoAmount: 1, transitionSeconds: 0.05),
    ]

    /// What it sets on captured notes.
    var correction: NoteCorrection {
        NoteCorrection(centerAmount: centerAmount, driftAmount: driftAmount, vibratoAmount: vibratoAmount,
                       transitionSeconds: transitionSeconds, formantSemitones: Double(formant))
    }

    /// The preset with exactly these note settings, if there is one.
    static func named(for correction: NoteCorrection) -> String? {
        all.first { $0.correction == correction }?.name
    }

    /// The preset with these Live settings, if there is one.
    static func named(retuneMs: AUValue, humanize: AUValue, formant: AUValue) -> String? {
        all.first {
            abs($0.retuneMs - retuneMs) < 0.05 && abs($0.humanize - humanize) < 0.05 && abs($0.formant - formant) < 0.005
        }?.name
    }
}
