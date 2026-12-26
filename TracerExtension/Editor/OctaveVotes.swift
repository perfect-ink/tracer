import Foundation

/*
 Compares notes with what later passes over the same stretch heard, as when a
 part loops while Capture keeps the notes that are there. A doubtful note is
 settled once the passes agree on its octave. One Tracer was sure of only
 gets marked when they disagree, never moved: the singer may have meant to
 sing it an octave away.
 */
struct OctaveVotes {
    /// For each note, votes for the octave it's in less votes for the other one.
    private var tally: [UUID: Int] = [:]
    /// Notes these votes marked, which are the person's to settle.
    private var marked: Set<UUID> = []

    /// What a pass that's sure of its note counts for; one that isn't counts half.
    private static let sure = 2
    /// Two sure passes settle a doubtful note.
    private static let settling = 4
    /// Two sure passes mark a clear note, whose own trace counts for one the other way.
    private static let marking = 2

    enum Verdict: Equatable {
        case right
        case otherOctave
        /// It might be this many semitones away instead.
        case doubtful(Double)
    }

    /// Counts what one pass heard, and returns the notes that changes.
    /// `isNew` says whether a stretch was sung again rather than the same recording played again.
    mutating func count(_ pass: [TracedNote], for notes: [TracedNote], isNew: (TracedNote) -> Bool) -> [UUID: Verdict] {
        var verdicts: [UUID: Verdict] = [:]
        for note in notes where !note.isOctaveConfirmed && !marked.contains(note.id) {
            guard let again = Self.counterpart(of: note, in: pass) else { continue }
            let distance = again.center - note.center
            let isSame = abs(distance) < 1
            let isOther = note.isDoubtful ? abs(distance - (note.otherOctave ?? 0)) < 1 : abs(abs(distance) - 12) < 1
            // Otherwise something else was sung.
            guard isSame || isOther, isNew(note) else { continue }
            let votes = again.isDoubtful ? Self.sure / 2 : Self.sure
            let before = tally[note.id] ?? (note.isDoubtful ? 0 : Self.sure)
            let now = min(Self.settling, before + (isSame ? votes : -votes))
            tally[note.id] = now
            if !note.isDoubtful {
                guard now <= -Self.marking else { continue }
                marked.insert(note.id)
                verdicts[note.id] = .doubtful(distance > 0 ? 12 : -12)
            } else if abs(now) >= Self.settling {
                verdicts[note.id] = now > 0 ? .right : .otherOctave
            }
        }
        return verdicts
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

    /// These notes with what the votes decided. Edited ones are left alone.
    func settlingOctaves(_ verdicts: [UUID: OctaveVotes.Verdict]) -> [TracedNote] {
        map { note in
            guard let verdict = verdicts[note.id], note.isWhereTraced, !note.isOctaveConfirmed else { return note }
            var settled = note
            switch verdict {
            case .right: settled.otherOctave = 0
            case .otherOctave: settled = note.heardOctave(movedBy: note.otherOctave ?? 0)
            case .doubtful(let other): settled.otherOctave = other
            }
            return settled
        }
    }
}
