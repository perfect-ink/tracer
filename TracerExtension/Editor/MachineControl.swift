import Foundation

/// Writes MIDI Machine Control "locate" messages, which Logic Pro and some
/// other DAWs take as "move the playhead here".
///
/// The message holds a timecode, and Tracer can't ask which frame rate the
/// project uses or what timecode its bar 1 has. It starts from Logic's usual
/// ones (25 frames, bar 1 at 01:00:00:00) and corrects itself from where the
/// playhead landed; see `learn(sent:landed:isPlaying:)`.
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
    private static let usualStart = 3600
    /// How far off a landing may be and still fit a frame rate, in seconds.
    private static let tolerance = 0.03
    /// The same while playing, when the moment the move arrived isn't known exactly.
    private static let playingTolerance = 1.5

    /// How a project counts: its frame rate, and the timecode where the song
    /// starts, in whole seconds.
    private struct Clock: Equatable {
        var rate = MachineControl.rates[0]
        var startSeconds = MachineControl.usualStart
    }

    private var clock = Clock()
    /// The last clock a landing agreed with, to go back to when a guess fails.
    private var trusted = Clock()
    /// How far into guessing where the song starts: 0 not guessing, 1 a start
    /// worked out from one landing, 2 the other usual start.
    private var guess = 0

    var rate: FrameRate { clock.rate }
    var startSeconds: Int { clock.startSeconds }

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
    /// playhead went, in seconds from the song's start. While playing, `landed`
    /// is where it went before it played on. Returns whether to send the move
    /// again, and then where that lands says whether the guess was right.
    mutating func learn(sent: Timecode, landed: Double, isPlaying: Bool = false) -> Bool {
        let late = landed - Self.landing(of: sent, on: clock)
        if abs(late) <= (isPlaying ? Self.playingTolerance : Self.tolerance) {
            trusted = clock
            guess = 0
            return false
        }
        if !isPlaying {
            // The same start with another frame rate is likelier than a new start.
            if let fit = Self.closest(Self.rates.map { Clock(rate: $0, startSeconds: startSeconds) }, sent, landed) {
                clock = fit
                return true
            }
            let shifted = Self.rates.map { rate in
                let off = Self.landing(of: sent, on: Clock(rate: rate, startSeconds: startSeconds)) - landed
                return Clock(rate: rate, startSeconds: startSeconds + Int(off.rounded()))
            }
            if guess == 0, let fit = Self.closest(shifted.filter { $0.startSeconds >= 0 }, sent, landed) {
                clock = fit
                guess = 1
                return true
            }
        }
        // Far off: try the other usual start. A DAW that stops at the song's
        // start or end doesn't show by how much it was off. While playing, an
        // early landing may just be a loop going round.
        let otherStart = late > Self.playingTolerance ? 0 : Self.usualStart
        if guess < 2, late > Self.playingTolerance || !isPlaying, startSeconds != otherStart {
            clock = Clock(rate: trusted.rate, startSeconds: otherStart)
            guess = 2
            return true
        }
        // Something else moved the playhead.
        clock = trusted
        guess = 0
        return false
    }

    /// The clock that puts `sent` nearest to where the playhead landed, if any does.
    private static func closest(_ clocks: [Clock], _ sent: Timecode, _ landed: Double) -> Clock? {
        func error(_ clock: Clock) -> Double { abs(landing(of: sent, on: clock) - landed) }
        return clocks.filter { error($0) <= tolerance }.min { error($0) < error($1) }
    }

    private static func landing(of timecode: Timecode, on clock: Clock) -> Double {
        Double((timecode.wholeSeconds - clock.startSeconds) * clock.rate.counted + timecode.frames) / clock.rate.real
    }
}
