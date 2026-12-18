import AVFoundation

/// Reads an audio file and traces it the way Record mode would, off the main
/// thread. `TracerEditor.importAudio(from:)` loads the result.
enum AudioImport {
    enum Failure: LocalizedError {
        case unreadable
        case tooLong
        case empty
        case recording

        var errorDescription: String? {
            switch self {
            case .unreadable: return "Tracer couldn't read that file as audio."
            case .tooLong: return "That file is longer than Tracer can hold (about 90 minutes)."
            case .empty: return "That file has no audio in it."
            case .recording: return "Stop recording before importing audio."
            }
        }
    }

    /// A traced take: what Record mode would have sent while recording it.
    struct Take: @unchecked Sendable {
        var samples: [Float]
        var events: [TraceEvent]
        var firstHop: Int64
        var curve: [Float]
    }

    /// Decodes `url` to mono at `sampleRate` and traces its notes, placed at the
    /// start of the timeline. Slow for long files; call it off the main thread.
    static func trace(_ url: URL, sampleRate: Double, maxSamples: Int64, options: TraceOptions) throws -> Take {
        let samples = try readMono(url, sampleRate: sampleRate, maxSamples: maxSamples)
        var tracer = OfflineTracer()
        samples.withUnsafeBufferPointer { buffer in
            tracer.trace(buffer.baseAddress, Int64(buffer.count), sampleRate, 0, options)
        }
        let events = (0..<tracer.eventCount()).map { tracer.eventAt($0) }
        let curve = (0..<tracer.curveCount()).map { tracer.curveAt($0) }
        return Take(samples: samples, events: events, firstHop: tracer.firstHop(), curve: curve)
    }

    /// The whole file as mono Float32 at `sampleRate`, mixing channels down.
    static func readMono(_ url: URL, sampleRate: Double, maxSamples: Int64) throws -> [Float] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let file = try? AVAudioFile(forReading: url) else { throw Failure.unreadable }
        guard file.length > 0 else { throw Failure.empty }
        let sourceFormat = file.processingFormat
        let outputLength = Double(file.length) * sampleRate / sourceFormat.sampleRate
        guard outputLength < Double(maxSamples) else { throw Failure.tooLong }

        guard let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                               channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let output = AVAudioPCMBuffer(pcmFormat: targetFormat,
                                            frameCapacity: AVAudioFrameCount(outputLength.rounded(.up)) + 4096)
        else { throw Failure.unreadable }
        do {
            try file.read(into: input)
        } catch {
            throw Failure.unreadable
        }
        converter.downmix = true

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let channel = output.floatChannelData?[0] else { throw Failure.unreadable }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

/// The choices on the import sheet. The filters only clean up what the
/// detector hears; the imported audio plays back untouched.
struct ImportSettings: Equatable {
    var lowCutHz: Double = 80        // 0 = off
    var highCutHz: Double = 0        // 0 = off
    var gateDb: Double = -40
    var legatoMs: Double = 0         // 0 = off
}
