import SwiftUI
import VoltaNative

/*
 Tooltips drawn inside Tracer's own window. macOS shows an app's tooltips
 (SwiftUI's `help`) only while that app is active, and the plugin's process
 never is inside a host.
 */
extension View {
    /// Explains this view after the pointer has rested on it for a moment.
    func tooltip(_ text: String) -> some View { modifier(TooltipModifier(text: text)) }

    /// Draws the tooltips of everything inside, over this view.
    func showsTooltips() -> some View { modifier(TooltipHost()) }

    /// For controls that are in place but covered or hidden.
    func tooltipsDisabled(_ disabled: Bool = true) -> some View {
        transformEnvironment(\.tooltipCenter) { if disabled { $0 = nil } }
    }
}

private struct TooltipCenterKey: EnvironmentKey {
    static let defaultValue: TooltipCenter? = nil
}

private extension EnvironmentValues {
    var tooltipCenter: TooltipCenter? {
        get { self[TooltipCenterKey.self] }
        set { self[TooltipCenterKey.self] = newValue }
    }
}

/// Which tooltip is showing, for one window or sheet.
@MainActor
private final class TooltipCenter: ObservableObject {
    struct Tip: Equatable {
        var text: String
        /// The control it explains, in the area's coordinates.
        var control: CGRect
    }

    @Published private(set) var tip: Tip?
    /// Covers the whole area tooltips are drawn in.
    weak var area: NSView?

    private static let delay = 0.6
    /// Moving on to the next control within this long shows its tooltip at once.
    private static let carryOver = 0.3
    private weak var hovered: NSView?
    private var pending: Task<Void, Never>?
    private var hiddenAt = -Double.infinity
    private var pressMonitor: Any?

    func entered(_ view: TooltipTrackingView) {
        // A control inside another that also has a tooltip is the one meant.
        if let hovered, view.bounds.contains(view.convert(hovered.bounds, from: hovered)) { return }
        let isCarriedOver = tip != nil || CACurrentMediaTime() - hiddenAt < Self.carryOver
        hide()
        guard !view.text.isEmpty else { return }
        hovered = view
        // Pressing the control means the tooltip is no longer needed.
        pressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.hide() }
            return event
        }
        pending = Task { [weak self, weak view] in
            if !isCarriedOver { try? await Task.sleep(for: .seconds(Self.delay)) }
            guard !Task.isCancelled, let self, let view, let area = self.area, view.window != nil else { return }
            self.tip = Tip(text: view.text, control: view.convert(view.bounds, to: area))
        }
    }

    func exited(_ view: TooltipTrackingView) {
        if hovered === view { hide() }
    }

    private func hide() {
        pending?.cancel()
        pending = nil
        hovered = nil
        if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
        pressMonitor = nil
        if tip != nil {
            tip = nil
            hiddenAt = CACurrentMediaTime()
        }
    }
}

private struct TooltipModifier: ViewModifier {
    let text: String
    @Environment(\.tooltipCenter) private var center

    func body(content: Content) -> some View {
        content
            .background(TooltipTracker(text: text, center: center))
            .accessibilityHint(text)
    }
}

/// Notices the pointer over a control, also in a process that isn't active and
/// over a disabled control, and never takes a click.
private struct TooltipTracker: NSViewRepresentable {
    let text: String
    let center: TooltipCenter?

    func makeNSView(context: Context) -> TooltipTrackingView { TooltipTrackingView() }

    func updateNSView(_ view: TooltipTrackingView, context: Context) {
        view.text = text
        view.center = center
    }
}

private final class TooltipTrackingView: NSView {
    var text = ""
    weak var center: TooltipCenter?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Not in updateTrackingAreas(), which the plugin's window doesn't call.
        // .inVisibleRect follows the view's size.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseEntered(with event: NSEvent) { center?.entered(self) }
    override func mouseExited(with event: NSEvent) { center?.exited(self) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil, let center else { return }
        // Not while SwiftUI is taking the view out.
        DispatchQueue.main.async { center.exited(self) }
    }
}

private struct TooltipHost: ViewModifier {
    @State private var center = TooltipCenter()

    func body(content: Content) -> some View {
        content
            .environment(\.tooltipCenter, center)
            .overlay { TooltipLayer(center: center) }
    }
}

private struct TooltipLayer: View {
    @ObservedObject var center: TooltipCenter
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        ZStack {
            TooltipArea(center: center)
            if let tip = center.tip {
                TooltipPlacement(control: tip.control) {
                    Text(tip.text)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: VoltaDesign.cornerRadius))
                        .overlay(RoundedRectangle(cornerRadius: VoltaDesign.cornerRadius)
                            .strokeBorder(palette.text.opacity(0.12)))
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                }
                .transition(.opacity)
            }
        }
        .animation(VoltaDesign.animation, value: center.tip)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The area tooltips are drawn in, measured from its top left as SwiftUI does.
private struct TooltipArea: NSViewRepresentable {
    let center: TooltipCenter

    private final class AreaView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let view = AreaView()
        center.area = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// Centers the tooltip under its control, or above it when there's no room
/// below, and keeps it away from the window's edges.
private struct TooltipPlacement: Layout {
    let control: CGRect
    private static let maxWidth: CGFloat = 260
    private static let gap: CGFloat = 6
    private static let edge: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widest = ProposedViewSize(width: min(Self.maxWidth, bounds.width - 2 * Self.edge), height: nil)
        for tip in subviews {
            let size = tip.sizeThatFits(widest)
            let x = max(Self.edge, min(control.midX - size.width / 2, bounds.width - Self.edge - size.width))
            let below = control.maxY + Self.gap
            let fitsBelow = below + size.height <= bounds.height - Self.edge
            let y = fitsBelow ? below : max(Self.edge, control.minY - Self.gap - size.height)
            tip.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
        }
    }
}
