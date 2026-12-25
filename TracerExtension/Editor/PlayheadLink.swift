import CoreMIDI
import Foundation
import QuartzCore

/// Moves the DAW's playhead, which a plugin can't do by itself, with messages
/// over a virtual MIDI port. Ableton Live gets them through Tracer's script
/// (`LiveScript/Tracer/__init__.py`, which describes them). Any other DAW, or
/// Live without the script, gets MIDI Machine Control (`MachineControl`).
///
/// One link serves every Tracer in the process, so the DAW sees one port. The
/// port appears when a Tracer window first opens. Main thread only.
final class PlayheadLink {
    static let shared = PlayheadLink()

    /// Whether Live's script is there and answering.
    private var isLive = false
    private var machineControl = MachineControl()
    /// The last machine control move: where to, as which timecode, and when.
    private var lastLocate: (seconds: Double, timecode: MachineControl.Timecode, time: CFTimeInterval)?
    /// Whether to explain the setup if the playhead doesn't follow: once, and
    /// not after it has followed.
    private var needsHelp = true

    private static let portName = "Tracer Playhead"
    private static let prefix: [UInt8] = [0xF0, 0x7D, 0x54]
    private static let end: UInt8 = 0xF7
    private static let ask = prefix + [0x01, end]
    private static let answer = prefix + [0x02, end]
    private static let ticksPerBeat = 960.0
    /// How long the script can stay silent before it counts as gone.
    private static let patience: CFTimeInterval = 3
    private static let sendInterval: TimeInterval = 1.0 / 30.0

    private let output = VirtualMIDIOutput(name: portName)
    private var client = MIDIClientRef()
    private var input = MIDIEndpointRef()
    private var lastAnswer: CFTimeInterval?
    /// Where the playhead should go next, while the last move settles.
    private var pending: (seconds: Double, beat: Double)?
    private var isWaiting = false

    private init() {
        MIDIClientCreateWithBlock(Self.portName as CFString, &client, nil)
        MIDIDestinationCreateWithBlock(client, Self.portName as CFString, &input) { [weak self] packets, _ in
            // On a MIDI thread.
            let isAnswer = packets.unsafeSequence().contains { Array($0.bytes()) == Self.answer }
            guard isAnswer else { return }
            DispatchQueue.main.async { self?.heardAnswer() }
        }
    }

    /// Asks whether Live's script is there. Call it about once a second.
    func check() {
        let silence = lastAnswer.map { CACurrentMediaTime() - $0 } ?? .infinity
        if silence > Self.patience { isLive = false }
        output.send(Self.ask)
    }

    /// Moves the playhead to a point in the song, given both in seconds and in
    /// quarter notes from its start. Moves that come faster than a DAW needs
    /// are skipped, but never the last.
    func movePlayhead(toSeconds seconds: Double, beat: Double) {
        guard !isWaiting else {
            pending = (seconds, beat)
            return
        }
        if isLive {
            lastLocate = nil
            output.send(Self.move(toBeat: beat))
        } else {
            locate(toSeconds: seconds)
        }
        isWaiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sendInterval) { [weak self] in
            guard let self else { return }
            isWaiting = false
            if let next = pending {
                pending = nil
                movePlayhead(toSeconds: next.seconds, beat: next.beat)
            }
        }
    }

    /// Tells the link where the playhead is a moment after a move, so the
    /// timecode can be corrected. Returns whether the move was sent again, and
    /// so whether to come back with where that one landed.
    func playheadLanded(atSeconds playhead: Double, isPlaying: Bool) -> Bool {
        if !isPlaying { needsHelp = false }
        guard !isLive, let last = lastLocate else { return false }
        lastLocate = nil
        let landed = isPlaying ? playhead - (CACurrentMediaTime() - last.time) : playhead
        guard machineControl.learn(sent: last.timecode, landed: landed, isPlaying: isPlaying) else { return false }
        locate(toSeconds: last.seconds)
        return true
    }

    private func locate(toSeconds seconds: Double) {
        let timecode = machineControl.timecode(atSeconds: seconds)
        lastLocate = (seconds, timecode, CACurrentMediaTime())
        output.send(MachineControl.locate(to: timecode))
    }

    /// Tells the link that a stopped playhead didn't move at all. Returns
    /// whether to explain the setup, which is true only once.
    func playheadStayed() -> Bool {
        // What was learned may be from another project, so start over.
        machineControl = MachineControl()
        lastLocate = nil
        defer { needsHelp = false }
        return needsHelp
    }

    private static func move(toBeat beat: Double) -> [UInt8] {
        let ticks = UInt64((min(max(0, beat), 1.0e6) * ticksPerBeat).rounded())
        let data = (0..<5).reversed().map { UInt8((ticks >> (7 * $0)) & 0x7F) }
        return prefix + [0x03] + data + [end]
    }

    private func heardAnswer() {
        lastAnswer = CACurrentMediaTime()
        isLive = true
    }
}
