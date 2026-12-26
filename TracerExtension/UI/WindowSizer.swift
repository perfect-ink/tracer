import AppKit
import SwiftUI
import VoltaNative

/// The size of Tracer's window, and asking the host to change it. A host may
/// follow at once, or keep its window until the next time it opens. Tracer
/// can't see which.
@MainActor
final class WindowSizer: ObservableObject {
    /// The least the controls need without being cut off.
    nonisolated static let minimum = NSSize(width: 860, height: 460)
    private static let standard = NSSize(width: 900, height: 560)
    private static let widthKey = "windowWidth"
    private static let heightKey = "windowHeight"

    /// The host lets people resize the window itself, so Tracer needn't.
    /// A host doesn't say so, but the window changes without Tracer asking.
    @Published private(set) var hostResizes = false

    private(set) var size: NSSize
    private weak var controller: NSViewController?
    private var shownSize: NSSize?
    /// Until when changes may be the host still following a request, or opening the window.
    private var settlesAt = Date.distantFuture

    init(controller: NSViewController) {
        self.controller = controller
        size = Self.saved
    }

    /// The size chosen last, in any project, or as much of it as this screen holds.
    private static var saved: NSSize {
        let defaults = UserDefaults.standard
        let width = defaults.double(forKey: widthKey), height = defaults.double(forKey: heightKey)
        return fitted(width > 0 && height > 0 ? NSSize(width: width, height: height) : standard)
    }

    /// Between the least the controls need and what the screen has room for,
    /// with the host's title bar.
    private static func fitted(_ size: NSSize) -> NSSize {
        let room = NSScreen.main?.visibleFrame.size ?? size
        return NSSize(width: max(minimum.width, min(size.width, room.width)).rounded(),
                      height: max(minimum.height, min(size.height, room.height - 40)).rounded())
    }

    func resize(to wanted: NSSize) {
        let fitted = Self.fitted(wanted)
        settlesAt = Date(timeIntervalSinceNow: 1)
        guard fitted != size else { return }
        size = fitted
        request()
    }

    /// Starts from the size the window really has, which the host may have changed.
    func startResizing() -> NSSize {
        if let shown = controller?.view.bounds.size, Self.differ(shown, size) { size = shown }
        return size
    }

    /// Keeps the size for every project.
    func save() {
        UserDefaults.standard.set(size.width, forKey: Self.widthKey)
        UserDefaults.standard.set(size.height, forKey: Self.heightKey)
    }

    func resetToStandard() {
        resize(to: Self.standard)
        save()
    }

    /// Picks up a size chosen in another Tracer.
    func windowWillOpen() {
        shownSize = nil
        settlesAt = Date(timeIntervalSinceNow: 1)
        // A host that resizes the window itself also remembers its size.
        guard !hostResizes else { return }
        size = Self.saved
        request()
    }

    /// The host may size the view before showing it again, which isn't someone resizing it.
    func windowWillClose() {
        settlesAt = .distantFuture
    }

    /// In a plugin's own process the host only hears of a new size when the
    /// window holding the view there changes. In the host's process that
    /// window is the host's own, so it's left alone.
    private func request() {
        controller?.preferredContentSize = size
        if Bundle.main.bundlePath.hasSuffix(".appex") {
            controller?.view.window?.setContentSize(size)
        }
    }

    /// Notices when the host changed the window by itself.
    func windowChanged(to changed: NSSize) {
        defer { shownSize = changed }
        guard !hostResizes, let shownSize, Date() > settlesAt,
              Self.differ(changed, shownSize), Self.differ(changed, size) else { return }
        hostResizes = true
    }

    private static func differ(_ a: NSSize, _ b: NSSize) -> Bool {
        abs(a.width - b.width) > 2 || abs(a.height - b.height) > 2
    }
}

/// The corner that resizes the window when dragged, and puts it back to its
/// standard size when double-clicked. Gone once the host resizes the window itself.
struct ResizeCorner: View {
    @ObservedObject var sizer: WindowSizer
    @State private var isHovering = false
    @Environment(\.voltaPalette) private var palette

    static let side: CGFloat = 20

    var body: some View {
        if !sizer.hostResizes {
            Canvas { context, size in
                // Far enough in for a window's round corner not to cut it off.
                let edge = size.width - 6
                var lines = Path()
                for length in [4.0, 8.0] {
                    lines.move(to: CGPoint(x: edge - length, y: edge))
                    lines.addLine(to: CGPoint(x: edge, y: edge - length))
                }
                context.stroke(lines, with: .color(palette.text.opacity(isHovering ? 0.8 : 0.4)),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round))
            }
            .overlay { ResizeCornerMouse(sizer: sizer, isHovering: $isHovering) }
            .frame(width: Self.side, height: Self.side)
            .tooltip("Drag to resize, double-click to reset")
            .accessibilityElement()
            .accessibilityLabel("Window size")
            .accessibilityValue("\(Int(sizer.size.width)) by \(Int(sizer.size.height))")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 80 : -80
                sizer.resize(to: NSSize(width: sizer.size.width + step, height: sizer.size.height + step * 0.6))
                sizer.save()
            }
        }
    }
}

/// Follows the mouse on the screen rather than in the view, which moves as the window grows.
private struct ResizeCornerMouse: NSViewRepresentable {
    let sizer: WindowSizer
    @Binding var isHovering: Bool

    func makeNSView(context: Context) -> MouseView { MouseView() }

    func updateNSView(_ view: MouseView, context: Context) {
        view.sizer = sizer
        view.hoverChanged = { isHovering = $0 }
    }

    final class MouseView: NSView {
        weak var sizer: WindowSizer?
        var hoverChanged: ((Bool) -> Void)?
        private var start: (mouse: NSPoint, size: NSSize)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        /// The window must not move instead.
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            guard let sizer else { return }
            if event.clickCount == 2 {
                start = nil
                sizer.resetToStandard()
            } else {
                start = (NSEvent.mouseLocation, sizer.startResizing())
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let mouse = NSEvent.mouseLocation
            sizer?.resize(to: NSSize(width: start.size.width + mouse.x - start.mouse.x,
                                     height: start.size.height + start.mouse.y - mouse.y))
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            sizer?.save()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                           owner: self))
        }

        override func mouseEntered(with event: NSEvent) { hoverChanged?(true) }
        override func mouseExited(with event: NSEvent) { hoverChanged?(false) }

        override func cursorUpdate(with event: NSEvent) {
            if #available(macOS 15.0, *) {
                NSCursor.frameResize(position: .bottomRight, directions: .all).set()
            } else {
                NSCursor.crosshair.set()
            }
        }
    }
}
