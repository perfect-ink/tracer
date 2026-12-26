import Foundation

/// Tests for finding notes again around edits, what undo keeps, notes heard in
/// the wrong octave, and learning a singer's range.
@main
struct EditStateTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static let song = [RecordedRegion(start: 0, end: 10)]

    static func traced(_ start: Double, _ end: Double, _ pitch: Double) -> TracedNote {
        TracedNote(sourceStart: start, sourceEnd: end, center: pitch)
    }

    static func state(_ notes: [TracedNote], deleted: [RecordedRegion] = [], gainDb: Double = 0) -> EditState {
        EditState(notes: notes, deletedRegions: deleted, takeCorrection: .asSung, takeGainDb: gainDb)
    }

    static func found(_ state: EditState, _ notes: [TracedNote]) -> EditState {
        state.replacingUneditedNotes(with: notes, in: song, shortest: 0.12).state
    }

    static func main() {
        testDeletedNotesStayDeleted()
        testEditedNotesStay()
        testTakeSettingsArentEdits()
        testFilingCapturedNotes()
        testNoteAroundAHoleIsTwoNotes()
        testPitchNearATake()
        testTransposing()
        testHeardOctave()
        testCheckingSavedNotes()
        testLaterPassesSettleOctaves()
        testSameRecording()
        testVoiceRange()
        testCapturingOverNotes()
        print(failures == 0 ? "Note tests passed" : "\(failures) note tests failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func testDeletedNotesStayDeleted() {
        let deleted = state([traced(3, 4, 62)], deleted: [RecordedRegion(start: 1, end: 2)])
        let new = found(deleted, [traced(1.01, 1.99, 60), traced(3, 4.1, 62)])
        check(new.notes.map(\.sourceStart) == [3], "a deleted note stays deleted")
        // Sessions saved after undoing a delete still list the stretch.
        let undone = state([traced(1, 2, 60)], deleted: [RecordedRegion(start: 1, end: 2)])
        check(found(undone, [traced(1, 2, 60)]).notes == undone.notes, "a note that's there isn't deleted")
    }

    static func testEditedNotesStay() {
        let moved = traced(1, 2, 60).moved(by: 0.5, semitones: 2)
        let same = traced(3, 4, 62)
        let new = found(state([moved, same]), [traced(1, 2, 60), traced(3, 4, 62), traced(5, 6, 64)])
        check(new.notes.contains(moved), "an edited note stays")
        check(new.notes.contains(same), "a note found again is the same note")
        check(new.notes.count == 3, "a new note is added once")
    }

    static func testTakeSettingsArentEdits() {
        var louder = traced(1, 2, 60), own = traced(3, 4, 62)
        louder.gainDb = 3
        own.gainDb = 6
        let new = found(state([louder, own], gainDb: 3), [traced(1, 2.5, 60), traced(3, 4.5, 62)])
        check(new.notes.contains(own), "a note with its own gain stays")
        check(new.notes.contains { $0.sourceEnd == 2.5 && $0.gainDb == 3 }, "the others follow, with the take's gain")
    }

    static func testFilingCapturedNotes() {
        var past = state([], deleted: [RecordedRegion(start: 1, end: 2)])
        var now = state([], gainDb: 3)
        now.notes = [traced(1, 2, 60), traced(3, 4, 62)].map(now.withTakeSettings)
        past.file(now.notes, from: now)
        check(past.notes.map(\.sourceStart) == [3], "captured notes aren't filed where they're deleted")
        check(past.notes.first?.gainDb == 0, "filed notes get that state's settings")
    }

    static func doubtful(_ start: Double, _ end: Double, _ pitch: Double, _ other: Double) -> TracedNote {
        TracedNote(sourceStart: start, sourceEnd: end, center: pitch, otherOctave: other)
    }

    static func testHeardOctave() {
        let raised = doubtful(1, 2, 70.3, -12).moved(by: 0, semitones: 2)
        let fixed = raised.heardOctave(movedBy: -12)
        check(abs(fixed.center - 58.3) < 1e-9 && fixed.pitch == 60 && fixed.octaveOffset == -12, "the note moves with what was sung")
        check(fixed.pitch - fixed.center.rounded() == raised.pitch - raised.center.rounded(), "so its sound is shifted as before")
        check(!fixed.isDoubtful, "and it isn't doubtful any more")
        let lowest = traced(1, 2, 3)
        check(lowest.heardOctave(movedBy: -12) == lowest, "a note can't go below the lowest one")
        let put = doubtful(1, 2, 70, -12).heardOctave(movedBy: -12)
        check(!put.isWhereTraced, "putting an octave right is an edit")
        check(found(state([put]), [traced(1, 2, 70)]).notes == [put], "so finding notes again keeps it")
        let saved = try? JSONDecoder().decode(TracedNote.self, from: JSONEncoder().encode(put))
        check(saved == put, "it's saved")
        let halves = put.split(at: 1.5)
        check(halves?.0.octaveOffset == -12 && halves?.1.octaveOffset == -12, "both halves of a split keep it")
        let joined = traced(0, 0.5, 58).merged(with: put)
        check(joined.octaveOffset == -12 && joined.pitch == 46, "a merged note takes the longer one's octave")
        check(abs(joined.center - (46 * 0.5 + 58) / 1.5) < 1e-9, "for both parts")
    }

    static func testCheckingSavedNotes() {
        let notes = [traced(1, 2, 70), traced(3, 4, 60), traced(5, 6, 62), traced(7, 8, 64)]
        let again = [doubtful(1, 2, 58.1, 0), doubtful(3, 4, 60, 12), doubtful(5.1, 6, 62, 0)]
        let checked = notes.checkingOctaves(against: again)
        check(checked.map(\.otherOctave) == [-12, 12, 0, 0], "saved notes are marked where the trace now differs or isn't sure")
        check(checked.map(\.center) == notes.map(\.center), "and stay where they are")
        check([doubtful(1, 2, 70, 0)].checkingOctaves(against: again).map(\.otherOctave) == [0], "settled ones stay settled")
    }

    static func testLaterPassesSettleOctaves() {
        let note = doubtful(1, 2, 70, -12)
        var votes = OctaveVotes()
        func count(_ pass: [TracedNote], isNew: Bool = true) -> OctaveVotes.Verdict? {
            votes.count(pass, for: [note], isNew: { _ in isNew })[note.id]
        }
        let low = [doubtful(1.05, 2.05, 58, 0)], same = [doubtful(1.05, 1.95, 70.4, 0)]
        check(count(low) == nil && count(low) == .otherOctave, "two clear passes in the other octave settle it")
        votes = OctaveVotes()
        check(count(same) == nil && count(same) == .right, "two clear passes in the same octave settle it")
        votes = OctaveVotes()
        check(count(low) == nil && count([doubtful(1, 2, 58, 12)]) == nil, "an unclear pass counts half")
        check(count([doubtful(1, 2, 58, 12)]) == .otherOctave, "so two of them count as one")
        votes = OctaveVotes()
        check(count(low) == nil && count(same) == nil && count(low) == nil, "passes that disagree cancel out")
        votes = OctaveVotes()
        for _ in 0..<5 { check(count(low, isNew: false) == nil, "the same recording played again says nothing") }
        for _ in 0..<5 { check(count([doubtful(1, 2, 65, 0), doubtful(2.7, 3, 58, 0)]) == nil, "nor does another tune") }

        let clear = doubtful(1, 2, 70, 0)
        func countClear(_ note: TracedNote, _ pass: [TracedNote]) -> OctaveVotes.Verdict? {
            votes.count(pass, for: [note], isNew: { _ in true })[note.id]
        }
        check(countClear(clear, low) == nil && countClear(clear, low) == .doubtful(-12), "a clear note is marked when two passes disagree")
        var marked = clear
        marked.otherOctave = -12
        for _ in 0..<5 { check(countClear(marked, low) == nil, "and never moved") }
        votes = OctaveVotes()
        for _ in 0..<5 { check(countClear(clear.withOctaveConfirmed, low) == nil, "one the person confirmed stays") }
        let fixed = [note, traced(3, 4, 60)].settlingOctaves([note.id: .otherOctave])
        check(fixed[0].center == 58 && fixed[1].center == 60, "only the settled note moves")
        let moved = note.moved(by: 0.2, semitones: 0)
        check([moved].settlingOctaves([note.id: .otherOctave]) == [moved], "an edited note is left alone")
        check([clear].settlingOctaves([clear.id: .doubtful(12)]).map(\.otherOctave) == [12], "marking a note changes nothing else")
    }

    static func testSameRecording() {
        let sung = (0..<4000).map { Float(sin(Double($0) * 0.05) + 0.3 * sin(Double($0) * 0.31)) }
        check(OctaveVotes.isSameRecording(sung, sung.map { $0 * 1.02 }), "the same audio is the same recording")
        check(OctaveVotes.isSameRecording(sung, Array(sung.dropFirst(2))), "also a sample or two apart")
        check(!OctaveVotes.isSameRecording(sung, Array(sung.dropFirst(40))), "singing it again isn't")
    }

    static func testVoiceRange() {
        let song = (0..<20).map { traced(Double($0), Double($0) + 0.5, 50 + Double($0 % 13)) }
        check(VoiceRange.learned(from: song) == VoiceRange(lowest: 47, highest: 65), "a range is learned from the notes, with some room")
        let strays = song + [traced(30, 30.1, 90), doubtful(31, 33, 38, 12)]
        check(VoiceRange.learned(from: strays) == VoiceRange(lowest: 47, highest: 65), "strays and doubtful notes don't stretch it")
        check(VoiceRange.learned(from: Array(song.prefix(5))) == nil, "a few notes aren't enough")
        check(VoiceRange(lowest: 48, highest: 72).name == "Tenor" && VoiceRange(lowest: 47, highest: 65).name == "B2 – F4"
              && VoiceRange.any.name == "Any", "ranges have names")

        var listener = VoiceRangeListener()
        for _ in 0..<15 { listener.hear(45.2) }
        check(listener.range == nil, "a moment isn't enough to learn from")
        for step in 0..<40 { listener.hear(step % 2 == 0 ? 90 : 45) }  // leaps, not a held note
        listener.hear(nil)
        for _ in 0..<40 { listener.hear(66.9) }
        check(listener.range == VoiceRange(lowest: 43, highest: 69), "it goes by the notes that are held")
    }

    static func testCapturingOverNotes() {
        let before = traced(0, 1, 60), across = traced(1.5, 2.5, 62), after = traced(3, 4, 64), new = traced(2.1, 2.6, 65)
        var stretched = traced(1.8, 2.8, 67).withEnd(3.8)
        stretched.drawnCurve = (0...10).map(Float.init)
        let left = [before, across, stretched, after, new]
            .removingNotes(sungIn: RecordedRegion(start: 2, end: 3.5), keeping: [new.id])
        check(left.map(\.id) == [before.id, across.id, stretched.id, new.id], "notes sung after it began are replaced")
        check(left[1].sourceEnd == 2 && left[1].end == 2, "one it began partway through keeps its beginning")
        check(abs(left[2].end - 2.2) < 1e-9 && left[2].drawnCurve == [0, 1, 2], "stretched and drawn on as it was")
        let sliver = [traced(1.97, 3, 60)].removingNotes(sungIn: RecordedRegion(start: 2, end: 3), keeping: [])
        check(sliver.isEmpty, "unless hardly any of it is left")
    }

    static func testPitchNearATake() {
        let take = RecordedRegion(start: 10, end: 12)
        let notes = [traced(1, 1.5, 90), traced(4, 5, 60), traced(7, 8, 62), traced(10.5, 11, 80), traced(13, 14, 64)]
        check(notes.pitchNear(take) == 62, "the pitch near a take leaves out its own notes and far ones")
        check(Array(notes.prefix(3)).pitchNear(take) == 0, "two notes aren't enough to go by")
    }

    static func testTransposing() {
        let notes = [traced(1, 2, 60), traced(3, 4, 64), traced(5, 6, 67)]
        let two = Set(notes.prefix(2).map(\.id))
        let up = notes.transposing(two, bySemitones: 1, within: 24...96)
        check(up?.map(\.pitch) == [61, 65, 67], "only the selected notes move")
        check(up?.map(\.start) == notes.map(\.start), "they keep their time")
        check(notes.transposing(two, bySemitones: 12, within: 24...75) == nil, "none move when one can't")
        check(notes.transposing(two, bySemitones: -1, within: 24...62)?.map(\.pitch) == [59, 63, 67],
              "notes past one end can come back")
        check(notes.transposing([], bySemitones: 1, within: 24...96) == nil, "nothing selected, nothing moves")
    }

    static func testNoteAroundAHoleIsTwoNotes() {
        let new = found(state([], deleted: [RecordedRegion(start: 2, end: 3)]), [traced(1, 4, 60)])
        check(new.notes.count == 2, "a note is cut around a deleted stretch")
        check(Set(new.notes.map(\.id)).count == 2, "each part is its own note")
    }
}
