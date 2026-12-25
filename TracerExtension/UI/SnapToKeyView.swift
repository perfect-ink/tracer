import SwiftUI
import VoltaNative

/// The Snap to Key popover: the key and scale (shared with Live mode), the
/// notes they allow, and Snap. Choosing notes by hand names the key they
/// make. It works on the selected notes, or all of them when none are selected.
struct SnapToKeyView: View {
    let parameterTree: ObservableAUParameterGroup
    @ObservedObject var editor: TracerEditor
    @ObservedObject var key: ObservableAUParameter
    @ObservedObject var scale: ObservableAUParameter
    let done: () -> Void

    @MainActor
    init(parameterTree: ObservableAUParameterGroup, editor: TracerEditor, done: @escaping () -> Void) {
        self.parameterTree = parameterTree
        self.editor = editor
        key = parameterTree.live.key
        scale = parameterTree.live.scale
        self.done = done
    }

    /// The notes to snap to: Auto uses the key it has settled on, or the
    /// traced notes' key before it has.
    private var mask: UInt16 {
        let scaleIndex = Int(scale.value.rounded())
        if scaleIndex == LiveScaleNames.autoIndex {
            guard let found = editor.liveAutoKey ?? editor.detectedKey() else { return 0x0FFF }
            return editor.scalePitchClasses(key: found.tonic,
                                            scale: found.minor ? LiveScaleNames.minorIndex : LiveScaleNames.majorIndex)
        }
        return editor.scalePitchClasses(key: Int(key.value.rounded()), scale: scaleIndex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editor.selection.isEmpty ? "Snap all notes to a key" : "Snap \(editor.selection.count) selected to a key")
                .font(.system(size: 13, weight: .semibold))
            KeyScaleControls(parameterTree: parameterTree, editor: editor, showsNotes: true)
            HStack {
                Spacer()
                Button("Snap to Key") {
                    editor.snapToKey(mask)
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(mask & 0x0FFF == 0)
            }
        }
        .padding(16)
        .frame(width: 440)
        .voltaControls()
    }
}
