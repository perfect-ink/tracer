import CoreMIDI

/// Listens to every MIDI source on the Mac (keyboards, other apps) and hands
/// each MIDI 1.0 channel message to `forward`, so keys played while the
/// standalone app runs reach Tracer's MIDI input, as a DAW track would. New
/// devices are picked up when they're plugged in. Tracer's own virtual
/// source is skipped, or its traced notes would loop back in as targets.
final class SystemMIDIInput: @unchecked Sendable {
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connected: [MIDIEndpointRef] = []
    private let excluded: MIDIEndpointRef
    private let forward: @Sendable (UInt8, UInt8, UInt8) -> Void

    /// `forward` runs on CoreMIDI's thread.
    init(name: String, excluding excluded: MIDIEndpointRef, forward: @escaping @Sendable (UInt8, UInt8, UInt8) -> Void) {
        self.excluded = excluded
        self.forward = forward
        MIDIClientCreateWithBlock(name as CFString, &client) { [weak self] notification in
            if notification.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { self?.connectSources() }
            }
        }
        MIDIInputPortCreateWithProtocol(client, "\(name) In" as CFString, ._1_0, &port) { [weak self] list, _ in
            self?.receive(list)
        }
        connectSources()
    }

    private func connectSources() {
        guard port != 0 else { return }
        for source in connected {
            MIDIPortDisconnectSource(port, source)
        }
        connected.removeAll()
        for index in 0..<MIDIGetNumberOfSources() {
            let source = MIDIGetSource(index)
            guard source != 0, source != excluded else { continue }
            if MIDIPortConnectSource(port, source, nil) == noErr {
                connected.append(source)
            }
        }
    }

    /// The port speaks MIDI 1.0, so channel messages arrive as one-word
    /// Universal MIDI Packets of type 2; everything else is skipped by size.
    private func receive(_ list: UnsafePointer<MIDIEventList>) {
        for packet in list.unsafeSequence() {
            let count = Int(packet.pointee.wordCount)
            withUnsafeBytes(of: packet.pointee.words) { raw in
                let words = raw.bindMemory(to: UInt32.self)
                var index = 0
                while index < min(count, words.count) {
                    let word = words[index]
                    let type = Int(word >> 28)
                    if type == 0x2 {
                        forward(UInt8((word >> 16) & 0xFF), UInt8((word >> 8) & 0x7F), UInt8(word & 0x7F))
                    }
                    index += Self.wordsForType[type]
                }
            }
        }
    }

    private static let wordsForType = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]

    deinit {
        if port != 0 { MIDIPortDispose(port) }
        if client != 0 { MIDIClientDispose(client) }
    }
}
