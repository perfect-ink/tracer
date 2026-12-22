import AudioToolbox

/// Live mode's character presets: starting points built only from the Live
/// parameters, so choosing one just sets those knobs and the person can
/// carry on from there. Formant is Auto-Tune's throat length in semitones:
/// negative sounds like a longer throat (bigger, deeper), positive shorter.
struct LiveCharacter: Identifiable {
    let name: String
    let retuneMs: AUValue
    let humanize: AUValue
    let formant: AUValue

    var id: String { name }

    static let all = [
        LiveCharacter(name: "Natural", retuneMs: 60, humanize: 40, formant: 0),
        LiveCharacter(name: "Tight", retuneMs: 15, humanize: 10, formant: 0),
        LiveCharacter(name: "Robot", retuneMs: 0, humanize: 0, formant: 0),
        LiveCharacter(name: "Deeper", retuneMs: 30, humanize: 20, formant: -3),
        LiveCharacter(name: "Younger", retuneMs: 30, humanize: 20, formant: 3),
    ]
}
