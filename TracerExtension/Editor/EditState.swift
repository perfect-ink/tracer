/// Everything an edit can change, so undo puts all of it back: the notes,
/// where deleted ones were sung, and the settings made for the whole take.
struct EditState {
    var notes: [TracedNote]
    /// Where deleted notes were sung. Must be merged.
    var deletedRegions: [RecordedRegion]
    var takeCorrection: NoteCorrection
    var takeGainDb: Double

    /// The note with the whole take's settings, as a newly found one gets them.
    func withTakeSettings(_ note: TracedNote) -> TracedNote {
        var note = note.corrected(by: takeCorrection)
        note.gainDb = takeGainDb
        return note
    }

    /// Adds notes captured since this state, which `now` has, except where this
    /// state has deleted them. They get its settings for the whole take.
    mutating func file(_ captured: [TracedNote], from now: EditState) {
        notes += captured.filter { !hasDeleted($0) }.map { $0 == now.withTakeSettings($0) ? withTakeSettings($0) : $0 }
    }

    /// Whether most of where this note was sung is deleted.
    private func hasDeleted(_ note: TracedNote) -> Bool {
        let whole = RecordedRegion(start: note.sourceStart, end: note.sourceEnd)
        let deleted = RecordedRegion.intersection([whole], deletedRegions).reduce(0) { $0 + $1.end - $1.start }
        return deleted > 0.5 * (whole.end - whole.start)
    }

    /*
     Swaps the notes nobody has edited, sung inside `regions`, for newly
     `found` ones. Edited notes stay as they are, deleted ones stay deleted,
     and new notes only fill in around both; a leftover under `shortest`
     seconds isn't a note. A note that comes out the same stays the same note,
     so it keeps its place in the selection. `taken` is where nothing new went.
     */
    func replacingUneditedNotes(with found: [TracedNote], in regions: [RecordedRegion],
                                shortest: Double) -> (state: EditState, taken: [RecordedRegion]) {
        var old: [TracedNote] = [], staying: [TracedNote] = []
        for note in notes {
            let isReplaceable = note.isUnedited(wholeTake: takeCorrection, gainDb: takeGainDb) && regions.contains {
                $0.start - 0.05 <= note.sourceStart && note.sourceEnd <= $0.end + 0.05
            }
            if isReplaceable { old.append(note) } else { staying.append(note) }
        }
        var state = self
        // Where there's a note, nothing is deleted.
        state.deletedRegions = RecordedRegion.subtracting(old.sungRegions(), from: deletedRegions)
        let taken = RecordedRegion.merged(staying.sungRegions() + state.deletedRegions)
        let known = Dictionary(old.map { (TraceKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        state.notes = staying + found
            .flatMap { [TracedNote].freeParts(of: $0, taken: taken, shortest: shortest) }
            .map { known[TraceKey($0)] ?? withTakeSettings($0) }
        return (state, taken)
    }

    /// Where and at what pitch a note was traced, to about what can be heard.
    private struct TraceKey: Hashable {
        let start, end, center: Int

        init(_ note: TracedNote) {
            start = Int((note.sourceStart * 1000).rounded())
            end = Int((note.sourceEnd * 1000).rounded())
            center = Int((note.center * 100).rounded())
        }
    }
}
