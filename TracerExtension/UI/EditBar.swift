import SwiftUI
import VoltaNative

/// The tools that take the bottom bar's place while they're open.
enum EditBar {
    case quantize, snapToKey
}

/// A tool's bar: its controls, the button that applies them to the selected
/// notes (or all of them when none are selected), and a close button. It stays
/// open after applying, so other settings can be tried.
struct EditBarLayout<Controls: View>: View {
    @ObservedObject var editor: TracerEditor
    /// What applying does, such as "Quantize".
    let verb: String
    var canApply = true
    let apply: () -> Void
    let close: () -> Void
    @ViewBuilder let controls: Controls

    private var applyTitle: String {
        let count = editor.selection.count
        return count == 0 ? "\(verb) All Notes" : "\(verb) \(count) \(count == 1 ? "Note" : "Notes")"
    }

    var body: some View {
        HStack(spacing: 20) {
            controls
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                Button(applyTitle, action: apply)
                    .buttonStyle(.voltaProminent)
                    .fixedSize()
                    .disabled(!canApply || editor.notes.isEmpty)
                ToolbarButton(symbol: "xmark", help: "Close", action: close)
            }
        }
    }
}
