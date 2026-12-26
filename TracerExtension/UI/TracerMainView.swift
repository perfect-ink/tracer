import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers
import VoltaNative

struct TracerMainView: View {
    var parameterTree: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    @ObservedObject var editor: TracerEditor
    let windowSizer: WindowSizer
    @Environment(\.voltaAccent) private var accent

    @State private var pointsPerSecond: CGFloat = 120
    @State private var exportingMIDI = false
    @State private var confirmingClear = false
    /// The tool whose bar is in the bottom bar's place, if any.
    @State private var openBar: EditBar?
    /// A knob in the bottom bar has the arrow keys.
    @FocusState private var bottomBarFocused: Bool
    @State private var tool: PianoRollTool = .pointer
    @State private var toolbarIsWide = false
    @State private var choosingAudio = false
    @State private var pendingImport: PendingImport?
    @State private var importing = false
    @State private var importError: String?
    /// Record or Play, whichever was used last: where turning Live off returns to.
    @State private var editorMode = TracerMode.record

    var body: some View {
        ModeSwitch(mode: parameterTree.global.mode, editorMode: $editorMode) {
            editorScreen
        } live: {
            LiveView(parameterTree: parameterTree, rawParameterTree: rawParameterTree, editor: editor,
                     editorMode: editorMode)
        }
        .frame(minWidth: WindowSizer.minimum.width, minHeight: WindowSizer.minimum.height)
        .overlay(alignment: .bottomTrailing) { ResizeCorner(sizer: windowSizer) }
        .background(Color.voltaCanvas)
        .showsTooltips()
        .voltaControls()
        .tint(accent)
        .fileExporter(isPresented: $exportingMIDI, document: MIDIDocument(data: editor.midiFileData()),
                      contentType: .midi, defaultFilename: "Tracer Notes") { _ in }
        .fileImporter(isPresented: $choosingAudio, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { pendingImport = PendingImport(url: url) }
        }
        .sheet(item: $pendingImport) { pending in
            ImportSheet(fileName: pending.url.lastPathComponent, gateDb: editor.recordGateDb) { settings in
                pendingImport = nil
                runImport(pending.url, settings: settings)
            } cancel: {
                pendingImport = nil
            }
            .showsTooltips()
        }
        .alert("Couldn't import the audio", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .confirmationDialog("Clear all notes and captured audio?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) { editor.clearAll() }
        } message: {
            Text("This can't be undone.")
        }
    }

    private var editorScreen: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            VoltaDivider()
            PianoRollView(editor: editor, live: parameterTree.live, pointsPerSecond: $pointsPerSecond, tool: tool)
            VoltaDivider()
            bottomBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
    }

    /*
     The full toolbar when it fits, otherwise the same controls with the
     segmented ones shown as icons only, so nothing ever runs off the window.
     */
    private var toolbar: some View {
        toolbarContent(compact: !toolbarIsWide)
            .switchesLayout($toolbarIsWide, atWidth: Self.fullToolbarWidth)
    }

    /// What the full toolbar needs, with room for "Capturing".
    private static let fullToolbarWidth: CGFloat = 1150

    private func toolbarContent(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 8) {
            LiveToggle(mode: parameterTree.global.mode, editorMode: editorMode)
                .fixedSize()
            ModePicker(param: parameterTree.global.mode)
                .labelStyle(compact ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
            OverNotesPicker(mode: parameterTree.global.mode, param: parameterTree.global.keepNotes)
            RecordingStatus(transport: editor.transport)
                .labelStyle(compact ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
            Spacer(minLength: 0)
            iconButton("arrow.uturn.backward", help: "Undo") { editor.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!editor.canUndo)
            iconButton("arrow.uturn.forward", help: "Redo") { editor.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!editor.canRedo)
            toolbarDivider
            VoltaSegmentedControl("Tool", options: [
                VoltaOption("Select", value: PianoRollTool.pointer, symbol: "cursorarrow"),
                VoltaOption("Draw", value: PianoRollTool.pencil, symbol: "pencil"),
            ], selection: $tool)
            .labelStyle(compact ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
            .tooltip("Select moves and stretches notes; Draw draws their pitch")
            iconButton("scissors", help: "Split the selected notes at the playhead") { editor.splitSelected() }
                .disabled(editor.selection.isEmpty)
            iconButton("arrow.triangle.merge", help: "Merge the selected notes") { editor.mergeSelected() }
                .disabled(!editor.canMerge)
            iconButton("trash", help: "Delete the selected notes") { editor.deleteSelected() }
                .disabled(editor.selection.isEmpty)
            barButton(.quantize, symbol: "metronome", help: "Quantize note timing to the beat grid")
            barButton(.snapToKey, symbol: "pianokeys", help: "Snap to Key: move notes to a key, or to notes you choose")
            toolbarDivider
            iconButton("minus.magnifyingglass", help: "Zoom out (-)") {
                pointsPerSecond = PianoRollLayout.zoomedOut(pointsPerSecond)
            }
            iconButton("plus.magnifyingglass", help: "Zoom in (=)") {
                pointsPerSecond = PianoRollLayout.zoomedIn(pointsPerSecond)
            }
            toolbarDivider
            // The spinner sits on the import button, so the toolbar doesn't shift while importing.
            iconButton("square.and.arrow.down", help: "Import Audio: trace the notes of a vocal that's already recorded") {
                choosingAudio = true
            }
            .disabled(importing)
            .overlay {
                if importing { ProgressView().controlSize(.small) }
            }
            iconButton("square.and.arrow.up", help: "Export the notes as a MIDI file") { exportingMIDI = true }
                .disabled(editor.notes.isEmpty)
            iconButton("xmark.bin", help: "Clear all notes and captured audio") { confirmingClear = true }
                .disabled(editor.notes.isEmpty && editor.regions.isEmpty)
        }
    }

    private var toolbarDivider: some View {
        VoltaDivider().frame(width: 1, height: 18)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            ModeControls(mode: parameterTree.global.mode, parameterTree: parameterTree,
                         rawParameterTree: rawParameterTree, editor: editor)
            Spacer(minLength: 0)
        }
        // Hidden rather than removed under a tool's bar, so the roll keeps its size.
        .opacity(openBar == nil ? 1 : 0)
        .disabled(openBar != nil)
        .accessibilityHidden(openBar != nil)
        .tooltipsDisabled(openBar != nil)
        .focused($bottomBarFocused)
        // Disabling a knob doesn't take the arrow keys from it.
        .onChange(of: openBar) { _, bar in
            if bar != nil { bottomBarFocused = false }
        }
        .overlay {
            switch openBar {
            case .quantize:
                QuantizeView(editor: editor, close: closeBar)
            case .snapToKey:
                SnapToKeyView(parameterTree: parameterTree, editor: editor, close: closeBar)
            case nil:
                EmptyView()
            }
        }
        .animation(VoltaDesign.animation, value: openBar)
    }

    private func closeBar() { openBar = nil }

    /// Opens a tool's bar, or closes it when it's open.
    private func barButton(_ bar: EditBar, symbol: String, help: String) -> some View {
        ToolbarButton(symbol: symbol, help: help, isOn: openBar == bar) { openBar = openBar == bar ? nil : bar }
            .disabled(editor.notes.isEmpty && openBar != bar)
    }

    private func runImport(_ url: URL, settings: ImportSettings) {
        importing = true
        Task { @MainActor in
            do {
                try await editor.importAudio(from: url, settings: settings)
            } catch {
                importError = error.localizedDescription
            }
            importing = false
        }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        ToolbarButton(symbol: symbol, help: help, action: action)
    }
}

/// A borderless icon button, filled while what it opens is open.
struct ToolbarButton: View {
    let symbol: String
    let help: String
    var isOn = false
    let action: () -> Void
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        Button(action: action) {
            ToolbarIcon(symbol: symbol)
                .background(RoundedRectangle(cornerRadius: VoltaDesign.cornerRadius)
                    .fill(palette.text.opacity(isOn ? VoltaTokens.opacityControlFillHover : 0)))
        }
        .buttonStyle(.voltaHover)
        .tooltip(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A borderless toolbar icon: the whole 28-point square responds, and it dims when disabled.
private struct ToolbarIcon: View {
    let symbol: String
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14))
            .foregroundStyle(palette.text)
            .frame(width: 28, height: 28)
            .opacity(isEnabled ? 1 : VoltaDesign.disabledOpacity)
    }
}

/// Lets one view switch between label styles.
private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView

    init<Style: LabelStyle>(_ style: Style) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// The editor, or the Live screen while Live is on. The editor's state stays in
/// TracerMainView, so zoom and tool survive a trip to Live and back.
private struct ModeSwitch<Editor: View, Live: View>: View {
    @ObservedObject var mode: ObservableAUParameter
    @Binding var editorMode: Int
    @ViewBuilder let editor: () -> Editor
    @ViewBuilder let live: () -> Live

    var body: some View {
        Group {
            if TracerMode.isLive(mode) {
                live()
            } else {
                editor()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: TracerMode.index(mode), initial: true) { _, index in
            if index != TracerMode.live { editorMode = index }
        }
    }
}

/// Capture or Play, bound to the Mode parameter so hosts can automate it.
private struct ModePicker: View {
    @ObservedObject var param: ObservableAUParameter

    var body: some View {
        VoltaSegmentedControl("Mode", options: [
            VoltaOption("Capture", value: TracerMode.record, symbol: "waveform"),
            VoltaOption("Play", value: TracerMode.play, symbol: "play.fill"),
        ], selection: Binding(
            get: { TracerMode.index(param) },
            set: { param.value = AUValue($0) }
        ))
        .tooltip("Capture listens to the track and adds its notes. Play plays what's captured, with your edits")
    }
}

/// What capturing over notes that are already there does, bound to the Keep
/// Notes parameter. Only Capture has a use for it.
private struct OverNotesPicker: View {
    @ObservedObject var mode: ObservableAUParameter
    @ObservedObject var param: ObservableAUParameter

    var body: some View {
        if TracerMode.index(mode) == TracerMode.record {
            VoltaSegmentedControl("Capturing over notes", options: [
                VoltaOption("Keep", value: true),
                VoltaOption("Replace", value: false),
            ], selection: $param.boolValue)
            .tooltip("Capturing over notes: Keep leaves them and only fills gaps. Replace captures them again. You can switch while capturing")
        }
    }
}

/// The incoming pitch and detection controls while recording, and the
/// selected notes' controls while playing.
private struct ModeControls: View {
    @ObservedObject var mode: ObservableAUParameter
    var parameterTree: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    @ObservedObject var editor: TracerEditor

    var body: some View {
        if TracerMode.index(mode) == TracerMode.record {
            HStack(alignment: .center, spacing: 20) {
                PitchReadoutView(parameterTree: rawParameterTree)
                    .frame(width: 120)
                ParameterControlsView(parameterTree: parameterTree, rawParameterTree: rawParameterTree, editor: editor)
            }
        } else {
            // No pitch readout here: the incoming pitch matters while
            // recording, and the note knobs need the room.
            NoteControlsView(editor: editor)
        }
    }
}

private struct RecordingStatus: View {
    @ObservedObject var transport: TracerTransport

    var body: some View {
        if transport.isRecording {
            Label("Capturing", systemImage: "circle.fill")
                .lineLimit(1)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .tooltip("Capturing")
        } else if transport.droppedAudio {
            Text("Some audio was missed while capturing")
                .lineLimit(1)
                .truncationMode(.tail)
                .tooltip("Some audio was missed while capturing")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

/// The traced notes as a Standard MIDI File, for the save panel.
struct MIDIDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.midi] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// A file picked for Import Audio, waiting on the import sheet.
private struct PendingImport: Identifiable {
    let url: URL
    var id: URL { url }
}
