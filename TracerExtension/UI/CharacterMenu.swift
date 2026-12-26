import AudioToolbox
import SwiftUI
import VoltaNative

/// The Character presets, showing the one in use, or Custom once a knob it
/// set has been changed.
struct CharacterMenu: View {
    /// The preset in use, or nil for settings that aren't one.
    let current: String?
    /// Whether to offer None, which takes the correction off.
    var offersNone = false
    let choose: (LiveCharacter?) -> Void
    @Environment(\.voltaPalette) private var palette

    static let none = "None"

    var body: some View {
        HStack(spacing: 6) {
            Text("Character")
                .font(.caption)
                .foregroundStyle(palette.secondary)
            Menu(current ?? "Custom") {
                if offersNone {
                    item(Self.none, help: "Play the notes as they were sung", character: nil)
                }
                ForEach(LiveCharacter.all) { character in
                    item(character.name, help: character.summary, character: character)
                }
            }
            .frame(width: 100)
        }
        .accessibilityElement(children: .combine)
    }

    private func item(_ name: String, help: String, character: LiveCharacter?) -> some View {
        // A toggle in a menu gets a checkmark when it's on.
        Toggle(name, isOn: Binding(get: { current == name }, set: { _ in choose(character) }))
            .help(help)  // in a real menu, which shows its own
    }
}

/// Live mode's Character menu, which follows the three parameters it sets.
struct LiveCharacterMenu: View {
    @ObservedObject var retuneSpeed: ObservableAUParameter
    @ObservedObject var humanize: ObservableAUParameter
    @ObservedObject var formant: ObservableAUParameter

    var body: some View {
        CharacterMenu(current: LiveCharacter.named(retuneMs: retuneSpeed.value, humanize: humanize.value,
                                                   formant: formant.value)) { character in
            guard let character else { return }
            retuneSpeed.value = character.retuneMs
            humanize.value = character.humanize
            formant.value = character.formant
        }
        .tooltip("Set Retune Speed, Humanize and Formant to a starting point")
    }
}
