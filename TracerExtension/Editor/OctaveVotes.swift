import Foundation

/*
 Settles notes that might be an octave off from what later passes over the
 same stretch heard, as when a part loops while Capture keeps the notes that
 are there. A pass that's sure of its note counts double. Two votes more for
 one octave than for the other settle it.
 */
struct OctaveVotes {
    /// For each doubtful note, votes for the octave it's in less votes for the other one.
    private var tally: [UUID: Int] = [:]
    private static let needed = 2

    enum Verdict { case right, otherOctave }

    /// Counts what one pass heard, and returns the notes that settles.
    /// `isNew` says whether a stretch was sung again rather than the same recording played again.
    mutating func count(_ pass: [TracedNote], for notes: [TracedNote], isNew: (TracedNote) -> Bool) -> [UUID: Verdict] {
        var settled: [UUID: Verdict] = [:]
        for note in notes where note.isDoubtful {
            guard let again = Self.counterpart(of: note, in: pass) else { continue }
            let distance = again.center - note.center
            let votes = again.isDoubtful ? 1 : 2
            let change: Int
            if abs(distance) < 1 {
                change = votes
            } else if abs(distance - (note.otherOctave ?? 0)) < 1 {
                change = -votes
            } else {
                continue  // something else was sung
            }
            guard isNew(note) else { continue }
            let sum = (tally[note.id] ?? 0) + change
            tally[note.id] = abs(sum) < Self.needed ? sum : nil
            if abs(sum) >= Self.needed { settled[note.id] = sum > 0 ? .right : .otherOctave }
        }
        return settled
    }

    /// The note of `others` sung over at least half of `note`.
    static func counterpart(of note: TracedNote, in others: [TracedNote]) -> TracedNote? {
        func overlap(_ other: TracedNote) -> Double {
            min(note.sourceEnd, other.sourceEnd) - max(note.sourceStart, other.sourceStart)
        }
        guard let best = others.max(by: { overlap($0) < overlap($1) }),
              overlap(best) >= 0.5 * (note.sourceEnd - note.sourceStart) else { return nil }
        return best
    }

    /// Whether two captures of a stretch are one recording played twice, which
    /// says nothing new. The host may place them a sample or two apart.
    static func isSameRecording(_ first: [Float], _ second: [Float]) -> Bool {
        let slack = 2
        let count = min(first.count, second.count) - 2 * slack
        guard count > 0 else { return false }
        var energy = 0.0
        for index in 0..<count { energy += Double(first[index + slack] * first[index + slack]) }
        guard energy > 0 else { return false }
        return (0...2 * slack).contains { shift in
            var difference = 0.0
            for index in 0..<count {
                let apart = Double(first[index + slack] - second[index + shift])
                difference += apart * apart
            }
            return difference < 0.01 * energy
        }
    }
}

extension Array where Element == TracedNote {
    /// These notes with doubts for the ones that haven't been checked, from
    /// tracing the same audio again: a note the trace puts in another octave
    /// is as doubtful as one it isn't sure of.
    func checkingOctaves(against traced: [TracedNote]) -> [TracedNote] {
        map { note in
            guard note.otherOctave == nil else { return note }
            var checked = note
            checked.otherOctave = 0
            if let again = OctaveVotes.counterpart(of: note, in: traced) {
                let distance = again.center - note.center
                if abs(distance) < 1 {
                    checked.otherOctave = again.otherOctave ?? 0
                } else if abs(abs(distance) - 12) < 1 {
                    checked.otherOctave = distance > 0 ? 12 : -12
                }
            }
            return checked
        }
    }

    /// These notes with the octaves that were settled.
    func settlingOctaves(_ verdicts: [UUID: OctaveVotes.Verdict]) -> [TracedNote] {
        map { note in
            guard let verdict = verdicts[note.id], note.isDoubtful, note.isWhereTraced else { return note }
            if verdict == .otherOctave { return note.heardOctave(movedBy: note.otherOctave ?? 0) }
            var settled = note
            settled.otherOctave = 0
            return settled
        }
    }
}
