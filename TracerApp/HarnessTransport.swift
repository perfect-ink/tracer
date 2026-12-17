import AudioToolbox
import os

/// A minimal host transport for the standalone app, so Tracer can record and
/// play back on a timeline the way it does in a DAW.
///
/// A pre-render observer on the audio unit advances the position from the
/// render timestamps, and the transport block Tracer calls reads it. Both run
/// on the render thread; the lock is only ever held for a few loads and stores.
final class HarnessTransport: @unchecked Sendable {
    private struct State {
        var moving = false
        var origin: Double?
        var position: Double = 0
        var loopLength: Double = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Starts from the top. With `loopLength` > 0 (samples), playback loops.
    func start(loopLength: Double = 0) {
        state.withLock { $0 = State(moving: true, origin: nil, position: 0, loopLength: loopLength) }
    }

    /// Stops, and returns how many samples the transport ran for.
    @discardableResult
    func stop() -> Double {
        state.withLock { state in
            state.moving = false
            return state.position
        }
    }

    func install(on audioUnit: AUAudioUnit) {
        _ = audioUnit.token(byAddingRenderObserver: { [weak self] flags, timestamp, _, _ in
            guard flags.contains(.unitRenderAction_PreRender) else { return }
            let sampleTime = timestamp.pointee.mSampleTime
            self?.state.withLock { state in
                guard state.moving else { return }
                let origin = state.origin ?? sampleTime
                state.origin = origin
                var position = sampleTime - origin
                if state.loopLength > 0 {
                    position = position.truncatingRemainder(dividingBy: state.loopLength)
                }
                state.position = position
            }
        })

        audioUnit.transportStateBlock = { [weak self] flags, position, _, _ in
            guard let self else { return false }
            let snapshot = self.state.withLock { $0 }
            flags?.pointee = snapshot.moving ? [.changed, .moving] : []
            position?.pointee = snapshot.position
            return true
        }
    }
}
