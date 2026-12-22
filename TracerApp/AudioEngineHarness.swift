import AVFoundation
import AppKit
import AudioToolbox
import CoreAudioKit

/// Hosts Tracer in an AVAudioEngine with the mic as input, a small
/// record/play transport, and Tracer's own editor view.
@MainActor
final class AudioEngineHarness: ObservableObject {
    enum TransportState { case stopped, recording, playing }

    @Published private(set) var isRunning = false
    @Published private(set) var transportState: TransportState = .stopped
    /// Length of the last recording, in samples; Play loops over it.
    @Published private(set) var recordedLength: Double = 0
    @Published private(set) var pluginView: NSViewController?
    @Published private(set) var lastError: String?

    private let engine = AVAudioEngine()
    private var tracerUnit: AVAudioUnit?
    private let transport = HarnessTransport()
    private let virtualMIDIOutput = VirtualMIDIOutput(name: "Tracer")
    private var midiInput: SystemMIDIInput?

    // Mirrors TracerParameterAddress in the extension.
    private static let modeAddress: AUParameterAddress = 6

    /// Records the mic onto the timeline from the top. Output stays muted so the mic can't feed back.
    func record() async {
        await start()
        guard isRunning else { return }
        setMode(0)
        engine.mainMixerNode.outputVolume = 0
        transport.start()
        transportState = .recording
    }

    /// Plays the edited recording in a loop.
    func play() async {
        await start()
        guard isRunning, recordedLength > 0 else { return }
        setMode(1)
        engine.mainMixerNode.outputVolume = 1
        transport.start(loopLength: recordedLength)
        transportState = .playing
    }

    func stopTransport() {
        let ran = transport.stop()
        if transportState == .recording {
            recordedLength = ran
        }
        engine.mainMixerNode.outputVolume = 0
        transportState = .stopped
    }

    private func setMode(_ value: AUValue) {
        tracerUnit?.auAudioUnit.parameterTree?.parameter(withAddress: Self.modeAddress)?.value = value
    }

    /// Loads Tracer and its view without starting audio.
    func load() async {
        do {
            _ = try await resolveTracerUnit()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func start() async {
        guard !isRunning else { return }
        lastError = nil

        do {
            let unit = try await resolveTracerUnit()

            let sampleRate = engine.inputNode.outputFormat(forBus: 0).sampleRate
            let monoFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

            engine.connect(engine.inputNode, to: unit, format: monoFormat)
            engine.connect(unit, to: engine.mainMixerNode, format: monoFormat)
            // Keep the graph connected (so Tracer is actually pulled/rendered) without
            // risking mic-to-speaker feedback.
            engine.mainMixerNode.outputVolume = 0

            engine.prepare()
            try engine.start()
            isRunning = true
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stop() {
        guard isRunning else { return }
        stopTransport()
        engine.stop()
        if let tracerUnit {
            engine.disconnectNodeInput(tracerUnit)
            engine.disconnectNodeOutput(tracerUnit)
        }
        isRunning = false
    }

    private func resolveTracerUnit() async throws -> AVAudioUnit {
        if let tracerUnit {
            return tracerUnit
        }

        var description = AudioComponentDescription()
        description.componentType = kAudioUnitType_MusicEffect
        description.componentSubType = FourCharCode("Trcr")
        description.componentManufacturer = FourCharCode("Trcr")

        let unit = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AVAudioUnit, Error>) in
            AVAudioUnit.instantiate(with: description, options: []) { avAudioUnit, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let avAudioUnit {
                    continuation.resume(returning: avAudioUnit)
                } else {
                    continuation.resume(throwing: CocoaError(.fileReadUnknown))
                }
            }
        }

        engine.attach(unit)
        setUpMIDIOutput(on: unit)
        setUpMIDIInput(on: unit.auAudioUnit)
        transport.install(on: unit.auAudioUnit)
        tracerUnit = unit
        pluginView = await withCheckedContinuation { continuation in
            unit.auAudioUnit.requestViewController { continuation.resume(returning: $0) }
        }
        return unit
    }

    private func setUpMIDIOutput(on unit: AVAudioUnit) {
        unit.auAudioUnit.midiOutputEventBlock = { [weak self] _, _, length, midiBytes in
            guard length > 0 else { return noErr }
            let bytes = Array(UnsafeBufferPointer(start: midiBytes, count: length))
            DispatchQueue.main.async {
                self?.handleMIDI(bytes: bytes)
            }
            return noErr
        }
    }

    /// Keys from any MIDI device go to Tracer's MIDI input, where Live mode
    /// uses the held key as its target. The schedule block only exists while
    /// the engine has render resources, so it's read for every message.
    private func setUpMIDIInput(on unit: AUAudioUnit) {
        nonisolated(unsafe) let unit = unit
        midiInput = SystemMIDIInput(name: "Tracer", excluding: virtualMIDIOutput.source) { status, data1, data2 in
            guard let schedule = unit.scheduleMIDIEventBlock else { return }
            let bytes = [status, data1, data2]
            schedule(AUEventSampleTimeImmediate, 0, bytes.count, bytes)
        }
    }

    private func handleMIDI(bytes: [UInt8]) {
        virtualMIDIOutput.send(bytes)
    }
}

private extension FourCharCode {
    init(_ string: StaticString) {
        precondition(string.utf8CodeUnitCount == 4)
        self = string.withUTF8Buffer { buffer in
            buffer.reduce(0) { ($0 << 8) + FourCharCode($1) }
        }
    }
}
