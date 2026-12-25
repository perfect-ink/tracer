import CoreMIDI
import Foundation
import QuartzCore

/// Moves Ableton Live's playhead, which a plugin can't do by itself, by asking
/// Tracer's script in Live (`LiveScript/Tracer/__init__.py`, which describes
/// the messages) over a virtual MIDI port.
///
/// One link serves every Tracer in the process, so Live sees one port. The
/// port appears when a Tracer window first opens. Main thread only.
final class LiveLink: ObservableObject {
    static let shared = LiveLink()

    /// Whether the script is there and answering.
    @Published private(set) var isConnected = false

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
    private var pendingBeat: Double?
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

    /// Asks whether the script is there. Call it about once a second.
    func check() {
        let silence = lastAnswer.map { CACurrentMediaTime() - $0 } ?? .infinity
        if isConnected, silence > Self.patience { isConnected = false }
        output.send(Self.ask)
    }

    /// Moves Live's playhead, in quarter notes from the start of the song.
    /// Moves that come faster than Live needs are skipped, but never the last.
    func movePlayhead(toBeat beat: Double) {
        guard isConnected else { return }
        guard !isWaiting else {
            pendingBeat = beat
            return
        }
        output.send(Self.move(toBeat: beat))
        isWaiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sendInterval) { [weak self] in
            guard let self else { return }
            isWaiting = false
            if let next = pendingBeat {
                pendingBeat = nil
                movePlayhead(toBeat: next)
            }
        }
    }

    private static func move(toBeat beat: Double) -> [UInt8] {
        let ticks = UInt64((min(max(0, beat), 1.0e6) * ticksPerBeat).rounded())
        let data = (0..<5).reversed().map { UInt8((ticks >> (7 * $0)) & 0x7F) }
        return prefix + [0x03] + data + [end]
    }

    private func heardAnswer() {
        lastAnswer = CACurrentMediaTime()
        if !isConnected { isConnected = true }
    }
}
