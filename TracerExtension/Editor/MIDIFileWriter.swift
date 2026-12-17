import Foundation

/// Builds a Standard MIDI File (format 0, one track) from traced notes, so
/// they can be dragged into any DAW or notation app.
enum MIDIFileWriter {
    static let ticksPerQuarter: UInt16 = 480

    /// - Parameters:
    ///   - notes: notes to write; times are seconds on the host timeline.
    ///   - tempo: beats per minute used to turn seconds into ticks.
    static func data(for notes: [TracedNote], tempo: Double) -> Data {
        let bpm = tempo > 0 ? tempo : 120
        let ticksPerSecond = Double(ticksPerQuarter) * bpm / 60

        struct Event { let tick: Int; let order: Int; let bytes: [UInt8] }
        var events: [Event] = []
        for note in notes {
            let key = UInt8(min(127, max(0, Int(note.pitch.rounded()))))
            let velocity = UInt8(min(127, max(1, Int(note.velocity.rounded()))))
            let on = Int((note.start * ticksPerSecond).rounded())
            let off = max(on + 1, Int((note.end * ticksPerSecond).rounded()))
            // Note-offs sort before note-ons at the same tick so back-to-back notes don't cut each other.
            events.append(Event(tick: on, order: 1, bytes: [0x90, key, velocity]))
            events.append(Event(tick: off, order: 0, bytes: [0x80, key, 0]))
        }
        events.sort { ($0.tick, $0.order) < ($1.tick, $1.order) }

        var track: [UInt8] = []
        let microsecondsPerQuarter = UInt32((60_000_000 / bpm).rounded())
        track += variableLength(0) + [0xFF, 0x51, 0x03] + bigEndian(microsecondsPerQuarter, bytes: 3)
        var lastTick = 0
        for event in events {
            track += variableLength(event.tick - lastTick) + event.bytes
            lastTick = event.tick
        }
        track += variableLength(0) + [0xFF, 0x2F, 0x00]

        var file: [UInt8] = Array("MThd".utf8) + bigEndian(6, bytes: 4)
        file += bigEndian(0, bytes: 2) + bigEndian(1, bytes: 2) + bigEndian(UInt32(ticksPerQuarter), bytes: 2)
        file += Array("MTrk".utf8) + bigEndian(UInt32(track.count), bytes: 4) + track
        return Data(file)
    }

    static func variableLength(_ value: Int) -> [UInt8] {
        var value = max(0, value)
        var bytes = [UInt8(value & 0x7F)]
        value >>= 7
        while value > 0 {
            bytes.insert(UInt8(value & 0x7F) | 0x80, at: 0)
            value >>= 7
        }
        return bytes
    }

    static func bigEndian(_ value: UInt32, bytes count: Int) -> [UInt8] {
        (0..<count).reversed().map { UInt8((value >> (8 * UInt32($0))) & 0xFF) }
    }
}
