import AVFoundation
import Combine
import Foundation
import os
import QuartzCore

/// Where the host transport is, refreshed many times a second. Kept apart from
/// `TracerEditor` so the moving playhead doesn't redraw every note.
final class TracerTransport: ObservableObject {
    @Published fileprivate(set) var playhead: Double = 0
    @Published fileprivate(set) var isMoving = false
    @Published fileprivate(set) var isRecording = false
    @Published fileprivate(set) var droppedAudio = false
}

/// Keeps the traced notes and recorded regions in memory, applies the
/// person's edits, hands them to the render thread, and saves and restores
/// them (with the recorded audio) as part of the plugin state.
///
/// Everything runs on the main thread except `encodedSession()`, which hosts
/// may call from any thread when they save.
final class TracerEditor: ObservableObject, @unchecked Sendable {
    @Published var notes: [TracedNote] = [] {
        didSet { needsPublish = true }
    }
    @Published private(set) var regions: [RecordedRegion] = [] {
        didSet { needsPublish = true }
    }
    @Published var selection: Set<UUID> = []
    /// The key Live mode's Auto scale has settled on, or nil before it has.
    @Published private(set) var liveAutoKey: (tonic: Int, minor: Bool)?
    /// Earlier note lists to go back to, newest last, and ones undone.
    @Published private(set) var undoStack: [[TracedNote]] = []
    @Published private(set) var redoStack: [[TracedNote]] = []
    /// The region being recorded right now, growing with the record head.
    @Published private(set) var liveRegion: RecordedRegion?

    let transport = TracerTransport()

    private weak var audioUnit: TracerAudioUnit?
    private var timer: Timer?
    private var lastHostLog: CFTimeInterval = 0
    private var lastGapFill: CFTimeInterval = 0
    private var gapFillRunning = false
    private static let hostLog = Logger(subsystem: "com.tracer.Tracer.TracerExtension", category: "host")
    private var needsPublish = true
    private var openNotes: [UInt32: UUID] = [:]
    private var segmentNotes: Set<UUID> = []

    // A copy of the model for saving from any thread.
    private let saveLock = NSLock()
    private var savedNotes: [TracedNote] = []
    private var savedRegions: [RecordedRegion] = []
    /// A session the host restored before audio started; see `restore(from:)`.
    private var pendingSession: Data?

    /// What the last checkpoint was for and when, so one knob turn is one undo.
    private var lastCheckpoint: (key: String, time: TimeInterval)?
    private static let undoLimit = 100

    static let stateKey = "TracerSession"
    /// How long YIN's window lags behind the record head, for drawing open notes.
    private static let analysisLag = 0.012

    init(audioUnit: TracerAudioUnit) {
        self.audioUnit = audioUnit
        DispatchQueue.main.async { [weak self] in self?.startTimer() }
    }

    deinit {
        timer?.invalidate()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - Polling the render thread

    private func poll() {
        guard let audioUnit else { return }
        audioUnit.kernel.maintainStorage(CACurrentMediaTime())

        var event = TraceEvent()
        while audioUnit.kernel.popTraceEvent(&event) {
            handle(event)
        }

        let playhead = audioUnit.kernel.playheadSeconds()
        if transport.playhead != playhead { transport.playhead = playhead }
        let moving = audioUnit.kernel.isTransportMoving()
        if transport.isMoving != moving { transport.isMoving = moving }
        let recording = audioUnit.kernel.isRecording()
        if transport.isRecording != recording { transport.isRecording = recording }
        if audioUnit.kernel.takeDroppedAudioFlag() { transport.droppedAudio = true }

        let autoKey = Int(audioUnit.kernel.liveAutoKey())
        let liveKey = autoKey < 0 ? nil : (tonic: autoKey % 12, minor: autoKey >= 12)
        if liveKey?.tonic != liveAutoKey?.tonic || liveKey?.minor != liveAutoKey?.minor {
            liveAutoKey = liveKey
        }

        if var live = liveRegion {
            live.end = audioUnit.kernel.recordHeadSeconds()
            liveRegion = live
            replaceNotes(sungIn: live)
            let openEnd = live.end - Self.analysisLag
            for uuid in openNotes.values {
                if let index = notes.firstIndex(where: { $0.id == uuid }), notes[index].end < openEnd {
                    notes[index].end = openEnd
                    notes[index].sourceEnd = openEnd
                }
            }
        }
        fillGaps()

        if needsPublish {
            publish()
        }
        logHost()
    }

    /// Once a second, logs what the host told the render thread, so a host
    /// where Capture misses notes can be diagnosed with
    /// `log stream --level debug --predicate 'subsystem == "com.tracer.Tracer.TracerExtension"'`.
    private func logHost() {
        guard let kernel = audioUnit?.kernel else { return }
        let now = CACurrentMediaTime()
        guard now - lastHostLog >= 1 else { return }
        lastHostLog = now
        let blocks = kernel.hostBlocks()
        let flags = kernel.hostTransportFlags()
        let position = kernel.hostPosition()
        let beat = kernel.hostBeat()
        let mode = kernel.hostMode()
        let bypassed = kernel.hostBypassed()
        let cycles = kernel.hostCycles()
        let takes = kernel.hostTakeStarts()
        let peak = kernel.takeInputPeak()
        let moving = kernel.isTransportMoving()
        let recording = kernel.isRecording()
        let meter = hostMeter
        Self.hostLog.debug("blocks=\(blocks) flags=\(flags) position=\(position) beat=\(beat) tempo=\(meter.tempo) meter=\(meter.top)/\(meter.bottom) barPhase=\(meter.phaseBeats) moving=\(moving) mode=\(mode) bypassed=\(bypassed) recording=\(recording) takes=\(takes) cycles=\(cycles) peak=\(peak) notes=\(self.notes.count)")
    }

    /// Mirrors TraceEvent::Kind in EditModel.hpp.
    private enum EventKind: Int32 {
        case noteStart = 0, noteEnd = 1, segmentStart = 2, segmentEnd = 3
    }

    private func handle(_ event: TraceEvent) {
        switch EventKind(rawValue: event.kind) {
        case .segmentStart:
            // New audio replaces what older note lists pointed at.
            clearHistory()
            liveRegion = RecordedRegion(start: event.time, end: event.time)
            segmentNotes = []
        case .segmentEnd:
            let region = RecordedRegion(start: liveRegion?.start ?? event.time, end: event.time)
            replaceNotes(sungIn: region)
            regions = RecordedRegion.merged(regions + [region])
            liveRegion = nil
            openNotes = [:]
            retrace(region, replacing: segmentNotes)
        case .noteStart:
            let note = TracedNote(sourceStart: event.time, sourceEnd: event.time + TracedNote.minimumLength,
                                  center: event.value, velocity: Double(event.velocity) * 127)
            openNotes[event.id] = note.id
            segmentNotes.insert(note.id)
            notes.append(note)
        case .noteEnd:
            guard let uuid = openNotes.removeValue(forKey: event.id),
                  let index = notes.firstIndex(where: { $0.id == uuid }) else { return }
            var note = notes[index]
            note.end = event.time
            note.sourceEnd = event.time
            note.center = event.value
            note.pitch = event.value.rounded()
            if note.length < TracedNote.minimumLength * 2 {
                notes.remove(at: index)  // a blip, not a note
            } else {
                notes[index] = note
            }
        case nil:
            break
        }
    }

    /*
     Record mode traces hop by hop as you sing, so MIDI can go out live. Once
     the take ends it's traced again with all of it in view (PitchTrack.hpp),
     which finds the notes more accurately, and those notes and that pitch
     curve replace the live ones, unless the live notes were edited first.
     */
    private func retrace(_ region: RecordedRegion, replacing ids: Set<UUID>) {
        guard let audioUnit, !ids.isEmpty else { return }
        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let first = Int64((region.start * sampleRate).rounded(.down)) / hop * hop
        let count = Int64((region.end * sampleRate).rounded(.up)) - first
        guard count > hop else { return }
        var samples = [Float](repeating: 0, count: Int(count))
        audioUnit.kernel.copyAudio(first, &samples, count)
        let liveNotes = notes.filter { ids.contains($0.id) }

        let options = traceOptions()
        Task { @MainActor [weak self] in
            let take = await Task.detached(priority: .userInitiated) { [options] in
                AudioImport.trace(samples, sampleRate: sampleRate, startSample: first, options: options)
            }.value
            self?.apply(take, replacing: liveNotes)
        }
    }

    /// The live tracer's settings, for tracing captured audio again.
    private func traceOptions() -> TraceOptions {
        var options = TraceOptions()
        guard let audioUnit else { return options }
        options.gateThresholdDb = audioUnit.kernel.getParameter(TracerParameterAddress.gateThreshold.rawValue)
        options.sensitivity = audioUnit.kernel.getParameter(TracerParameterAddress.sensitivity.rawValue)
        // The same Note Detection settings the live tracer used.
        let lowCut = Double(audioUnit.kernel.getParameter(TracerParameterAddress.inputLowCut.rawValue))
        let highCut = Double(audioUnit.kernel.getParameter(TracerParameterAddress.inputHighCut.rawValue))
        options.lowCutHz = lowCut > 20.5 ? lowCut : 0
        options.highCutHz = highCut < 15999 ? highCut : 0
        options.lowestNote = Int32(audioUnit.kernel.getParameter(TracerParameterAddress.lowestNote.rawValue).rounded())
        options.highestNote = Int32(audioUnit.kernel.getParameter(TracerParameterAddress.highestNote.rawValue).rounded())
        return options
    }

    /*
     The live tracer decides hop by hop and can miss a note that the
     whole-take tracer would find, which then only appeared when the take
     ended. While capturing, the last few seconds are traced again every
     second and a half, off the main thread, and any complete note found
     where the live tracer has nothing is added. The end-of-take re-trace
     still replaces them all.
     */
    private func fillGaps() {
        guard let audioUnit, let live = liveRegion, !gapFillRunning else { return }
        let now = CACurrentMediaTime()
        guard now - lastGapFill >= 1.5 else { return }
        lastGapFill = now
        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let windowEnd = live.end - 0.25
        let windowStart = max(live.start, windowEnd - 8)
        guard windowEnd - windowStart > 0.5 else { return }
        let first = Int64((windowStart * sampleRate).rounded(.down)) / hop * hop
        let count = Int64((windowEnd * sampleRate).rounded(.down)) - first
        guard count > hop else { return }
        var samples = [Float](repeating: 0, count: Int(count))
        audioUnit.kernel.copyAudio(first, &samples, count)
        let options = traceOptions()
        gapFillRunning = true
        Task { @MainActor [weak self] in
            let take = await Task.detached(priority: .utility) { [options] in
                AudioImport.trace(samples, sampleRate: sampleRate, startSample: first, options: options)
            }.value
            guard let self else { return }
            self.gapFillRunning = false
            self.addMissedNotes(from: take, takeStart: live.start, before: windowEnd)
        }
    }

    private func addMissedNotes(from take: AudioImport.Take, takeStart: Double, before end: Double) {
        guard let live = liveRegion, live.start == takeStart else { return }  // that take has ended
        var started: [UInt32: TraceEvent] = [:]
        var added = false
        for event in take.events {
            switch EventKind(rawValue: event.kind) {
            case .noteStart:
                started[event.id] = event
            case .noteEnd:
                guard let start = started.removeValue(forKey: event.id), event.time < end,
                      event.time - start.time >= TracedNote.minimumLength * 2 else { continue }
                // Skip it if any note already covers part of it.
                if notes.contains(where: { $0.start < event.time && $0.end > start.time }) { continue }
                var note = TracedNote(sourceStart: start.time, sourceEnd: event.time,
                                      center: event.value, velocity: Double(start.velocity) * 127)
                note.pitch = event.value.rounded()
                segmentNotes.insert(note.id)
                notes.append(note)
                added = true
            default:
                break
            }
        }
        if added { needsPublish = true }
    }

    /*
     In a loop the next pass has already started over this take's beginning by
     the time its trace is ready. That part belongs to the new pass, so only
     the rest of the take is replaced; it stays if you stop partway through.
     */
    @MainActor
    private func apply(_ take: AudioImport.Take, replacing liveNotes: [TracedNote]) {
        guard let audioUnit else { return }
        // The new pass, plus what it records before the next poll.
        let newPass = liveRegion.map { RecordedRegion(start: $0.start, end: $0.end + 0.25) }
        func isKept(from start: Double, to end: Double) -> Bool {
            guard let newPass else { return true }
            return end <= newPass.start || start >= newPass.end
        }
        let replaced = liveNotes.filter { isKept(from: $0.sourceStart, to: $0.sourceEnd) }
        let ids = Set(replaced.map(\.id))
        guard notes.filter({ ids.contains($0.id) }) == replaced else { return }
        // If the whole-take tracer heard nothing the live one did, keep the live notes.
        guard take.events.contains(where: { EventKind(rawValue: $0.kind) == .noteStart }) else { return }
        loadCurve(of: take, into: audioUnit, where: isKept)
        notes.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        curveCache = [:]
        // handle() files new notes under the take being recorded; keep its
        // lists as they are in case another take has started.
        let recording = segmentNotes
        let open = openNotes
        openNotes = [:]
        var started: [UInt32: TraceEvent] = [:]
        for event in take.events {
            switch EventKind(rawValue: event.kind) {
            case .noteStart:
                started[event.id] = event
            case .noteEnd:
                guard let start = started.removeValue(forKey: event.id),
                      isKept(from: start.time, to: event.time) else { continue }
                handle(start)
                handle(event)
            default:
                break
            }
        }
        segmentNotes = recording
        openNotes = open
    }

    /// Loads the take's pitch curve, in runs of hops `isKept` allows.
    private func loadCurve(of take: AudioImport.Take, into audioUnit: TracerAudioUnit,
                           where isKept: (Double, Double) -> Bool) {
        let hopSeconds = Double(audioUnit.kernel.hopSize()) / audioUnit.kernel.sampleRate()
        take.curve.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var runStart: Int?
            for index in 0...buffer.count {
                let time = Double(take.firstHop + Int64(index)) * hopSeconds
                if index < buffer.count && isKept(time, time + hopSeconds) {
                    if runStart == nil { runStart = index }
                } else if let first = runStart {
                    audioUnit.kernel.loadCurve(take.firstHop + Int64(first), base + first, Int64(index - first))
                    runStart = nil
                }
            }
        }
    }

    /// Recording over audio replaces it, so notes sung there go.
    private func replaceNotes(sungIn region: RecordedRegion) {
        let kept = notes.removingNotes(sungIn: region, keeping: segmentNotes)
        if kept.count != notes.count {
            notes = kept
        }
    }

    private func publish() {
        needsPublish = false
        var allRegions = regions
        if let liveRegion { allRegions.append(liveRegion) }
        // Drawn curves go in one shared array that the notes index into.
        var drawn: [Float] = []
        let noteData = notes.map { note -> TracerNoteData in
            var data = note.data
            if let curve = note.drawnCurve, !curve.isEmpty {
                data.drawnOffset = Int32(drawn.count)
                data.drawnCount = Int32(curve.count)
                drawn += curve
            }
            return data
        }
        let regionData = allRegions.map(\.data)
        noteData.withUnsafeBufferPointer { notePointer in
            regionData.withUnsafeBufferPointer { regionPointer in
                drawn.withUnsafeBufferPointer { drawnPointer in
                    audioUnit?.kernel.publishEdits(notePointer.baseAddress, Int32(notePointer.count),
                                                   regionPointer.baseAddress, Int32(regionPointer.count),
                                                   drawnPointer.baseAddress, Int32(drawnPointer.count))
                }
            }
        }
        saveLock.lock()
        savedNotes = notes
        savedRegions = RecordedRegion.merged(allRegions)
        saveLock.unlock()
    }

    // MARK: - Undo

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /*
     Remembers the notes as they are now, before an edit. A gesture or
     command calls this once at its start; changes with the same
     `coalescing` key less than a second apart (one knob being turned)
     share one checkpoint.
     */
    func checkpoint(coalescing key: String? = nil) {
        let now = CACurrentMediaTime()
        if let key, let last = lastCheckpoint, last.key == key, now - last.time < 1 {
            lastCheckpoint = (key, now)
            return
        }
        lastCheckpoint = key.map { ($0, now) }
        undoStack.append(notes)
        if undoStack.count > Self.undoLimit {
            undoStack.removeFirst()
        }
        redoStack = []
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(notes)
        restoreNotes(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(notes)
        restoreNotes(next)
    }

    private func restoreNotes(_ restored: [TracedNote]) {
        lastCheckpoint = nil
        notes = restored
        selection = selection.intersection(restored.map(\.id))
    }

    /// Recording, importing audio, clearing or loading a session changes the
    /// audio the notes play, so older note lists can't come back.
    private func clearHistory() {
        undoStack = []
        redoStack = []
        lastCheckpoint = nil
    }

    // MARK: - Editing

    var selectedNotes: [TracedNote] { notes.filter { selection.contains($0.id) } }

    func replace(_ note: TracedNote) {
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            notes[index] = note
        }
    }

    /// Applies `change` to every selected note.
    /// `coalescing` names the control, so a continuous turn is one undo step.
    func updateSelected(coalescing key: String? = nil, _ change: (inout TracedNote) -> Void) {
        checkpoint(coalescing: key)
        notes = notes.map { note in
            guard selection.contains(note.id) else { return note }
            var edited = note
            change(&edited)
            return edited
        }
    }

    func deleteSelected() {
        guard !selection.isEmpty else { return }
        checkpoint()
        notes.removeAll { selection.contains($0.id) }
        selection = []
    }

    /// Splits `note` at playback time `time`.
    func split(_ note: TracedNote, at time: Double) {
        checkpoint()
        splitWithoutCheckpoint(note, at: time)
    }

    private func splitWithoutCheckpoint(_ note: TracedNote, at time: Double) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }),
              let parts = note.split(at: time) else { return }
        notes.replaceSubrange(index...index, with: [parts.0, parts.1])
        selection = [parts.0.id, parts.1.id]
    }

    /// Splits each selected note at the playhead if it's inside, else in the middle.
    func splitSelected() {
        guard !selection.isEmpty else { return }
        checkpoint()
        for note in selectedNotes {
            let playhead = transport.playhead
            let time = playhead > note.start && playhead < note.end ? playhead : (note.start + note.end) / 2
            splitWithoutCheckpoint(note, at: time)
        }
    }

    var canMerge: Bool { selection.count >= 2 }

    /// Joins the selected notes into one, at the first note's pitch.
    func mergeSelected() {
        let chosen = selectedNotes.sorted { $0.start < $1.start }
        guard var merged = chosen.first, chosen.count >= 2 else { return }
        checkpoint()
        for note in chosen.dropFirst() {
            merged = merged.merged(with: note)
        }
        notes.removeAll { selection.contains($0.id) }
        notes.append(merged)
        selection = [merged.id]
    }

    // MARK: - Drawing pitch

    /// How many drawn values span `note`: one per analysis hop of its sung audio.
    func drawingResolution(for note: TracedNote) -> Int {
        guard let audioUnit else { return 64 }
        let hopSeconds = Double(audioUnit.kernel.hopSize()) / audioUnit.kernel.sampleRate()
        return max(8, Int(((note.sourceEnd - note.sourceStart) / hopSeconds).rounded()))
    }

    /// Draws one step of a pencil stroke at `time` and `pitch` on whichever
    /// note plays there. Call `checkpoint()` when the stroke starts.
    func drawPitch(at time: Double, pitch: Double, from previous: (time: Double, pitch: Double)?) {
        guard let index = notes.firstIndex(where: { time >= $0.start && time <= $0.end }) else { return }
        let resolution = drawingResolution(for: notes[index])
        notes[index].draw(at: time, pitch: pitch, from: previous, resolution: resolution)
    }

    var selectionHasDrawing: Bool { selectedNotes.contains { $0.drawnCurve != nil } }

    /// Puts the selected notes back on their traced pitch curves.
    func resetDrawnPitch() {
        guard selectionHasDrawing else { return }
        checkpoint()
        notes = notes.map { note in
            guard selection.contains(note.id) else { return note }
            var reset = note
            reset.drawnCurve = nil
            return reset
        }
    }

    // MARK: - Quantize

    /// Grid sizes offered, as note values (4 = quarter notes).
    static let quantizeDivisions = [4, 8, 16, 32]

    /// Moves the selected notes' starts (all notes when none are selected)
    /// towards the beat grid at the host tempo. See Quantize.hpp.
    func quantize(division: Int, amount: Double, keepLength: Bool) {
        guard let audioUnit, !notes.isEmpty else { return }
        checkpoint()
        let all = selection.isEmpty
        notes = notes.map { note in
            guard all || selection.contains(note.id) else { return note }
            let span = audioUnit.kernel.quantizeNote(note.start, note.end, Int32(division), amount, keepLength,
                                                     TracedNote.minimumLength)
            var quantized = note
            quantized.start = span.start
            quantized.end = span.end
            return quantized
        }
    }

    /// The grid line nearest `seconds`, for snapping a drag.
    func snapTime(_ seconds: Double, division: Int) -> Double {
        audioUnit?.kernel.snapTime(seconds, Int32(division)) ?? seconds
    }

    // MARK: - Importing

    /// Traces a vocal that's already recorded. The file goes at the start of
    /// the timeline (so a bounced stem lines up with its song) or at the
    /// playhead; its notes are traced as if it had been recorded there, and
    /// unless it's notes only, its audio plays back with the edits like a
    /// recorded take. Notes already sung over that stretch are replaced unless
    /// the settings say to add to them.
    @MainActor
    func importAudio(from url: URL, settings: ImportSettings) async throws {
        guard let audioUnit else { return }
        guard !transport.isRecording else { throw AudioImport.Failure.recording }
        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let startSample = settings.placeAtPlayhead ? Int64(max(0, transport.playhead) * sampleRate) / hop * hop : 0

        var options = TraceOptions()
        options.gateThresholdDb = Float(settings.gateDb)
        options.sensitivity = audioUnit.kernel.getParameter(TracerParameterAddress.sensitivity.rawValue)
        options.lowCutHz = settings.lowCutHz
        options.highCutHz = settings.highCutHz
        options.legatoSeconds = settings.legatoMs / 1000
        options.lowestNote = Int32(settings.lowestNote)
        options.highestNote = Int32(settings.highestNote)
        options.minimumNoteSeconds = settings.minimumNoteMs / 1000
        let maxSamples = audioUnit.kernel.maxRecordingSamples() - startSample
        let take = try await Task.detached(priority: .userInitiated) { [options] in
            try AudioImport.trace(url, sampleRate: sampleRate, startSample: startSample,
                                  maxSamples: maxSamples, options: options)
        }.value

        let region = RecordedRegion(start: Double(startSample) / sampleRate,
                                    end: Double(startSample + Int64(take.samples.count)) / sampleRate)
        if settings.notesOnly {
            checkpoint()
        } else {
            clearHistory()
        }
        if !settings.addToExisting {
            notes = notes.removingNotes(sungIn: region, keeping: [])
        }
        if !settings.notesOnly {
            take.samples.withUnsafeBufferPointer { buffer in
                audioUnit.kernel.loadAudio(startSample, buffer.baseAddress, Int64(buffer.count))
            }
            take.curve.withUnsafeBufferPointer { buffer in
                audioUnit.kernel.loadCurve(take.firstHop, buffer.baseAddress, Int64(buffer.count))
            }
            regions = RecordedRegion.merged(regions + [region])
        }
        curveCache = [:]
        // Only the notes: the region was handled above.
        for event in take.events {
            let kind = EventKind(rawValue: event.kind)
            if kind == .noteStart || kind == .noteEnd {
                handle(event)
            }
        }
        segmentNotes = []
        selection = []
    }

    /// Record mode's gate, the starting point for an import's own gate.
    var recordGateDb: Double {
        Double(audioUnit?.kernel.getParameter(TracerParameterAddress.gateThreshold.rawValue) ?? -40)
    }

    /// Removes every note and the recorded audio.
    func clearAll() {
        audioUnit?.kernel.clearRecording(CACurrentMediaTime())
        notes = []
        regions = []
        selection = []
        curveCache = [:]
        transport.droppedAudio = false
        clearHistory()
    }

    // MARK: - Pitch curves for drawing

    private struct CachedCurve {
        let sourceStart: Double
        let sourceEnd: Double
        let values: [Float]
    }
    private var curveCache: [UUID: CachedCurve] = [:]

    /// The sung pitch over a note, one value per analysis hop (0 where unvoiced).
    /// Notes still being recorded aren't cached.
    func sungCurve(for note: TracedNote) -> (firstSeconds: Double, hopSeconds: Double, values: [Float]) {
        guard let audioUnit else { return (0, 1, []) }
        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let hopSeconds = Double(hop) / sampleRate
        let firstHop = Int64((note.sourceStart / hopSeconds).rounded(.down))
        let firstSeconds = Double(firstHop) * hopSeconds
        if let cached = curveCache[note.id], cached.sourceStart == note.sourceStart, cached.sourceEnd == note.sourceEnd {
            return (firstSeconds, hopSeconds, cached.values)
        }
        let count = max(0, Int64((note.sourceEnd / hopSeconds).rounded(.up)) - firstHop)
        var values = [Float](repeating: 0, count: Int(count))
        audioUnit.kernel.copyCurve(firstHop, &values, count)
        if !openNotes.values.contains(note.id) {
            curveCache[note.id] = CachedCurve(sourceStart: note.sourceStart, sourceEnd: note.sourceEnd, values: values)
        }
        return (firstSeconds, hopSeconds, values)
    }

    /// The key the traced notes are most likely in (weighted by how long each
    /// note plays), or nil with no notes.
    func detectedKey() -> (tonic: Int, minor: Bool)? {
        var weights = [Double](repeating: 0, count: 12)
        for note in notes {
            let pitchClass = ((Int(note.pitch.rounded()) % 12) + 12) % 12
            weights[pitchClass] += note.length
        }
        guard let audioUnit, weights.contains(where: { $0 > 0 }) else { return nil }
        let key = Int(audioUnit.kernel.detectKey(weights))
        return key < 0 ? nil : (key % 12, key >= 12)
    }

    /// Sets the selected notes (all notes when none are selected) to a character.
    func apply(_ character: LiveCharacter) {
        guard !notes.isEmpty else { return }
        checkpoint()
        let all = selection.isEmpty
        notes = notes.map { note in
            guard all || selection.contains(note.id) else { return note }
            var changed = note
            character.apply(to: &changed)
            return changed
        }
    }

    /// Names the key that chosen notes (bit 0 = C) make, such as "C major or
    /// A minor", or the keys that hold them all ("Fits C major, G major");
    /// nil for fewer than three notes.
    func keyName(forNotes mask: UInt16) -> String? {
        guard let audioUnit else { return nil }
        var keys = [Int32](repeating: 0, count: 4)
        let count = Int(keys.withUnsafeMutableBufferPointer { audioUnit.kernel.matchKeys(mask, $0.baseAddress, 4) })
        guard count > 0 else { return nil }
        let names = keys.prefix(count).map { encoded -> String in
            let tonic = Int(encoded) % 16
            let type = Int(encoded) / 16
            let scaleName = type == LiveScaleNames.majorIndex ? "major"
                : type == LiveScaleNames.minorIndex ? "minor" : LiveScaleNames.scales[type].lowercased()
            return "\(LiveScaleNames.notes[tonic]) \(scaleName)"
        }
        let exact = audioUnit.kernel.scalePitchClasses(keys[0] % 16, keys[0] / 16) == mask
        return exact ? names.prefix(2).joined(separator: " or ") : "Fits " + names.joined(separator: ", ")
    }

    /// Moves the selected notes (all notes when none are selected) to the
    /// nearest pitch `mask` (bit 0 = C) allows, keeping how they were sung.
    func snapToKey(_ mask: UInt16) {
        guard let audioUnit, !notes.isEmpty, mask & 0x0FFF != 0 else { return }
        checkpoint()
        let all = selection.isEmpty
        notes = notes.map { note in
            guard all || selection.contains(note.id) else { return note }
            var snapped = note
            snapped.pitch = audioUnit.kernel.nearestNote(note.pitch, mask)
            return snapped
        }
    }

    /// The pitch classes (bit 0 = C) a key and scale allow, for Live mode's note row.
    func scalePitchClasses(key: Int, scale: Int) -> UInt16 {
        audioUnit?.kernel.scalePitchClasses(Int32(key), Int32(scale)) ?? 0x0FFF
    }

    var hostTempo: Double { audioUnit?.kernel.hostTempo() ?? 120 }
    var hostMeter: HostMeter {
        guard let kernel = audioUnit?.kernel else { return HostMeter() }
        return HostMeter(tempo: kernel.hostTempo(), top: kernel.hostTimeSignatureTop(),
                         bottom: Int(kernel.hostTimeSignatureBottom()), phaseBeats: kernel.hostBarPhaseBeats())
    }

    func midiFileData() -> Data {
        MIDIFileWriter.data(for: notes.sorted { $0.start < $1.start }, tempo: hostTempo)
    }

    // MARK: - Saving and restoring

    private struct Take: Codable {
        var startSample: Int64
        /// 16-bit little-endian PCM.
        var audio: Data
        var firstHop: Int64
        /// Float32 pitch curve, one value per analysis hop.
        var curve: Data
    }

    /// A take recorded at `from` Hz, converted to `to` Hz: same start time,
    /// length, pitch and pitch curve. See Resampler.hpp.
    private static func resampled(take: (start: Int64, samples: [Float], firstHop: Int64, curve: [Float]),
                                  from: Double, to: Double, audioUnit: TracerAudioUnit)
        -> (Int64, [Float], Int64, [Float]) {
        let ratio = to / from
        let start = Int64((Double(take.start) * ratio).rounded())
        let count = Int64((Double(take.samples.count) * ratio).rounded())
        var samples = [Float](repeating: 0, count: Int(count))
        take.samples.withUnsafeBufferPointer { input in
            samples.withUnsafeMutableBufferPointer { output in
                audioUnit.kernel.resampleAudio(input.baseAddress, Int64(input.count), take.start, from, to,
                                     output.baseAddress, start, count)
            }
        }
        let hop = Int64(audioUnit.kernel.hopSize())
        let firstHop = start / hop
        let hopCount = max(0, (start + count + hop - 1) / hop - firstHop)
        var curve = [Float](repeating: 0, count: Int(hopCount))
        take.curve.withUnsafeBufferPointer { input in
            curve.withUnsafeMutableBufferPointer { output in
                audioUnit.kernel.resampleCurve(input.baseAddress, Int64(input.count), take.firstHop, from, to,
                                     output.baseAddress, firstHop, hopCount)
            }
        }
        return (start, samples, firstHop, curve)
    }

    /// Called once the kernel knows the host's sample rate: loads a session
    /// that arrived before it, or `carried` (the recording as it was before
    /// the rate changed), converting the audio to the new rate.
    func renderResourcesDidAllocate(carrying carried: Data?) {
        saveLock.lock()
        let pending = pendingSession
        saveLock.unlock()
        if let session = carried ?? pending {
            restore(from: session)
        }
    }

    private struct Session: Codable {
        var version = 1
        var sampleRate: Double
        var notes: [TracedNote]
        var regions: [RecordedRegion]
        var takes: [Take]
    }

    /// The notes, regions and recorded audio as plugin-state data. Safe on any thread.
    func encodedSession() -> Data? {
        guard let audioUnit else { return nil }
        saveLock.lock()
        let notes = savedNotes
        let regions = savedRegions
        let pending = pendingSession
        saveLock.unlock()
        // A session restored before the host started audio hasn't been loaded yet.
        if let pending { return pending }

        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let takes = regions.map { region -> Take in
            let first = Int64((region.start * sampleRate).rounded(.down))
            let last = Int64((region.end * sampleRate).rounded(.up))
            let count = max(0, last - first)
            var samples = [Float](repeating: 0, count: Int(count))
            audioUnit.kernel.copyAudio(first, &samples, count)
            let pcm = samples.map { Int16(max(-1, min(1, $0)) * Float(Int16.max)).littleEndian }

            let firstHop = first / hop
            let hopCount = max(0, (last + hop - 1) / hop - firstHop)
            var curve = [Float](repeating: 0, count: Int(hopCount))
            audioUnit.kernel.copyCurve(firstHop, &curve, hopCount)
            return Take(startSample: first,
                        audio: pcm.withUnsafeBufferPointer { Data(buffer: $0) },
                        firstHop: firstHop,
                        curve: curve.withUnsafeBufferPointer { Data(buffer: $0) })
        }

        let session = Session(sampleRate: sampleRate, notes: notes, regions: regions, takes: takes)
        return try? PropertyListEncoder().encode(session)
    }

    /// Restores a saved session. If the host hasn't started audio yet, the
    /// session waits for `renderResourcesDidAllocate()`, so its audio is
    /// placed at the sample rate the host actually runs at.
    func restore(from data: Data) {
        guard let audioUnit else { return }
        guard audioUnit.kernelInitialized else {
            saveLock.lock()
            pendingSession = data
            saveLock.unlock()
            return
        }
        guard let session = try? PropertyListDecoder().decode(Session.self, from: data) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let audioUnit = self.audioUnit else { return }
            audioUnit.kernel.clearRecording(CACurrentMediaTime())
            let rate = audioUnit.kernel.sampleRate()
            let from = session.sampleRate > 0 ? session.sampleRate : rate
            for take in session.takes {
                var pcm = [Int16](repeating: 0, count: take.audio.count / MemoryLayout<Int16>.size)
                _ = pcm.withUnsafeMutableBytes { take.audio.copyBytes(to: $0) }
                var samples = pcm.map { Float(Int16(littleEndian: $0)) / Float(Int16.max) }
                var curve = [Float](repeating: 0, count: take.curve.count / MemoryLayout<Float>.size)
                _ = curve.withUnsafeMutableBytes { take.curve.copyBytes(to: $0) }
                var startSample = take.startSample
                var firstHop = take.firstHop
                if from != rate {
                    (startSample, samples, firstHop, curve) = Self.resampled(take: (take.startSample, samples, take.firstHop, curve),
                                                                             from: from, to: rate, audioUnit: audioUnit)
                }
                samples.withUnsafeBufferPointer {
                    audioUnit.kernel.loadAudio(startSample, $0.baseAddress, Int64($0.count))
                }
                curve.withUnsafeBufferPointer {
                    audioUnit.kernel.loadCurve(firstHop, $0.baseAddress, Int64($0.count))
                }
            }
            self.saveLock.lock()
            self.pendingSession = nil
            self.saveLock.unlock()
            self.openNotes = [:]
            self.curveCache = [:]
            self.liveRegion = nil
            self.selection = []
            self.regions = session.regions
            self.notes = session.notes
            self.clearHistory()
            self.publish()
        }
    }
}
