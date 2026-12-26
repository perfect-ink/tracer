/// How much a note's pitch is corrected: what a Character preset sets. See
/// `TracedNote` for what each value does.
struct NoteCorrection: Codable, Equatable {
    var centerAmount: Double
    var driftAmount: Double
    var vibratoAmount: Double
    var transitionSeconds: Double
    var formantSemitones: Double

    /// No correction: the note plays as it was sung.
    static let asSung = NoteCorrection(centerAmount: 0, driftAmount: 0, vibratoAmount: 1,
                                       transitionSeconds: TracedNote.defaultTransition, formantSemitones: 0)
}

extension TracedNote {
    var correction: NoteCorrection {
        get {
            NoteCorrection(centerAmount: centerAmount, driftAmount: driftAmount, vibratoAmount: vibratoAmount,
                           transitionSeconds: transitionSeconds, formantSemitones: formantSemitones)
        }
        set {
            centerAmount = newValue.centerAmount
            driftAmount = newValue.driftAmount
            vibratoAmount = newValue.vibratoAmount
            transitionSeconds = newValue.transitionSeconds
            formantSemitones = newValue.formantSemitones
        }
    }

    func corrected(by correction: NoteCorrection) -> TracedNote {
        var note = self
        note.correction = correction
        return note
    }

    /// Whether the note still plays when and at the pitch it was traced, in the octave it was heard.
    /// Knob settings don't count.
    var isWhereTraced: Bool {
        start == sourceStart && end == sourceEnd && pitch == center.rounded() && drawnCurve == nil && octaveOffset == 0
    }

    /// Whether the note is just as it was traced, apart from settings made for
    /// the whole take: `correction` and `gainDb`.
    func isUnedited(wholeTake correction: NoteCorrection, gainDb: Double) -> Bool {
        isWhereTraced && !isHandCut && self.correction == correction && self.gainDb == gainDb
    }
}
