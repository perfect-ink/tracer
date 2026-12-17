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
    /// 0...1: how far the wobble around the average is flattened.
    var driftAmount: Double = 0
    var gainDb: Double = 0
    var formantSemitones: Double = 0
    var velocity: Double = 100

    static let minimumLength = 0.03

    var length: Double { end - start }

    /// Nearest semitone to what was sung.
    var sungNote: Int { Int(center.rounded()) }

    /// A traced note that hasn't been edited.
    init(sourceStart: Double, sourceEnd: Double, center: Double, velocity: Double = 100) {
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.start = sourceStart
        self.end = sourceEnd
        self.center = center
        self.pitch = center.rounded()
        self.velocity = velocity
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

    /// The pitch playback produces from a sung pitch inside this note.
    /// Mirrors PsolaRenderer::targetAt, without its glide smoothing.
    func playedPitch(forSung sung: Double) -> Double {
        let roundedCenter = center.rounded()
        var shift = (pitch - roundedCenter) + centerAmount * (roundedCenter - center)
        shift += driftAmount * (center - sung)
        return sung + shift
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
        var second = self
        second.id = UUID()
        second.start = time
        second.sourceStart = sourceSplit
        return (first, second)
    }

    /// Joins this note with a later one into a single note at this note's pitch.
    func merged(with later: TracedNote) -> TracedNote {
        var note = self
        note.end = max(end, later.end)
        note.sourceEnd = max(sourceEnd, later.sourceEnd)
        let total = max(length + later.length, .ulpOfOne)
        note.center = (center * length + later.center * later.length) / total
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
        data.centerAmount = Float(centerAmount)
        data.driftAmount = Float(driftAmount)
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
}

extension Array where Element == TracedNote {
    /// Removes notes whose sung audio overlaps `region`, except those in `keeping`.
    func removingNotes(sungIn region: RecordedRegion, keeping: Set<UUID>) -> [TracedNote] {
        filter { note in
            keeping.contains(note.id) || note.sourceEnd <= region.start || note.sourceStart >= region.end
        }
    }

    /// The pitch range the notes cover, padded, for framing the piano roll.
    var pitchRange: ClosedRange<Int> {
        guard let low = map(\.pitch).min(), let high = map(\.pitch).max() else { return 48...72 }
        return Swift.max(0, Int(low) - 6)...Swift.min(127, Int(high.rounded(.up)) + 6)
    }
}
