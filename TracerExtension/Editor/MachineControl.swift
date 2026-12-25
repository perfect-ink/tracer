import Foundation

/// Writes MIDI Machine Control "locate" messages, which Logic Pro and some
/// other DAWs take as "move the playhead here".
///
/// The message holds a timecode, and Tracer can't ask which frame rate the
/// project uses or what timecode its bar 1 has. It starts from Logic's usual
/// ones (25 frames, bar 1 at 01:00:00:00) and corrects itself from where the
/// playhead landed; see `learn(sent:landed:)`.
struct MachineControl: Equatable {
    struct FrameRate: Equatable {
        /// Frames counted in each second of timecode.
        let counted: Int
        /// Frames that really pass in a second.
        let real: Double
    }

    struct Timecode: Equatable {
        var hours = 0, minutes = 0, seconds = 0, frames = 0
        var wholeSeconds: Int { hours * 3600 + minutes * 60 + seconds }
    }

    /// Drop-frame timecode stays within two frames of real time, so 30 stands in for it.
    static let rates = [FrameRate(counted: 25, real: 25), FrameRate(counted: 24, real: 24),
                        FrameRate(counted: 30, real: 30), FrameRate(counted: 24, real: 24 / 1.001),
                        FrameRate(counted: 30, real: 30 / 1.001)]
    /// How far off a landing may be and still fit a frame rate, in seconds.
    private static let tolerance = 0.03

    private(set) var rate = Self.rates[0]
    /// The timecode where the song starts, in whole seconds.
    private(set) var startSeconds = 3600

    /// The timecode of a point in the song, to the nearest frame.
    func timecode(atSeconds seconds: Double) -> Timecode {
        let day = 24 * 3600 * rate.counted
        let frame = (Int((max(0, min(seconds, 86_400)) * rate.real).rounded()) + startSeconds * rate.counted) % day
        let whole = frame / rate.counted
        return Timecode(hours: whole / 3600, minutes: whole / 60 % 60, seconds: whole % 60,
                        frames: frame % rate.counted)
    }

    /// Asks every device to go to `timecode`.
    static func locate(to timecode: Timecode) -> [UInt8] {
        [0xF0, 0x7F, 0x7F, 0x06, 0x44, 0x06, 0x01,
         UInt8(timecode.hours), UInt8(timecode.minutes), UInt8(timecode.seconds), UInt8(timecode.frames), 0x00, 0xF7]
    }

    /// Works out the project's frame rate and starting timecode from where the
    /// playhead went, in seconds from the song's start. Returns whether
    /// anything changed, so the move can be sent again. A landing that fits
    /// nothing is ignored: something else moved the playhead.
    mutating func learn(sent: Timecode, landed: Double) -> Bool {
        if abs(Self.landing(of: sent, rate: rate, start: startSeconds) - landed) <= Self.tolerance { return false }
        // The same start with another frame rate is likelier than a new start.
        var best: (rate: FrameRate, start: Int, error: Double)?
        for candidate in Self.rates {
            let error = abs(Self.landing(of: sent, rate: candidate, start: startSeconds) - landed)
            if error <= Self.tolerance, error < best?.error ?? .infinity { best = (candidate, startSeconds, error) }
        }
        if best == nil {
            for candidate in [rate] + Self.rates {
                let off = Self.landing(of: sent, rate: candidate, start: startSeconds) - landed
                let start = startSeconds + Int(off.rounded())
                guard start >= 0 else { continue }
                let error = abs(Self.landing(of: sent, rate: candidate, start: start) - landed)
                if error <= Self.tolerance, error < best?.error ?? .infinity { best = (candidate, start, error) }
            }
        }
        guard let best else { return false }
        rate = best.rate
        startSeconds = best.start
        return true
    }

    private static func landing(of timecode: Timecode, rate: FrameRate, start: Int) -> Double {
        Double((timecode.wholeSeconds - start) * rate.counted + timecode.frames) / rate.real
    }
}
