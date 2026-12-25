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
}
