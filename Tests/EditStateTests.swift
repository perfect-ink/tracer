import Foundation

/// Tests for finding notes again around edits, and for what undo keeps.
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
        print(failures == 0 ? "Undo history tests passed" : "\(failures) undo history tests failed")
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
