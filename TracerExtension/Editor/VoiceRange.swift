import Foundation

/// How low and high a singer goes, as MIDI notes. Live mode uses it to choose
/// between octaves; nothing outside it is ignored.
struct VoiceRange: Equatable {
    var lowest: Int
    var highest: Int

    /// Any voice, which is as wide as the parameters go: C1 to C7.
    static let any = VoiceRange(lowest: 24, highest: 96)

    /// The usual ranges, lowest first.
    static let named: [(name: String, range: VoiceRange)] = [
        ("Bass", VoiceRange(lowest: 40, highest: 64)),
        ("Baritone", VoiceRange(lowest: 43, highest: 67)),
        ("Tenor", VoiceRange(lowest: 48, highest: 72)),
        ("Alto", VoiceRange(lowest: 53, highest: 77)),
        ("Mezzo", VoiceRange(lowest: 57, highest: 81)),
        ("Soprano", VoiceRange(lowest: 60, highest: 84)),
    ]

    /// "E2 – E4"
    var notes: String { "\(TracedNote.name(of: lowest)) – \(TracedNote.name(of: highest))" }

    /// "Tenor" when it's one of the usual ranges, otherwise its notes.
    var name: String {
        self == .any ? "Any" : Self.named.first { $0.range == self }?.name ?? notes
    }

    /// The range from `low` to `high` with `room` semitones either side, inside what the parameters allow.
    init(from low: Double, to high: Double, room: Double) {
        lowest = min(Self.any.highest, max(Self.any.lowest, Int((low - room).rounded())))
        highest = min(Self.any.highest, max(Self.any.lowest, Int((high + room).rounded())))
    }

    init(lowest: Int, highest: Int) {
        self.lowest = lowest
        self.highest = highest
    }

    /// The range these notes were sung in, with a little room for higher and
    /// lower ones, or nil with too little singing to go by. The odd stray
    /// note doesn't count, and neither do ones that might be an octave off.
    static func learned(from notes: [TracedNote]) -> VoiceRange? {
        let sung = notes.filter { !$0.isDoubtful }.map { (pitch: $0.center, seconds: $0.sourceEnd - $0.sourceStart) }
            .sorted { $0.pitch < $1.pitch }
        let total = sung.reduce(0) { $0 + $1.seconds }
        guard sung.count >= 10, total >= 5 else { return nil }
        /// The pitch that `share` of the singing is below.
        func pitch(at share: Double) -> Double {
            var passed = 0.0
            for note in sung {
                passed += note.seconds
                if passed >= share * total { return note.pitch }
            }
            return sung[sung.count - 1].pitch
        }
        return VoiceRange(from: pitch(at: 0.02), to: pitch(at: 0.98), room: 3)
    }
}

/// Works a singer's range out while they sing their lowest and highest notes.
struct VoiceRangeListener {
    /// Steady pitches heard so far.
    private var heard: [Double] = []
    private var last: Double?

    /// Readings needed before there's a range: about 2 s at 20 a second.
    private static let enough = 40

    /// Adds what's being sung now, or nil for silence. Only a pitch held from
    /// one reading to the next counts, so slides and stray octaves don't.
    mutating func hear(_ pitch: Double?) {
        if let pitch, let last, abs(pitch - last) < 1 { heard.append(pitch) }
        last = pitch
    }

    var range: VoiceRange? {
        guard heard.count >= Self.enough else { return nil }
        let sorted = heard.sorted()
        let edge = Int(0.02 * Double(sorted.count))
        return VoiceRange(from: sorted[edge], to: sorted[sorted.count - 1 - edge], room: 2)
    }
}

