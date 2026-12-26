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
    /// The whole take's correction: what Character and the knobs set with no
    /// notes selected, and what newly captured notes get.
    @Published private(set) var takeCorrection = NoteCorrection.asSung {
        didSet { needsPublish = true }
    }
    /// The whole take's gain, set like `takeCorrection`.
    @Published private(set) var takeGainDb = 0.0 {
        didSet { needsPublish = true }
    }
    /// The key Live mode's Auto scale has settled on, or nil before it has.
    @Published private(set) var liveAutoKey: (tonic: Int, minor: Bool)?
    /// Earlier states to go back to, newest last, and ones undone.
    @Published private var undoStack: [EditState] = []
    @Published private var redoStack: [EditState] = []
    /// The region being recorded right now, growing with the record head.
    @Published private(set) var liveRegion: RecordedRegion?
    /// Notes are being found again after a Note Detection change, and it's taking a moment.
    @Published private(set) var isFindingNotes = false
    /// The host's tempo and time signature, for the bar lines.
    @Published private(set) var hostMeter = HostMeter()
    /// Where the host's loop starts and ends, in seconds, or nil when it's off.
    @Published private(set) var hostLoop: Range<Double>?

    let transport = TracerTransport()

    private weak var audioUnit: TracerAudioUnit?
    private var timer: Timer?
    private var lastHostLog: CFTimeInterval = 0
    private var lastGapFill: CFTimeInterval = 0
    private var gapFillRunning = false
    private static let hostLog = Logger(subsystem: "com.tracer.Tracer.TracerExtension", category: "host")
    private var needsPublish = true
    private var openNotes: [UInt32: UUID] = [:]
    /// The notes captured by the pass being recorded.
    private var segmentNotes: Set<UUID> = []

    // Keep Notes: capturing again only adds notes where there are none.
    /// Whether the pass being recorded keeps existing notes. Set when it
    /// starts, so turning the switch mid-pass waits for the next one.
    private var passKeepsNotes = true
    /// Keep Notes as last published to the render thread.
    private var publishedKeepNotes: Bool?
    /// Where deleted notes were sung. They stay deleted when that stretch is
    /// captured again, and their audio stays so undo can bring them back.
    private var deletedRegions: [RecordedRegion] = []
    /// Ended passes still being traced, whose audio mustn't change until then.
    private var pendingTraces: [Int: RecordedRegion] = [:]
    /// Captured notes the undo history doesn't have yet; see `fileCapturedNotes()`.
    private var unfiledNotes: Set<UUID> = []
    /// Counts passes and imports, and keeps the last few that replaced what
    /// was there, so a trace that finishes late leaves those stretches alone.
    private var passNumber = 0
    private var replacedRegions: [(number: Int, region: RecordedRegion)] = []
    /// Goes up when the whole recording is swapped, so late traces are dropped.
    private var recordingNumber = 0

    // Later passes over kept notes; see `compare(_:sungIn:)`.
    private var passRuns: [PassRun] = []
    private var octaveVotes = OctaveVotes()
    /// Some notes come from a session saved before octaves were checked.
    private var hasUncheckedNotes = false

    // Note Detection changes; see `findNotesAgain()`.
    private var detectionChanged = false
    private var isSearching = false
    /// When searching began. Searches that follow on from each other, as a
    /// knob keeps turning, count as one.
    private var findingSince: CFTimeInterval?

    // A copy of the model for saving from any thread.
    private let saveLock = NSLock()
    private var savedNotes: [TracedNote] = []
    private var savedRegions: [RecordedRegion] = []
    private var savedDeletedRegions: [RecordedRegion] = []
    private var savedCorrection = NoteCorrection.asSung
    private var savedGainDb = 0.0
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
        collectPassAudio()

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
            let lastEnd = live.end
            live.end = audioUnit.kernel.recordHeadSeconds()
            liveRegion = live
            if !passKeepsNotes { replaceNotes(sungIn: live, since: lastEnd) }
            for uuid in openNotes.values {
                guard let index = notes.firstIndex(where: { $0.id == uuid }) else { continue }
                let openEnd = liveNoteEnd(live.end - Self.analysisLag, start: notes[index].sourceStart)
                if notes[index].end < openEnd {
                    notes[index].end = openEnd
                    notes[index].sourceEnd = openEnd
                }
            }
        }
        fillGaps()
        updateHostMeter()
        if detectionChanged, !isSearching, liveRegion == nil, pendingTraces.isEmpty {
            findNotesAgain()
        }
        if hasUncheckedNotes, !detectionChanged, !isSearching, liveRegion == nil, pendingTraces.isEmpty {
            checkSavedOctaves()
        }
        let slow = findingSince.map { CACurrentMediaTime() - $0 > 0.3 } ?? false
        if isFindingNotes != slow { isFindingNotes = slow }

        if needsPublish || keepsNotes != publishedKeepNotes {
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
        let loopStart = kernel.hostLoopStartBeats()
        let loopEnd = kernel.hostLoopEndBeats()
        Self.hostLog.debug("blocks=\(blocks) flags=\(flags) position=\(position) beat=\(beat) tempo=\(meter.tempo) meter=\(meter.top)/\(meter.bottom) barPhase=\(meter.phaseBeats) loop=\(loopStart)-\(loopEnd) moving=\(moving) mode=\(mode) bypassed=\(bypassed) recording=\(recording) takes=\(takes) cycles=\(cycles) peak=\(peak) notes=\(self.notes.count)")
    }

    /// Mirrors TraceEvent::Kind in EditModel.hpp.
    private enum EventKind: Int32 {
        case noteStart = 0, noteEnd = 1, segmentStart = 2, segmentEnd = 3
    }

    private func handle(_ event: TraceEvent) {
        switch EventKind(rawValue: event.kind) {
        case .segmentStart:
            liveRegion = nil
            passKeepsNotes = keepsNotes
            passNumber += 1
            // New audio replaces what older note lists pointed at.
            if !passKeepsNotes { clearHistory() }
            liveRegion = RecordedRegion(start: event.time, end: event.time)
            segmentNotes = []
        case .segmentEnd:
            let region = RecordedRegion(start: liveRegion?.start ?? event.time, end: event.time)
            if !passKeepsNotes {
                replaceNotes(sungIn: region, since: liveRegion?.end ?? region.start)
                noteReplaced(region)
            }
            let captured = passKeepsNotes ? regions : []
            let sung = takePassAudio(sungIn: region)
            if passKeepsNotes, let sung { compare(sung, sungIn: region) }
            regions = RecordedRegion.merged(regions + [region])
            liveRegion = nil
            openNotes = [:]
            let ids = segmentNotes
            segmentNotes = []
            retrace(region, replacing: ids, captured: captured)
        case .noteStart:
            // Where an earlier pass has been, its notes stay. Anything new
            // there is added by fillGaps() and the trace after the pass.
            if passKeepsNotes, regions.contains(where: { $0.start <= event.time && event.time < $0.end }) { return }
            let note = editState.withTakeSettings(
                TracedNote(sourceStart: event.time, sourceEnd: event.time + TracedNote.minimumLength,
                           center: event.value, velocity: Double(event.velocity) * 127))
            openNotes[event.id] = note.id
            segmentNotes.insert(note.id)
            unfiledNotes.insert(note.id)
            notes.append(note)
        case .noteEnd:
            guard let uuid = openNotes.removeValue(forKey: event.id),
                  let index = notes.firstIndex(where: { $0.id == uuid }) else { return }
            var note = notes[index]
            let end = liveNoteEnd(event.time, start: note.sourceStart)
            note.end = end
            note.sourceEnd = end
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

    /// The Keep Notes switch, or for a pass under way, how it was when the pass began.
    private var keepsNotes: Bool {
        if liveRegion != nil { return passKeepsNotes }
        return (audioUnit?.kernel.getParameter(TracerParameterAddress.keepNotes.rawValue) ?? 1) >= 0.5
    }

    /// Where a live note that began at `start` and has reached `end` stops:
    /// no later than the next stretch an earlier pass captured.
    private func liveNoteEnd(_ end: Double, start: Double) -> Double {
        guard passKeepsNotes, let next = regions.first(where: { $0.start > start }) else { return end }
        return min(end, next.start)
    }

    /// Remembers that `region`'s audio was just replaced, for traces of earlier audio.
    private func noteReplaced(_ region: RecordedRegion) {
        replacedRegions = replacedRegions.suffix(15) + [(passNumber, region)]
    }

    /// The complete notes in a trace of audio that already exists.
    private static func tracedNotes(from events: [TraceEvent]) -> [TracedNote] {
        var started: [UInt32: TraceEvent] = [:]
        var traced: [TracedNote] = []
        for event in events {
            switch EventKind(rawValue: event.kind) {
            case .noteStart:
                started[event.id] = event
            case .noteEnd:
                guard let start = started.removeValue(forKey: event.id),
                      event.time - start.time >= TracedNote.minimumLength * 2 else { continue }
                traced.append(TracedNote(sourceStart: start.time, sourceEnd: event.time,
                                         center: event.value, velocity: Double(start.velocity) * 127,
                                         otherOctave: Double(start.otherOctave)))
            default:
                break
            }
        }
        return traced
    }

    /*
     Record mode traces hop by hop as you sing, so MIDI can go out live. Once
     the take ends it's traced again with all of it in view (PitchTrack.hpp),
     which finds the notes more accurately, and those notes and that pitch
     curve replace the live ones, except live notes edited first.
     `captured` is what earlier passes had recorded, when this one kept their notes.
     */
    private func retrace(_ region: RecordedRegion, replacing ids: Set<UUID>, captured: [RecordedRegion]) {
        guard let audioUnit, !ids.isEmpty || !captured.isEmpty else { return }
        let sampleRate = audioUnit.kernel.sampleRate()
        guard let (first, samples) = capturedAudio(in: region) else { return }
        let liveNotes = notes.filter { ids.contains($0.id) }

        let options = traceOptions(for: region)
        let pass = passNumber
        let recording = recordingNumber
        pendingTraces[pass] = region
        Task { @MainActor [weak self] in
            let take = await Task.detached(priority: .userInitiated) { [options] in
                AudioImport.trace(samples, sampleRate: sampleRate, startSample: first, options: options)
            }.value
            guard let self, self.recordingNumber == recording else { return }
            self.pendingTraces[pass] = nil
            self.needsPublish = true
            self.apply(take, pass: pass, replacing: liveNotes, captured: captured)
        }
    }

    /// The audio captured in `region`, from the start of an analysis hop.
    private func capturedAudio(in region: RecordedRegion) -> (first: Int64, samples: [Float])? {
        guard let audioUnit else { return nil }
        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let first = Int64((region.start * sampleRate).rounded(.down)) / hop * hop
        let count = Int64((region.end * sampleRate).rounded(.up)) - first
        guard count > hop else { return nil }
        var samples = [Float](repeating: 0, count: Int(count))
        audioUnit.kernel.copyAudio(first, &samples, count)
        return (first, samples)
    }

    // MARK: - Listening to later passes

    /// What one pass sang, without the gaps the recording has where notes are kept.
    private struct PassRun {
        var start: Int64
        var end: Int64
        var samples: [Float]
    }
    /// Passes longer than this aren't compared, so a long take isn't held in memory twice.
    private static let longestPass = 300.0

    private func collectPassAudio() {
        guard let audioUnit else { return }
        let sampleRate = audioUnit.kernel.sampleRate()
        var block = PassAudioBlock()
        while audioUnit.kernel.nextPassAudio(&block) {
            var samples = [Float](repeating: 0, count: Int(block.count))
            audioUnit.kernel.readPassAudio(&samples, block.count)
            // Hosts round where they are, so a take can skip or repeat a few samples.
            let step = passRuns.last.map { block.start - $0.end }
            guard let step, abs(step) <= Int64(0.01 * sampleRate), abs(step) < block.count else {
                passRuns.append(PassRun(start: block.start, end: block.start + block.count, samples: samples))
                continue
            }
            let last = passRuns.count - 1
            passRuns[last].end = block.start + block.count
            if Double(passRuns[last].end - passRuns[last].start) > Self.longestPass * sampleRate {
                passRuns[last].samples = []
            } else {
                passRuns[last].samples += [Float](repeating: 0, count: Int(max(0, step)))
                passRuns[last].samples += samples.dropFirst(Int(max(0, -step)))
            }
        }
    }

    /// The audio of the pass that just ended, or nil if some of it was missed or it was too long.
    private func takePassAudio(sungIn region: RecordedRegion) -> PassRun? {
        guard let audioUnit else { return nil }
        collectPassAudio()
        let sampleRate = audioUnit.kernel.sampleRate()
        // The next pass may have begun already.
        let index = passRuns.firstIndex {
            abs(Double($0.start) / sampleRate - region.start) < 0.05 && abs(Double($0.end) / sampleRate - region.end) < 0.05
        }
        defer { passRuns.removeFirst(index.map { $0 + 1 } ?? max(0, passRuns.count - 1)) }
        guard let index, passRuns[index].samples.count == Int(passRuns[index].end - passRuns[index].start) else { return nil }
        return passRuns[index]
    }

    /*
     Keep Notes leaves the notes that are there alone, but a pass that sings
     them again can still say which octave a doubtful one is in (see
     OctaveVotes.swift). Traces the pass off the main thread and settles what it can.
     */
    private func compare(_ run: PassRun, sungIn region: RecordedRegion) {
        guard let audioUnit else { return }
        let doubtful = notes.contains {
            $0.isDoubtful && $0.isWhereTraced && $0.sourceStart < region.end && $0.sourceEnd > region.start
        }
        guard doubtful else { return }
        let sampleRate = audioUnit.kernel.sampleRate()
        let hop = Int64(audioUnit.kernel.hopSize())
        let first = (run.start + hop - 1) / hop * hop
        let samples = Array(run.samples.dropFirst(Int(first - run.start)))
        guard samples.count > Int(hop) else { return }
        let options = traceOptions(for: region)
        let recording = recordingNumber
        Task { @MainActor [weak self] in
            let take = await Task.detached(priority: .utility) { [options] in
                AudioImport.trace(samples, sampleRate: sampleRate, startSample: first, options: options)
            }.value
            guard let self, self.recordingNumber == recording, let audioUnit = self.audioUnit else { return }
            let verdicts = self.octaveVotes.count(Self.tracedNotes(from: take.events),
                                                  for: self.notes.filter(\.isWhereTraced)) { note in
                let start = max(first, Int64(note.sourceStart * sampleRate))
                let end = min(first + Int64(samples.count), Int64(note.sourceEnd * sampleRate))
                guard end > start else { return false }
                var kept = [Float](repeating: 0, count: Int(end - start))
                audioUnit.kernel.copyAudio(start, &kept, end - start)
                return !OctaveVotes.isSameRecording(kept, Array(samples[Int(start - first)..<Int(end - first)]))
            }
            guard !verdicts.isEmpty else { return }
            // Like capturing, not an edit: undo keeps it.
            self.notes = self.notes.settlingOctaves(verdicts)
            self.changeHistory { $0.notes = $0.notes.settlingOctaves(verdicts) }
        }
    }

    /// Marks the doubtful notes of a session saved before Tracer checked
    /// octaves, by tracing its audio again. Nothing else about them changes.
    private func checkSavedOctaves() {
        hasUncheckedNotes = false
        guard let audioUnit else { return }
        let takes = regions.compactMap { region in
            capturedAudio(in: region).map { (first: $0.first, samples: $0.samples, options: traceOptions(for: region)) }
        }
        guard !takes.isEmpty else { return }
        let sampleRate = audioUnit.kernel.sampleRate()
        let recording = recordingNumber
        Task { @MainActor [weak self] in
            let traced = await Task.detached(priority: .utility) {
                takes.map { AudioImport.trace($0.samples, sampleRate: sampleRate, startSample: $0.first, options: $0.options) }
            }.value
            guard let self, self.recordingNumber == recording else { return }
            let found = traced.flatMap { Self.tracedNotes(from: $0.events) }
            let open = Set(self.openNotes.values)
            func check(_ notes: [TracedNote]) -> [TracedNote] {
                notes.filter { !open.contains($0.id) }.checkingOctaves(against: found) + notes.filter { open.contains($0.id) }
            }
            self.notes = check(self.notes)
            self.changeHistory { $0.notes = check($0.notes) }
        }
    }

    // MARK: - Finding notes again

    /// Call when the person changes a Note Detection setting: the notes in
    /// what's already captured are found again with it. Not for changes from
    /// the host, so opening a project leaves its notes alone.
    func noteDetectionChanged() {
        detectionChanged = true
    }

    /*
     Traces everything captured again with the settings as they are now, off
     the main thread. Settings changed meanwhile start another round when this
     one ends (see `poll()`), so the notes follow a knob as it turns.
     */
    private func findNotesAgain() {
        detectionChanged = false
        guard let audioUnit else { return }
        let takes = regions.compactMap { region in
            capturedAudio(in: region).map { (first: $0.first, samples: $0.samples, options: traceOptions(for: region)) }
        }
        guard !takes.isEmpty else {
            findingSince = nil
            return
        }
        let sampleRate = audioUnit.kernel.sampleRate()
        let shortest = max(0.12, traceOptions().minimumNoteSeconds)
        let pass = passNumber
        let recording = recordingNumber
        isSearching = true
        if findingSince == nil { findingSince = CACurrentMediaTime() }
        Task { @MainActor [weak self] in
            let traced = await Task.detached(priority: .userInitiated) {
                takes.map { AudioImport.trace($0.samples, sampleRate: sampleRate, startSample: $0.first, options: $0.options) }
            }.value
            guard let self else { return }
            self.isSearching = false
            if !self.detectionChanged { self.findingSince = nil }
            guard self.recordingNumber == recording else { return }
            guard self.passNumber == pass else {
                self.findingSince = nil
                self.detectionChanged = true  // more was captured meanwhile
                return
            }
            self.replaceUneditedNotes(with: traced, shortest: shortest)
        }
    }

    /// Swaps the notes nobody has edited for newly found ones. Like capturing,
    /// this isn't an edit, so every state in the undo history gets them too.
    @MainActor
    private func replaceUneditedNotes(with takes: [AudioImport.Take], shortest: Double) {
        guard let audioUnit else { return }
        fileCapturedNotes()
        let found = takes.flatMap { Self.tracedNotes(from: $0.events) }
        let (state, taken) = editState.replacingUneditedNotes(with: found, in: regions, shortest: shortest)
        for take in takes {
            loadCurve(of: take, into: audioUnit) { start, end in
                !taken.contains { $0.start < end && $0.end > start }
            }
        }
        curveCache = [:]
        needsPublish = true

        changeHistory { $0 = $0.replacingUneditedNotes(with: found, in: regions, shortest: shortest).state }
        deletedRegions = state.deletedRegions
        let ids = Set(state.notes.map(\.id))
        guard ids != Set(notes.map(\.id)) else { return }
        notes = state.notes
        selection.formIntersection(ids)
    }

    /// The live tracer's settings, for tracing the audio captured in `region`
    /// again. The notes around it help tell a pitch from its octave.
    private func traceOptions(for region: RecordedRegion) -> TraceOptions {
        var options = traceOptions()
        options.nearbyPitch = notes.pitchNear(region)
        return options
    }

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
        options.noteSplit = Double(audioUnit.kernel.getParameter(TracerParameterAddress.noteSplit.rawValue))
        options.minimumNoteSeconds = Double(audioUnit.kernel.getParameter(TracerParameterAddress.minimumNote.rawValue)) / 1000
        options.joinGapSeconds = Double(audioUnit.kernel.getParameter(TracerParameterAddress.joinGaps.rawValue)) / 1000
        return options
    }

    /*
     The live tracer decides hop by hop and can miss a note that the
     whole-take tracer would find, which then only appeared when the take
     ended. While capturing, the last few seconds are traced again every
     second and a half, off the main thread, and any complete note found
     where there is nothing yet is added. The end-of-take re-trace still
     replaces them all.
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
        var options = traceOptions(for: RecordedRegion(start: windowStart, end: windowEnd))
        options.checksOctaves = false  // the trace once the take ends does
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
        // An ended pass still being traced will add its own notes.
        let taken = RecordedRegion.merged(notes.sungRegions() + deletedRegions + pendingTraces.values)
        let missed = Self.tracedNotes(from: take.events).filter { note in
            note.sourceEnd < end && !taken.contains { $0.start < note.sourceEnd && $0.end > note.sourceStart }
        }
        guard !missed.isEmpty else { return }
        segmentNotes.formUnion(missed.map(\.id))
        unfiledNotes.formUnion(missed.map(\.id))
        notes += missed.map(editState.withTakeSettings)
    }

    /*
     Swaps an ended pass's live notes for the ones its whole-take trace found.
     Notes that were already there, and live notes edited since, stay as they
     are; the trace only fills in around them. In a loop with Keep Notes off
     the next pass has already started over this one's beginning, and that
     part belongs to the new pass, so it's left alone too.
     */
    @MainActor
    private func apply(_ take: AudioImport.Take, pass: Int, replacing liveNotes: [TracedNote],
                       captured: [RecordedRegion]) {
        guard let audioUnit else { return }
        // Later passes that replaced audio, and what the one being recorded
        // does before the next poll.
        var replacedSince = replacedRegions.filter { $0.number > pass }.map(\.region)
        if let live = liveRegion, !passKeepsNotes {
            replacedSince.append(RecordedRegion(start: live.start, end: live.end + 0.25))
        }
        func isCurrent(from start: Double, to end: Double) -> Bool {
            replacedSince.allSatisfy { end <= $0.start || start >= $0.end }
        }
        let traced = Self.tracedNotes(from: take.events)
        // If the whole-take tracer heard nothing the live one did, keep the live notes.
        guard !traced.isEmpty else { return }
        let unedited = Dictionary(uniqueKeysWithValues: liveNotes.map { ($0.id, $0) })
        let replaced = Set(notes.filter { note in
            // Choosing a Character or Gain for the whole take isn't an edit to the note.
            guard let live = unedited[note.id], note == live || note == editState.withTakeSettings(live) else { return false }
            return isCurrent(from: note.sourceStart, to: note.sourceEnd)
        }.map(\.id))
        var staying = notes.filter { !replaced.contains($0.id) }
        let taken = RecordedRegion.merged(staying.sungRegions() + deletedRegions)
        let completed = staying.completeCutOffNotes(from: traced, taken: taken, captured: captured)
        let nowTaken = RecordedRegion.merged(staying.sungRegions() + deletedRegions)
        let added = traced.compactMap { note in
            isCurrent(from: note.sourceStart, to: note.sourceEnd)
                ? [TracedNote].newPart(of: note, taken: nowTaken, captured: captured) : nil
        }.map(editState.withTakeSettings)
        loadCurve(of: take, into: audioUnit) { start, end in
            isCurrent(from: start, to: end) && !taken.contains { $0.start < end && $0.end > start }
        }
        curveCache = [:]
        guard !added.isEmpty || !replaced.isEmpty || !completed.isEmpty else { return }
        notes = staying + added
        selection.subtract(replaced)
        unfiledNotes.subtract(replaced)
        removeFromHistory(replaced)
        unfiledNotes.formUnion(added.map(\.id))
        unfiledNotes.formUnion(completed)
        fileCapturedNotes()
    }

    /// Loads the take's pitch curve, in runs of hops `isAllowed` allows.
    private func loadCurve(of take: AudioImport.Take, into audioUnit: TracerAudioUnit,
                           where isAllowed: (Double, Double) -> Bool) {
        let hopSeconds = Double(audioUnit.kernel.hopSize()) / audioUnit.kernel.sampleRate()
        take.curve.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var runStart: Int?
            for index in 0...buffer.count {
                let time = Double(take.firstHop + Int64(index)) * hopSeconds
                if index < buffer.count && isAllowed(time, time + hopSeconds) {
                    if runStart == nil { runStart = index }
                } else if let first = runStart {
                    audioUnit.kernel.loadCurve(take.firstHop + Int64(first), base + first, Int64(index - first))
                    runStart = nil
                }
            }
        }
    }

    /// With Keep Notes off, recording over audio replaces it, so notes sung
    /// there go. `lastEnd` is how far the pass had come when last asked.
    private func replaceNotes(sungIn region: RecordedRegion, since lastEnd: Double) {
        if region.end > lastEnd {
            let replaced = [RecordedRegion(start: lastEnd, end: region.end)]
            deletedRegions = RecordedRegion.subtracting(replaced, from: deletedRegions)
            changeHistory { $0.deletedRegions = RecordedRegion.subtracting(replaced, from: $0.deletedRegions) }
        }
        let kept = notes.removingNotes(sungIn: region, keeping: segmentNotes)
        if kept.count != notes.count {
            notes = kept
        }
    }

    /// What Capture mustn't record over: where notes were sung (with room for
    /// their edges), where deleted ones were, and passes still being traced.
    private func keptRegions() -> [RecordedRegion] {
        let kept = notes.filter { !segmentNotes.contains($0.id) }.sungRegions(padding: 0.02)
        return RecordedRegion.intersection(RecordedRegion.merged(kept + deletedRegions + pendingTraces.values), regions)
    }

    private func publish() {
        needsPublish = false
        let keeping = keepsNotes
        publishedKeepNotes = keeping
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
        let keptData = keeping ? keptRegions().map(\.data) : []
        noteData.withUnsafeBufferPointer { notePointer in
            regionData.withUnsafeBufferPointer { regionPointer in
                drawn.withUnsafeBufferPointer { drawnPointer in
                    keptData.withUnsafeBufferPointer { keptPointer in
                        audioUnit?.kernel.publishEdits(notePointer.baseAddress, Int32(notePointer.count),
                                                       regionPointer.baseAddress, Int32(regionPointer.count),
                                                       drawnPointer.baseAddress, Int32(drawnPointer.count),
                                                       keptPointer.baseAddress, Int32(keptPointer.count))
                    }
                }
            }
        }
        saveLock.lock()
        savedNotes = notes
        savedRegions = RecordedRegion.merged(allRegions)
        savedDeletedRegions = deletedRegions
        savedCorrection = takeCorrection
        savedGainDb = takeGainDb
        saveLock.unlock()
    }

    // MARK: - Undo

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    private var editState: EditState {
        EditState(notes: notes, deletedRegions: deletedRegions, takeCorrection: takeCorrection, takeGainDb: takeGainDb)
    }

    /*
     Remembers everything as it is now, before an edit. A gesture or
     command calls this once at its start; changes with the same
     `coalescing` key less than a second apart (one knob being turned)
     share one checkpoint.
     */
    func checkpoint(coalescing key: String? = nil) {
        fileCapturedNotes()
        let now = CACurrentMediaTime()
        if let key, let last = lastCheckpoint, last.key == key, now - last.time < 1 {
            lastCheckpoint = (key, now)
            return
        }
        lastCheckpoint = key.map { ($0, now) }
        undoStack.append(editState)
        if undoStack.count > Self.undoLimit {
            undoStack.removeFirst()
        }
        redoStack = []
    }

    func undo() {
        fileCapturedNotes()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(editState)
        restore(previous)
    }

    func redo() {
        fileCapturedNotes()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(editState)
        restore(next)
    }

    private func restore(_ state: EditState) {
        lastCheckpoint = nil
        // Notes being sung right now aren't the history's to change.
        let open = Set(openNotes.values)
        notes = state.notes.filter { !open.contains($0.id) } + notes.filter { open.contains($0.id) }
        selection = selection.intersection(notes.map(\.id))
        deletedRegions = state.deletedRegions
        takeCorrection = state.takeCorrection
        takeGainDb = state.takeGainDb
    }

    /*
     Capturing isn't an edit, so undoing one mustn't take captured notes away.
     This adds the finished ones to every remembered state, except where
     that state has deleted them, before the history is next used.
     */
    private func fileCapturedNotes() {
        let open = Set(openNotes.values)
        let finished = notes.filter { unfiledNotes.contains($0.id) && !open.contains($0.id) }
        unfiledNotes.formIntersection(open)
        guard !finished.isEmpty else { return }
        removeFromHistory(Set(finished.map(\.id)))
        let now = editState
        changeHistory { $0.file(finished, from: now) }
    }

    private func removeFromHistory(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        changeHistory { state in state.notes.removeAll { ids.contains($0.id) } }
    }

    /// Changes every remembered state, for what isn't an edit.
    private func changeHistory(_ change: (inout EditState) -> Void) {
        func changed(_ states: [EditState]) -> [EditState] {
            states.map { state in
                var state = state
                change(&state)
                return state
            }
        }
        if !undoStack.isEmpty { undoStack = changed(undoStack) }
        if !redoStack.isEmpty { redoStack = changed(redoStack) }
    }

    /// Recording with Keep Notes off, importing audio, clearing or loading a
    /// session changes the audio the notes play, so older note lists can't come back.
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

    /// A made-up note with the whole take's settings, for the knobs to show and change.
    var takeStandIn: TracedNote {
        editState.withTakeSettings(TracedNote(sourceStart: 0, sourceEnd: 1, center: 60))
    }

    /// Applies `change` to every selected note, or with none selected to the
    /// whole take, including notes captured later.
    /// `coalescing` names the control, so a continuous turn is one undo step.
    func updateNotes(coalescing key: String? = nil, _ change: (inout TracedNote) -> Void) {
        checkpoint(coalescing: key)
        let all = selection.isEmpty
        if all {
            var standIn = takeStandIn
            change(&standIn)
            takeCorrection = standIn.correction
            takeGainDb = standIn.gainDb
        }
        notes = notes.map { note in
            guard all || selection.contains(note.id) else { return note }
            var edited = note
            change(&edited)
            return edited
        }
    }

    /// Moves the selected notes up or down together, keeping them in `range`.
    /// Presses in quick succession, or a key held down, are one undo step.
    func transposeSelected(bySemitones semitones: Double, within range: ClosedRange<Double>) {
        guard let moved = notes.transposing(selection, bySemitones: semitones, within: range) else { return }
        checkpoint(coalescing: "transpose \(selection.hashValue)")
        notes = moved
    }

    /// Puts right the octave the selected notes were heard in, without changing their sound.
    func moveHeardOctave(bySemitones semitones: Double) {
        guard !selection.isEmpty else { return }
        checkpoint()
        notes = notes.map { selection.contains($0.id) ? $0.heardOctave(movedBy: semitones) : $0 }
    }

    /// Takes the mark off the selected notes: the octave they were heard in is right.
    func confirmHeardOctave() {
        guard !selection.isEmpty else { return }
        checkpoint()
        notes = notes.map { note in
            guard selection.contains(note.id) else { return note }
            var confirmed = note
            confirmed.otherOctave = 0
            return confirmed
        }
    }

    func deleteSelected() {
        guard !selection.isEmpty else { return }
        checkpoint()
        let recorded = RecordedRegion.merged(regions + (liveRegion.map { [$0] } ?? []))
        deletedRegions = RecordedRegion.merged(
            deletedRegions + RecordedRegion.intersection(selectedNotes.sungRegions(), recorded))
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
        options.noteSplit = Double(audioUnit.kernel.getParameter(TracerParameterAddress.noteSplit.rawValue))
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
            deletedRegions = RecordedRegion.subtracting([region], from: deletedRegions)
            passNumber += 1
            noteReplaced(region)
        }
        curveCache = [:]
        notes += Self.tracedNotes(from: take.events).map(editState.withTakeSettings)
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
        forgetCapture()
    }

    /// The recording was swapped or cleared: drops what's known about capturing the old one.
    private func forgetCapture() {
        recordingNumber += 1
        pendingTraces = [:]
        replacedRegions = []
        deletedRegions = []
        unfiledNotes = []
        passRuns = []
        octaveVotes = OctaveVotes()
        hasUncheckedNotes = false
        detectionChanged = false
        needsPublish = true
    }

    // MARK: - Pitch curves for drawing

    private struct CachedCurve {
        let sourceStart: Double
        let sourceEnd: Double
        let octaveOffset: Double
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
        if let cached = curveCache[note.id], cached.sourceStart == note.sourceStart, cached.sourceEnd == note.sourceEnd,
           cached.octaveOffset == note.octaveOffset {
            return (firstSeconds, hopSeconds, cached.values)
        }
        let count = max(0, Int64((note.sourceEnd / hopSeconds).rounded(.up)) - firstHop)
        var values = [Float](repeating: 0, count: Int(count))
        audioUnit.kernel.copyCurve(firstHop, &values, count)
        if note.octaveOffset != 0 {
            values = values.map { $0 > 0 ? $0 + Float(note.octaveOffset) : 0 }
        }
        if !openNotes.values.contains(note.id) {
            curveCache[note.id] = CachedCurve(sourceStart: note.sourceStart, sourceEnd: note.sourceEnd,
                                                octaveOffset: note.octaveOffset, values: values)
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

    /// Sets a Character's correction on the selected notes, or with none
    /// selected on the whole take, including notes captured later.
    func apply(_ correction: NoteCorrection) {
        updateNotes { $0.correction = correction }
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

    /// The key Auto has settled on from the singing. Before it has, nil, or with
    /// `orNotes` the traced notes' key, which Play and Snap to Key go by.
    func autoKey(orNotes: Bool) -> (tonic: Int, minor: Bool)? {
        liveAutoKey ?? (orNotes ? detectedKey() : nil)
    }

    /// The pitch classes (bit 0 = C) the Key and Scale settings allow in Play.
    /// Auto means the key it has settled on, or the traced notes' key before it has.
    func chosenPitchClasses(key: Int, scale: Int) -> UInt16 {
        guard scale == LiveScaleNames.autoIndex else { return scalePitchClasses(key: key, scale: scale) }
        guard let found = autoKey(orNotes: true) else { return 0x0FFF }
        return scalePitchClasses(key: found.tonic,
                                 scale: found.minor ? LiveScaleNames.minorIndex : LiveScaleNames.majorIndex)
    }

    var hostTempo: Double { audioUnit?.kernel.hostTempo() ?? 120 }

    private func updateHostMeter() {
        guard let kernel = audioUnit?.kernel else { return }
        var meter = HostMeter(tempo: kernel.hostTempo(), top: kernel.hostTimeSignatureTop(),
                              bottom: Int(kernel.hostTimeSignatureBottom()), phaseBeats: kernel.hostBarPhaseBeats())
        // Rounding in the host's position mustn't redraw the roll as it plays.
        if abs(meter.phaseBeats - hostMeter.phaseBeats) < 1.0e-6 { meter.phaseBeats = hostMeter.phaseBeats }
        if meter != hostMeter { hostMeter = meter }

        let start = kernel.hostLoopStartBeats(), end = kernel.hostLoopEndBeats()
        let loop = start < end ? meter.seconds(atBeat: start)..<meter.seconds(atBeat: end) : nil
        if loop != hostLoop { hostLoop = loop }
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
        /// Where deleted notes were sung; missing from sessions saved before Keep Notes.
        var deletedRegions: [RecordedRegion]?
        /// Missing from sessions saved before Character was remembered.
        var takeCorrection: NoteCorrection?
        /// Missing from sessions saved before Gain was remembered for the take.
        var takeGainDb: Double?
    }

    /// The notes, regions and recorded audio as plugin-state data. Safe on any thread.
    func encodedSession() -> Data? {
        guard let audioUnit else { return nil }
        saveLock.lock()
        let notes = savedNotes
        let regions = savedRegions
        let deleted = savedDeletedRegions
        let correction = savedCorrection
        let gainDb = savedGainDb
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

        let session = Session(sampleRate: sampleRate, notes: notes, regions: regions, takes: takes,
                              deletedRegions: deleted, takeCorrection: correction, takeGainDb: gainDb)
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
            self.forgetCapture()
            self.hasUncheckedNotes = session.notes.contains { $0.otherOctave == nil }
            self.deletedRegions = session.deletedRegions ?? []
            self.takeCorrection = session.takeCorrection ?? session.notes.sharedCorrection ?? .asSung
            self.takeGainDb = session.takeGainDb ?? session.notes.sharedGainDb ?? 0
            self.publish()
        }
    }
}
