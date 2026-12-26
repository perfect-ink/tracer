import CoreGraphics
import Foundation

/// Maps between piano-roll points and (seconds, MIDI pitch), and finds what
/// is under the pointer. Pure, so it's easy to reason about and test.
/// What dragging in the piano roll does: select, move and stretch notes, or
/// draw their pitch.
enum PianoRollTool: Hashable {
    case pointer, pencil
}

struct PianoRollLayout {
    static let lowestPitch = 24   // C1
    static let highestPitch = 96  // C7
    static let rowHeight: CGFloat = 14
    static let edgeGrabWidth: CGFloat = 6

    var pointsPerSecond: CGFloat

    /// The points per second one step of zoom in or out from `scale`.
    static func zoomedIn(_ scale: CGFloat) -> CGFloat { min(1200, scale * 1.5) }
    static func zoomedOut(_ scale: CGFloat) -> CGFloat { max(20, scale / 1.5) }

    static func isBlackKey(_ pitch: Int) -> Bool { [1, 3, 6, 8, 10].contains(pitch % 12) }

    static var rowCount: Int { highestPitch - lowestPitch + 1 }
    static var contentHeight: CGFloat { CGFloat(rowCount) * rowHeight }

    func x(_ seconds: Double) -> CGFloat { CGFloat(seconds) * pointsPerSecond }
    func seconds(atX x: CGFloat) -> Double { Double(x / pointsPerSecond) }

    /// Top of the row for a (fractional) pitch.
    func y(_ pitch: Double) -> CGFloat { CGFloat(Double(Self.highestPitch) - pitch) * Self.rowHeight }
    func pitch(atY y: CGFloat) -> Double { Double(Self.highestPitch) - Double(y / Self.rowHeight) + 0.5 }

    func rect(for note: TracedNote) -> CGRect {
        CGRect(x: x(note.start), y: y(note.pitch), width: max(2, x(note.end) - x(note.start)), height: Self.rowHeight)
    }

    /// Grows in 30-second steps, so the roll doesn't resize on every frame of a take.
    func contentWidth(lastTime: Double) -> CGFloat { x(max(30, ((lastTime + 10) / 30).rounded(.up) * 30)) }

    enum Handle: Equatable {
        case body, startEdge, endEdge
    }

    /// The topmost note under `point` and which part of it.
    func hit(_ point: CGPoint, in notes: [TracedNote]) -> (note: TracedNote, handle: Handle)? {
        for note in notes.reversed() {
            let frame = rect(for: note)
            guard frame.contains(point) else { continue }
            let grab = min(Self.edgeGrabWidth, frame.width / 3)
            if point.x >= frame.maxX - grab { return (note, .endEdge) }
            if point.x <= frame.minX + grab { return (note, .startEdge) }
            return (note, .body)
        }
        return nil
    }
}
