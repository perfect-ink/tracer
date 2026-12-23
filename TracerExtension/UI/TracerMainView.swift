import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers
import VoltaNative

struct TracerMainView: View {
    var parameterTree: ObservableAUParameterGroup
    let rawParameterTree: AUParameterTree
    @ObservedObject var editor: TracerEditor
    @Environment(\.voltaAccent) private var accent

    @State private var pointsPerSecond: CGFloat = 120
    @State private var exportingMIDI = false
    @State private var confirmingClear = false
    @State private var quantizing = false
    @State private var tool: PianoRollTool = .pointer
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
        .frame(minWidth: 720, minHeight: 460)
        .background(Color.voltaCanvas)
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
        }
        .alert("Couldn't import the audio", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .confirmationDialog("Clear all notes and recorded audio?", isPresented: $confirmingClear) {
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
            PianoRollView(editor: editor, pointsPerSecond: $pointsPerSecond, tool: tool)
            VoltaDivider()
            bottomBar
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            LiveToggle(mode: parameterTree.global.mode, editorMode: editorMode)
            ModePicker(param: parameterTree.global.mode)
            RecordingStatus(transport: editor.transport)
            Spacer()
            Group {
                iconButton("arrow.uturn.backward", help: "Undo") { editor.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!editor.canUndo)
                iconButton("arrow.uturn.forward", help: "Redo") { editor.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!editor.canRedo)
            }
            VoltaDivider().frame(height: 18)
            VoltaSegmentedControl("Tool", options: [
                VoltaOption("Select", value: PianoRollTool.pointer, symbol: "cursorarrow"),
                VoltaOption("Draw", value: PianoRollTool.pencil, symbol: "pencil"),
            ], selection: $tool)
            .help("Select moves and stretches notes; Draw draws their pitch")
            Group {
                iconButton("scissors", help: "Split the selected notes at the playhead") { editor.splitSelected() }
                    .disabled(editor.selection.isEmpty)
                iconButton("arrow.triangle.merge", help: "Merge the selected notes") { editor.mergeSelected() }
                    .disabled(!editor.canMerge)
                iconButton("trash", help: "Delete the selected notes") { editor.deleteSelected() }
                    .disabled(editor.selection.isEmpty)
                iconButton("metronome", help: "Quantize note timing to the beat grid") { quantizing = true }
                    .disabled(editor.notes.isEmpty)
                    .popover(isPresented: $quantizing, arrowEdge: .bottom) {
                        QuantizeView(editor: editor) { quantizing = false }
                    }
            }
            VoltaDivider().frame(height: 18)
            iconButton("minus.magnifyingglass", help: "Zoom out") { pointsPerSecond = max(20, pointsPerSecond / 1.5) }
            iconButton("plus.magnifyingglass", help: "Zoom in") { pointsPerSecond = min(1200, pointsPerSecond * 1.5) }
            VoltaDivider().frame(height: 18)
            if importing {
                ProgressView().controlSize(.small)
            }
            Button("Import Audio") { choosingAudio = true }
                .disabled(importing)
                .help("Trace the notes of a vocal that's already recorded")
            Button("Export MIDI") { exportingMIDI = true }
                .disabled(editor.notes.isEmpty)
            Button("Clear") { confirmingClear = true }
                .disabled(editor.notes.isEmpty && editor.regions.isEmpty)
        }
    }

    private var bottomBar: some View {
        HStack(alignment: .center, spacing: 20) {
            PitchReadoutView(parameterTree: rawParameterTree)
                .frame(width: 120)
            ModeControls(mode: parameterTree.global.mode, parameterTree: parameterTree, editor: editor)
            Spacer()
        }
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
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 18, height: 18)
        }
        .help(help)
        .accessibilityLabel(help)
    }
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

/// Record or Play, bound to the Mode parameter so hosts can automate it.
private struct ModePicker: View {
    @ObservedObject var param: ObservableAUParameter

    var body: some View {
        VoltaSegmentedControl("Mode", options: [
            VoltaOption("Record", value: TracerMode.record, symbol: "record.circle"),
            VoltaOption("Play", value: TracerMode.play, symbol: "play.fill"),
        ], selection: Binding(
            get: { TracerMode.index(param) },
            set: { param.value = AUValue($0) }
        ))
    }
}

/// Detection controls while recording, and the selected notes' controls while
/// playing.
private struct ModeControls: View {
    @ObservedObject var mode: ObservableAUParameter
    var parameterTree: ObservableAUParameterGroup
    @ObservedObject var editor: TracerEditor

    var body: some View {
        if TracerMode.index(mode) == TracerMode.record {
            ParameterControlsView(parameterTree: parameterTree)
        } else {
            NoteControlsView(editor: editor)
        }
    }
}

private struct RecordingStatus: View {
    @ObservedObject var transport: TracerTransport

    var body: some View {
        if transport.isRecording {
            Label("Recording", systemImage: "circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
        } else if transport.droppedAudio {
            Text("Some audio was missed while recording")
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
