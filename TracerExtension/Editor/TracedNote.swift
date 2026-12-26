import Foundation

/// One note Tracer traced from the vocal, as the person has edited it.
///
/// `sourceStart`/`sourceEnd` are where it was sung on the host timeline and
/// never change; `start`/`end` are where it plays now. When the two lengths
/// differ, playback time-stretches the note. All times are in seconds.
struct TracedNote: Identifiable, Codable, Equatable {
    var id = UUID()
    var sourceStart: Double
    var sourceEnd: Double
    var start: Double
    var end: Double
    /// Target pitch as a fractional MIDI note number.
    var pitch: Double
    /// Average sung pitch, as traced.
    var center: Double
    /// 0...1: how far the note's average tuning is pulled onto `pitch`.
    var centerAmount: Double = 0
    /// 0...1: how far the slow wander around the average is flattened.
    var driftAmount: Double = 0
    /// 0...2: how much of the sung vibrato is kept; 1 leaves it as sung.
    var vibratoAmount: Double = 1
    /// How long the pitch glides into this note, in seconds.
    var transitionSeconds: Double = Self.defaultTransition
    var gainDb: Double = 0
    var formantSemitones: Double = 0
    var velocity: Double = 100
    /// A pitch curve drawn by hand, spread evenly over the note, in
    /// semitones from `pitch` (so it moves with the note); `undrawn` where
    /// nothing was drawn. Nil when the note has no drawing.
    var drawnCurve: [Float]?
    /// Whether splitting or merging chose where this note starts or ends.
    var isHandCut = false
    /// Semitones added to the traced pitch curve inside the note: 12 or -12
    /// once a note heard in the wrong octave is put right. `center` includes it.
    var octaveOffset: Double = 0
    /// The octave this note might be in instead, 12 or -12 semitones away, or
    /// 0 when it's clear or has been settled. Nil until it's been checked.
    var otherOctave: Double?
    /// Whether the person said the octave is right.
    var isOctaveConfirmed = false

    /// Mirrors kUndrawn in EditModel.hpp.
    static let undrawn: Float = -1000

    /// Matches TracerNoteData's default, the glide notes had before the knob.
    static let defaultTransition = 0.045
    /// Mirrors PsolaRenderer::kSlowSeconds.
    static let slowSeconds = 0.2

    static let minimumLength = 0.03

    var length: Double { end - start }

    /// Nearest semitone to what was sung.
    var sungNote: Int { Int(center.rounded()) }

    /// Reads saved notes, including ones saved before Vibrato and Transition existed.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sourceStart = try container.decode(Double.self, forKey: .sourceStart)
        sourceEnd = try container.decode(Double.self, forKey: .sourceEnd)
        start = try container.decode(Double.self, forKey: .start)
        end = try container.decode(Double.self, forKey: .end)
        pitch = try container.decode(Double.self, forKey: .pitch)
        center = try container.decode(Double.self, forKey: .center)
        centerAmount = try container.decodeIfPresent(Double.self, forKey: .centerAmount) ?? 0
        driftAmount = try container.decodeIfPresent(Double.self, forKey: .driftAmount) ?? 0
        vibratoAmount = try container.decodeIfPresent(Double.self, forKey: .vibratoAmount) ?? 1
        transitionSeconds = try container.decodeIfPresent(Double.self, forKey: .transitionSeconds) ?? Self.defaultTransition
        gainDb = try container.decodeIfPresent(Double.self, forKey: .gainDb) ?? 0
        formantSemitones = try container.decodeIfPresent(Double.self, forKey: .formantSemitones) ?? 0
        velocity = try container.decodeIfPresent(Double.self, forKey: .velocity) ?? 100
        drawnCurve = try container.decodeIfPresent([Float].self, forKey: .drawnCurve)
        isHandCut = try container.decodeIfPresent(Bool.self, forKey: .isHandCut) ?? false
        octaveOffset = try container.decodeIfPresent(Double.self, forKey: .octaveOffset) ?? 0
        otherOctave = try container.decodeIfPresent(Double.self, forKey: .otherOctave)
        isOctaveConfirmed = try container.decodeIfPresent(Bool.self, forKey: .isOctaveConfirmed) ?? false
    }

    /// A traced note that hasn't been edited.
    init(sourceStart: Double, sourceEnd: Double, center: Double, velocity: Double = 100,
         otherOctave: Double? = nil) {
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.start = sourceStart
        self.end = sourceEnd
        self.center = center
        self.pitch = center.rounded()
        self.velocity = velocity
        self.otherOctave = otherOctave
    }

    /// Whether it might have been heard in the wrong octave.
    var isDoubtful: Bool { (otherOctave ?? 0) != 0 }

    /// The note with its octave settled as the one it was heard in.
    var withOctaveConfirmed: TracedNote {
        var note = self
        note.otherOctave = 0
        note.isOctaveConfirmed = true
        return note
    }

    /// Puts right the octave it was heard in. It sounds at the same pitch: what
    /// was sung moves, and where the note plays moves with it. Only the grains
    /// change, now cut at the voice's real period, which is closer to the singing.
    func heardOctave(movedBy semitones: Double) -> TracedNote {
        guard (0...127).contains(center + semitones), (0...127).contains(pitch + semitones) else { return self }
        var note = self
        note.center += semitones
        note.pitch += semitones
        note.octaveOffset += semitones
        note.otherOctave = 0
        return note
    }

    /// Moves the note in time and pitch, keeping its length.
    func moved(by seconds: Double, semitones: Double) -> TracedNote {
        var note = self
        note.start = max(0, start + seconds)
        note.end = note.start + length
        note.pitch = min(127, max(0, pitch + semitones))
        return note
    }

    /// Sets a new end, time-stretching the note.
    func withEnd(_ newEnd: Double) -> TracedNote {
        var note = self
        note.end = max(start + Self.minimumLength, newEnd)
        return note
    }

    /// Sets a new start, time-stretching the note.
    func withStart(_ newStart: Double) -> TracedNote {
        var note = self
        note.start = min(max(0, newStart), end - Self.minimumLength)
        return note
    }

    /// The pitch playback produces from a sung pitch inside this note, given
    /// the slow part of the sung pitch there (see `slowCurve`).
    /// Mirrors PsolaRenderer::targetAt, without its glide smoothing.
    func playedPitch(forSung sung: Double, slow: Double) -> Double {
        let roundedCenter = center.rounded()
        var shift = (pitch - roundedCenter) + centerAmount * (roundedCenter - center)
        shift += driftAmount * (center - slow)
        shift += (vibratoAmount - 1) * (sung - slow)
        return sung + shift
    }

    /// The sung curve with vibrato averaged out, one value per hop of
    /// `values` (which start at `firstSeconds`): a triangle-weighted mean of
    /// the voiced hops within `slowSeconds`, kept inside the note's sung
    /// range. Mirrors PsolaRenderer::slowPitch.
    func slowCurve(_ values: [Float], firstSeconds: Double, hopSeconds: Double) -> [Double] {
        guard hopSeconds > 0 else { return values.map(Double.init) }
        let reach = max(1, Int((Self.slowSeconds / hopSeconds).rounded()))
        let first = max(0, Int(((sourceStart - firstSeconds) / hopSeconds).rounded(.up)))
        let last = min(values.count - 1, Int(((sourceEnd - firstSeconds) / hopSeconds).rounded(.down)))
        return values.indices.map { center in
            var sum = 0.0, weights = 0.0
            let low = max(first, center - reach), high = min(last, center + reach)
            if low <= high {
                for index in low...high where values[index] > 0 {
                    let weight = Double(reach + 1 - abs(index - center))
                    sum += weight * Double(values[index])
                    weights += weight
                }
            }
            return weights > 0 ? sum / weights : Double(values[center])
        }
    }

    /// The drawn pitch (semitones from `pitch`) at `fraction` of the way
    /// through the note, or nil. Mirrors EditSnapshot::drawnAt.
    func drawnOffset(atFraction fraction: Double) -> Double? {
        guard let curve = drawnCurve, !curve.isEmpty else { return nil }
        let position = min(1, max(0, fraction)) * Double(curve.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, curve.count - 1)
        let t = position - Double(lower)
        let a = curve[lower], b = curve[upper]
        if a != Self.undrawn && b != Self.undrawn {
            return Double(a) + Double(b - a) * t
        }
        let nearest = t < 0.5 ? a : b
        return nearest == Self.undrawn ? nil : Double(nearest)
    }

    /// Sets the drawing at playback time `time` to `drawnPitch`, filling in
    /// from `previous` (an earlier time and pitch in the same stroke) so a
    /// fast stroke leaves no gaps. `resolution` is how many values span the
    /// note when the drawing starts.
    mutating func draw(at time: Double, pitch drawnPitch: Double, from previous: (time: Double, pitch: Double)?,
                       resolution: Int) {
        guard length > 0 else { return }
        var curve = drawnCurve ?? [Float](repeating: Self.undrawn, count: max(8, resolution))
        let last = curve.count - 1
        func index(_ time: Double) -> Int { min(last, max(0, Int(((time - start) / length * Double(last)).rounded()))) }
        let to = index(time)
        guard let previous, previous.time >= start, previous.time <= end else {
            curve[to] = Float(drawnPitch - pitch)
            drawnCurve = curve
            return
        }
        let from = index(previous.time)
        let steps = max(1, abs(to - from))
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            let i = from + (to - from) * step / steps
            curve[i] = Float(previous.pitch + (drawnPitch - previous.pitch) * t - pitch)
        }
        drawnCurve = curve
    }

    /// Playback time for a time in the sung audio.
    func playbackTime(atSource source: Double) -> Double {
        let sourceLength = sourceEnd - sourceStart
        guard sourceLength > 0 else { return start }
        return start + (source - sourceStart) / sourceLength * length
    }

    /// Where in the sung audio the playback time `time` falls.
    func sourceTime(at time: Double) -> Double {
        guard length > 0 else { return sourceStart }
        let t = (time - start) / length
        return sourceStart + t * (sourceEnd - sourceStart)
    }

    /// Splits the note at playback time `time` into two, or nil if `time` is too close to an edge.
    func split(at time: Double) -> (TracedNote, TracedNote)? {
        guard time - start >= Self.minimumLength, end - time >= Self.minimumLength else { return nil }
        let sourceSplit = sourceTime(at: time)
        var first = self
        first.end = time
        first.sourceEnd = sourceSplit
        first.isHandCut = true
        var second = self
        second.id = UUID()
        second.start = time
        second.sourceStart = sourceSplit
        second.isHandCut = true
        if let curve = drawnCurve, curve.count > 1 {
            // Each half keeps its part of the drawing.
            let cut = Int(((time - start) / length * Double(curve.count - 1)).rounded())
            first.drawnCurve = Array(curve[...cut])
            second.drawnCurve = Array(curve[cut...])
        }
        return (first, second)
    }

    /// The note up to `source` in the sung audio.
    func cut(atSource source: Double) -> TracedNote {
        var note = self
        note.end = playbackTime(atSource: source)
        note.sourceEnd = source
        if let curve = drawnCurve, sourceEnd > sourceStart {
            let fraction = (source - sourceStart) / (sourceEnd - sourceStart)
            note.drawnCurve = Array(curve[...Int((fraction * Double(curve.count - 1)).rounded())])
        }
        return note
    }

    /// Joins this note with a later one into a single note at this note's pitch.
    func merged(with later: TracedNote) -> TracedNote {
        // One note has one octave: the longer one's, if they were put right differently.
        let octave = length >= later.length ? octaveOffset : later.octaveOffset
        var note = heardOctave(movedBy: octave - octaveOffset)
        note.otherOctave = length >= later.length ? otherOctave : later.otherOctave
        let later = later.heardOctave(movedBy: octave - later.octaveOffset)
        note.end = max(end, later.end)
        note.sourceEnd = max(sourceEnd, later.sourceEnd)
        note.isHandCut = true
        let total = max(length + later.length, .ulpOfOne)
        note.center = (note.center * length + later.center * later.length) / total
        // The drawings were spread over the old lengths; start the merged note fresh.
        note.drawnCurve = nil
        return note
    }

    /// The form the render thread plays.
    var data: TracerNoteData {
        var data = TracerNoteData()
        data.sourceStart = sourceStart
        data.sourceEnd = sourceEnd
        data.start = start
        data.end = end
        data.pitch = pitch
        data.center = center
        data.octaveOffset = Float(octaveOffset)
        data.centerAmount = Float(centerAmount)
        data.driftAmount = Float(driftAmount)
        data.vibratoAmount = Float(vibratoAmount)
        data.transitionSeconds = Float(transitionSeconds)
        data.gainDb = Float(gainDb)
        data.formantSemitones = Float(formantSemitones)
        data.velocity = Float(velocity)
        return data
    }

    static let noteNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]

    /// "A3" for MIDI note 57.
    static func name(of midiNote: Int) -> String {
        let name = noteNames[((midiNote % 12) + 12) % 12]
        return "\(name)\(midiNote / 12 - 1)"
    }

    /// Note name plus cents off the semitone, e.g. "A3 +12".
    static func name(ofPitch pitch: Double) -> String {
        let rounded = Int(pitch.rounded())
        let cents = Int(((pitch - Double(rounded)) * 100).rounded())
        return cents == 0 ? name(of: rounded) : String(format: "%@ %+d", name(of: rounded), cents)
    }
}

/// A stretch of the host timeline Tracer has recorded audio for, in seconds.
struct RecordedRegion: Codable, Equatable {
    var start: Double
    var end: Double

    var data: TracerRegionData {
        var data = TracerRegionData()
        data.start = start
        data.end = end
        return data
    }

    /// Sorts regions and joins any that touch or overlap.
    static func merged(_ regions: [RecordedRegion]) -> [RecordedRegion] {
        var result: [RecordedRegion] = []
        for region in regions.sorted(by: { $0.start < $1.start }) where region.end > region.start {
            if let last = result.last, region.start <= last.end {
                result[result.count - 1].end = max(last.end, region.end)
            } else {
                result.append(region)
            }
        }
        return result
    }

    /// What's left of `regions` with `removed` taken out. Both must be merged.
    static func subtracting(_ removed: [RecordedRegion], from regions: [RecordedRegion]) -> [RecordedRegion] {
        var result: [RecordedRegion] = []
        for region in regions {
            var start = region.start
            for hole in removed where hole.end > region.start && hole.start < region.end {
                if hole.start > start { result.append(RecordedRegion(start: start, end: hole.start)) }
                start = max(start, hole.end)
            }
            if start < region.end { result.append(RecordedRegion(start: start, end: region.end)) }
        }
        return result
    }

    /// The parts of `regions` that `others` cover too. Both must be merged.
    static func intersection(_ regions: [RecordedRegion], _ others: [RecordedRegion]) -> [RecordedRegion] {
        regions.flatMap { region in
            others.compactMap { other in
                let start = max(region.start, other.start), end = min(region.end, other.end)
                return end > start ? RecordedRegion(start: start, end: end) : nil
            }
        }
    }
}

extension Array where Element == TracedNote {
    /// Where these notes were sung, widened by `padding` seconds each way.
    func sungRegions(padding: Double = 0) -> [RecordedRegion] {
        RecordedRegion.merged(map { RecordedRegion(start: $0.sourceStart - padding, end: $0.sourceEnd + padding) })
    }

    /// The middle of the pitches sung outside `region` but within 8 seconds
    /// of it, as MIDI, or 0 with fewer than three notes to go by.
    func pitchNear(_ region: RecordedRegion) -> Double {
        let nearby = filter { note in
            (note.sourceEnd <= region.start && note.sourceEnd > region.start - 8)
                || (note.sourceStart >= region.end && note.sourceStart < region.end + 8)
        }
        guard nearby.count >= 3 else { return 0 }
        return nearby.map(\.center).sorted()[nearby.count / 2]
    }

    /// The part of this newly traced note that isn't `taken` by notes already
    /// there. Traces of the same singing differ by a few milliseconds, so a
    /// note is new if hardly any of it is taken; otherwise only a part sung
    /// outside `captured`, what earlier passes had recorded, counts.
    static func newPart(of note: TracedNote, taken: [RecordedRegion], captured: [RecordedRegion]) -> TracedNote? {
        let whole = [RecordedRegion(start: note.sourceStart, end: note.sourceEnd)]
        func longest(_ regions: [RecordedRegion]) -> RecordedRegion? {
            regions.max { $0.end - $0.start < $1.end - $1.start }
        }
        let free = RecordedRegion.subtracting(taken, from: whole)
        guard var part = longest(free) else { return nil }
        if part.end - part.start < 0.8 * (note.sourceEnd - note.sourceStart) {
            guard let fresh = longest(RecordedRegion.subtracting(captured, from: free)) else { return nil }
            part = fresh
        }
        guard part.end - part.start >= TracedNote.minimumLength * 2 else { return nil }
        var result = note
        result.sourceStart = part.start
        result.sourceEnd = part.end
        result.start = part.start
        result.end = part.end
        return result
    }

    /*
     The parts of a newly traced note outside `taken`, for finding notes again
     around ones that stay. A sliver left over beside a note that stays, under
     `shortest` seconds, isn't a note.
     */
    static func freeParts(of note: TracedNote, taken: [RecordedRegion], shortest: Double) -> [TracedNote] {
        let whole = RecordedRegion(start: note.sourceStart, end: note.sourceEnd)
        let free = RecordedRegion.subtracting(taken, from: [whole])
        if free == [whole] { return [note] }
        return free.filter { $0.end - $0.start >= shortest }.map { part in
            var result = note
            result.id = UUID()
            result.sourceStart = part.start
            result.sourceEnd = part.end
            result.start = part.start
            result.end = part.end
            return result
        }
    }

    /// The correction every note has, or nil when they differ or there are none.
    var sharedCorrection: NoteCorrection? {
        guard let first else { return nil }
        return allSatisfy { $0.correction == first.correction } ? first.correction : nil
    }

    /// The gain every note has, or nil when they differ or there are none.
    var sharedGainDb: Double? {
        guard let first else { return nil }
        return allSatisfy { $0.gainDb == first.gainDb } ? first.gainDb : nil
    }

    /*
     Lengthens notes that an earlier pass cut off, because it began or ended
     partway through them, to where a later pass heard them reach. Only notes
     that touch the edge of what was `captured`, and haven't been moved,
     stretched, repitched or drawn on. Returns the ids of the notes it changed.
     */
    mutating func completeCutOffNotes(from traced: [TracedNote], taken: [RecordedRegion],
                                      captured: [RecordedRegion]) -> [UUID] {
        let nearEdge = 0.05   // how close to an edge a cut-off note ends
        let worthwhile = 0.06 // the least it has to gain
        var changed: [UUID] = []
        for index in indices where self[index].isWhereTraced {
            let note = self[index]
            guard let whole = traced.first(where: {
                $0.sourceStart < note.sourceEnd && $0.sourceEnd > note.sourceStart && abs($0.center - note.center) < 1
            }) else { continue }
            var start = note.sourceStart, end = note.sourceEnd
            if captured.contains(where: { abs($0.end - end) < nearEdge }) {
                let limit = taken.first { $0.start >= end }?.start ?? .infinity
                let reached = Swift.min(whole.sourceEnd, limit)
                if reached - end >= worthwhile { end = reached }
            }
            if captured.contains(where: { abs($0.start - start) < nearEdge }) {
                let limit = taken.last { $0.end <= start }?.end ?? 0
                let reached = Swift.max(whole.sourceStart, limit)
                if start - reached >= worthwhile { start = reached }
            }
            guard start != note.sourceStart || end != note.sourceEnd else { continue }
            self[index].sourceStart = start
            self[index].sourceEnd = end
            self[index].start = start
            self[index].end = end
            self[index].center = whole.center
            self[index].pitch = whole.center.rounded()
            changed.append(note.id)
        }
        return changed
    }

    /// Removes what was sung in `region`, except notes in `keeping`. A note
    /// that began before it keeps that part, unless it's too short to be a note.
    func removingNotes(sungIn region: RecordedRegion, keeping: Set<UUID>) -> [TracedNote] {
        compactMap { note in
            if keeping.contains(note.id) || note.sourceEnd <= region.start || note.sourceStart >= region.end { return note }
            guard region.start - note.sourceStart >= TracedNote.minimumLength * 2 else { return nil }
            return note.cut(atSource: region.start)
        }
    }

    /// The notes with the `ids` ones moved in pitch together. Nil if there are
    /// none, or one would go past the end of `range` it's moving towards:
    /// stopping only that one would change the intervals between them.
    func transposing(_ ids: Set<UUID>, bySemitones semitones: Double, within range: ClosedRange<Double>) -> [TracedNote]? {
        let moving = filter { ids.contains($0.id) }.map { $0.pitch + semitones }
        guard let low = moving.min(), let high = moving.max(),
              semitones > 0 ? high <= range.upperBound : low >= range.lowerBound else { return nil }
        return map { ids.contains($0.id) ? $0.moved(by: 0, semitones: semitones) : $0 }
    }

    /// The pitch range the notes cover, padded, for framing the piano roll.
    var pitchRange: ClosedRange<Int> {
        guard let low = map(\.pitch).min(), let high = map(\.pitch).max() else { return 48...72 }
        return Swift.max(0, Int(low) - 6)...Swift.min(127, Int(high.rounded(.up)) + 6)
    }
}
