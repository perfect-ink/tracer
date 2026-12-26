import SwiftUI
import VoltaNative

/// The Snap to Key bar: the key and scale (shared with Live mode) and the
/// notes they allow. Choosing notes by hand names the key they make.
struct SnapToKeyView: View {
    let parameterTree: ObservableAUParameterGroup
    @ObservedObject var editor: TracerEditor
    @ObservedObject var key: ObservableAUParameter
    @ObservedObject var scale: ObservableAUParameter
    let close: () -> Void

    @MainActor
    init(parameterTree: ObservableAUParameterGroup, editor: TracerEditor, close: @escaping () -> Void) {
        self.parameterTree = parameterTree
        self.editor = editor
        key = parameterTree.live.key
        scale = parameterTree.live.scale
        self.close = close
    }

    /// The notes to snap to.
    private var mask: UInt16 {
        editor.chosenPitchClasses(key: Int(key.value.rounded()), scale: Int(scale.value.rounded()))
    }

    var body: some View {
        EditBarLayout(editor: editor, verb: "Snap", canApply: mask & 0x0FFF != 0) {
            editor.snapToKey(mask)
        } close: {
            close()
        } controls: {
            VStack(alignment: .leading, spacing: 8) {
                KeyScaleControls(parameterTree: parameterTree, editor: editor, usesNotesKey: true)
                ScaleNoteRow(parameterTree: parameterTree, editor: editor, usesNotesKey: true)
            }
        }
    }
}
