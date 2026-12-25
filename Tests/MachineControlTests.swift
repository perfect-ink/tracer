import Foundation

/// Tests for the messages that move the playhead in Logic Pro and other DAWs.
@main
struct MachineControlTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    /// Where a DAW with this frame rate and starting timecode would go.
    static func daw(_ timecode: MachineControl.Timecode, counted: Int, real: Double, start: Int) -> Double {
        Double((timecode.wholeSeconds - start) * counted + timecode.frames) / real
    }

    static func main() {
        testMessage()
        testLearnsFrameRates()
        testLearnsStart()
        testIgnoresOtherMoves()
        testStopsAtSongEnd()
        testLearnsWhilePlaying()
        testNewProject()
        print(failures == 0 ? "Machine control tests passed" : "\(failures) machine control tests failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func testMessage() {
        let code = MachineControl().timecode(atSeconds: 65.4)
        check(code == .init(hours: 1, minutes: 1, seconds: 5, frames: 10), "65.4 s is 01:01:05:10")
        check(MachineControl.locate(to: code) ==
              [0xF0, 0x7F, 0x7F, 0x06, 0x44, 0x06, 0x01, 1, 1, 5, 10, 0, 0xF7], "the locate message")
        check(MachineControl().timecode(atSeconds: -1) == .init(hours: 1), "before the song is its start")
        check(MachineControl().timecode(atSeconds: 9.99) == .init(hours: 1, seconds: 10), "rounding up carries over")
        let late = MachineControl().timecode(atSeconds: 86_400)
        check(late.hours < 24, "timecode wraps at a day")
    }

    static func testLearnsFrameRates() {
        for rate in MachineControl.rates {
            var control = MachineControl()
            // Later moves tell the rates apart when the first one can't.
            for target in [12.92, 183.7, 40.8, 301.36] {
                let sent = control.timecode(atSeconds: target)
                let landed = daw(sent, counted: rate.counted, real: rate.real, start: 3600)
                if control.learn(sent: sent, landed: landed) {
                    let again = control.timecode(atSeconds: target)
                    let second = daw(again, counted: rate.counted, real: rate.real, start: 3600)
                    check(abs(second - target) < 0.06, "\(rate) lands on \(target), not \(second)")
                } else {
                    check(abs(landed - target) < 0.06, "\(rate) was already right at \(target)")
                }
            }
        }
    }

    static func testLearnsStart() {
        for start in [0, 3590, 36_000] {
            var control = MachineControl()
            let sent = control.timecode(atSeconds: 20.4)
            let landed = daw(sent, counted: 25, real: 25, start: start)
            // A song can't go before its start, so a DAW would stop there.
            guard landed >= 0 else { continue }
            check(control.learn(sent: sent, landed: landed), "a song starting at \(start) s is noticed")
            check(control.startSeconds == start && control.rate.counted == 25, "it starts at \(start) s")
        }
    }

    static func testIgnoresOtherMoves() {
        var control = MachineControl()
        let sent = control.timecode(atSeconds: 20)
        check(!control.learn(sent: sent, landed: 20), "landing where asked changes nothing")
        check(!control.learn(sent: sent, landed: 7.37), "a move that fits no timecode is ignored")
        check(control == MachineControl(), "and nothing is learned from it")
    }

    /// Moves to `target` as the plugin does, checking each landing up to four
    /// times, in a DAW whose playhead can't leave the song.
    static func move(_ control: inout MachineControl, to target: Double, fps: Int = 25, start: Int,
                     length: Double, isPlaying: Bool = false) -> Double {
        var landed = 0.0
        for _ in 0..<4 {
            let sent = control.timecode(atSeconds: target)
            landed = min(length, max(0, daw(sent, counted: fps, real: Double(fps), start: start)))
            if !control.learn(sent: sent, landed: landed + (isPlaying ? 0.15 : 0), isPlaying: isPlaying) { break }
        }
        return landed
    }

    static func testStopsAtSongEnd() {
        for fps in [24, 25, 30] {
            // Song ends that do and don't look like a different starting timecode.
            for length in [240.0, 240.4, 187.37] {
                var control = MachineControl()
                for target in [20.4, 95.0, 12.92] {
                    let landed = move(&control, to: target, fps: fps, start: 0, length: length)
                    check(abs(landed - target) < 0.05, "\(fps) fps, \(length) s: \(target) landed on \(landed)")
                }
                check(control.startSeconds == 0, "a song that stops at \(length) s starts at zero")
            }
        }
    }

    static func testLearnsWhilePlaying() {
        for length in [240.0, 90_000.0] {
            var control = MachineControl()
            let landed = move(&control, to: 20.4, start: 0, length: length, isPlaying: true)
            check(abs(landed - 20.4) < 0.05 && control.startSeconds == 0, "a start at zero is noticed while playing")
        }
        var control = MachineControl()
        let sent = control.timecode(atSeconds: 60)
        check(!control.learn(sent: sent, landed: 42, isPlaying: true), "a loop going round isn't a new start")
        check(control == MachineControl(), "and nothing is learned from it")
    }

    static func testNewProject() {
        var control = MachineControl()
        _ = move(&control, to: 20.4, start: 0, length: 240)
        let landed = move(&control, to: 31.2, start: 3600, length: 240)
        check(abs(landed - 31.2) < 0.05, "a new project with the usual start is noticed, not \(landed)")
    }
}
