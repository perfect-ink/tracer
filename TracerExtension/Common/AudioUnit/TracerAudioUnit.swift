import AVFoundation
import CoreAudioKit
import os

public class TracerAudioUnit: AUAudioUnit, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.tracer.Tracer.TracerExtension", category: "TracerAudioUnit")

    // C++ Objects
    var kernel = TracerDSPKernel()
    var processHelper: AUProcessHelper?
    var inputBus = BufferedInputBus()

    /// The traced notes and recorded audio, kept for the life of the plugin
    /// and saved with its state.
    private(set) lazy var editor = TracerEditor(audioUnit: self)
    /// Whether the kernel has been given the host's sample rate yet.
    private(set) var kernelInitialized = false

    private var outputBus: AUAudioUnitBus?
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!

    @objc override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
        // Tracer only tracks a single monophonic pitch, so both busses are fixed mono.
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        try super.init(componentDescription: componentDescription, options: options)
        outputBus = try AUAudioUnitBus(format: format)
        outputBus?.maximumChannelCount = 1

        // Create the input and output busses.
        inputBus.initialize(format, 1)

        // Create the input and output bus arrays.
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: AUAudioUnitBusType.input, busses: [inputBus.bus!])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: AUAudioUnitBusType.output, busses: [outputBus!])

        processHelper = AUProcessHelper(&kernel, &inputBus)
        _ = editor
    }

    public override var inputBusses: AUAudioUnitBusArray {
        return _inputBusses
    }

    public override var outputBusses: AUAudioUnitBusArray {
        return _outputBusses
    }

    public override var channelCapabilities: [NSNumber] {
        get {
            return [NSNumber(value: 1), NSNumber(value: 1)]
        }
    }

    public override var maximumFramesToRender: AUAudioFrameCount {
        get {
            return kernel.maximumFramesToRender()
        }

        set {
            kernel.setMaximumFramesToRender(newValue)
        }
    }

    public override var shouldBypassEffect: Bool {
        get {
            return kernel.isBypassed()
        }

        set {
            kernel.setBypass(newValue)
        }
    }

    /// Live mode corrects the vocal a little behind real time; the host
    /// compensates by this much. Record and Play add no delay.
    public override var latency: TimeInterval {
        let sampleRate = outputBus?.format.sampleRate ?? 44_100
        return Double(kernel.latencySamples()) / sampleRate
    }

    /// Every size the controls fit in works, so a host may resize the window freely.
    public override func supportedViewConfigurations(_ available: [AUAudioUnitViewConfiguration]) -> IndexSet {
        // Shows in the log which hosts size plugin windows themselves.
        Self.log.debug("host offers view sizes \(available.map { "\(Int($0.width))x\(Int($0.height))" }.joined(separator: " "), privacy: .public)")
        return IndexSet(available.indices.filter {
            available[$0].width >= WindowSizer.minimum.width && available[$0].height >= WindowSizer.minimum.height
        })
    }

    // MARK: - MIDI
    public override var midiOutputNames: [String] {
        return ["Tracer MIDI Out"]
    }

    // MARK: - State

    /// Adds the traced notes and recorded audio to the host's saved state.
    public override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            if let session = editor.encodedSession() {
                state[TracerEditor.stateKey] = session
            }
            return state
        }
        set {
            super.fullState = newValue
            if let session = newValue?[TracerEditor.stateKey] as? Data {
                editor.restore(from: session)
            }
        }
    }

    // MARK: - Rendering
    public override var internalRenderBlock: AUInternalRenderBlock {
        return processHelper!.internalRenderBlock()
    }

    // Allocate resources required to render.
    // Subclassers should call the superclass implementation.
    public override func allocateRenderResources() throws {
        let inputChannelCount = self.inputBusses[0].format.channelCount
        let outputChannelCount = self.outputBusses[0].format.channelCount

        if outputChannelCount != inputChannelCount {
            setRenderResourcesAllocated(false)
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FailedInitialization), userInfo: nil)
        }

        inputBus.allocateRenderResources(self.maximumFramesToRender)

        if let midiBlock = self.midiOutputEventBlock {
            kernel.setMIDIOutputEventBlock(midiBlock)
        }
        // Recording and playback follow the host timeline.
        kernel.setTransportStateBlock(self.transportStateBlock)
        kernel.setMusicalContextBlock(self.musicalContextBlock)
        // A recording made at another rate is carried over and converted, so
        // it keeps its pitch and timing.
        let sampleRate = outputBus!.format.sampleRate
        let carried = kernelInitialized && kernel.sampleRate() != sampleRate ? editor.encodedSession() : nil
        kernel.initialize(Int32(inputChannelCount), Int32(outputChannelCount), sampleRate)
        kernelInitialized = true
        processHelper?.setChannelCount(UInt32(inputChannelCount), UInt32(outputChannelCount))

        try super.allocateRenderResources()
        editor.renderResourcesDidAllocate(carrying: carried)
    }

    // Deallocate resources allocated in allocateRenderResources().
    // Subclassers should call the superclass implementation.
    public override func deallocateRenderResources() {
        kernel.deInitialize()
        super.deallocateRenderResources()
    }

    public func setupParameterTree(_ parameterTree: AUParameterTree) {
        self.parameterTree = parameterTree

        // Set the Parameter default values before setting up the parameter callbacks.
        for param in parameterTree.allParameters {
            kernel.setParameter(param.address, param.value)
        }

        setupParameterCallbacks()
    }

    private func setupParameterCallbacks() {
        // implementorValueObserver is called when a parameter changes value.
        parameterTree?.implementorValueObserver = { [weak self] param, value -> Void in
            guard let self else { return }
            // Mode and Low Latency change the reported latency; tell the host.
            let changesLatency = param.address == TracerParameterAddress.mode.rawValue
                || param.address == TracerParameterAddress.lowLatency.rawValue
            if changesLatency { self.willChangeValue(forKey: "latency") }
            self.kernel.setParameter(param.address, value)
            if changesLatency { self.didChangeValue(forKey: "latency") }
        }

        // implementorValueProvider is called when the value needs to be refreshed.
        parameterTree?.implementorValueProvider = { [weak self] param in
            return self!.kernel.getParameter(param.address)
        }

        // A function to provide string representations of parameter values.
        parameterTree?.implementorStringFromValueCallback = { param, valuePtr in
            guard let value = valuePtr?.pointee else {
                return "-"
            }
            if let strings = param.valueStrings, strings.indices.contains(Int(value)) {
                return strings[Int(value)]
            }
            return NSString.localizedStringWithFormat("%.f", value) as String
        }
    }
}
