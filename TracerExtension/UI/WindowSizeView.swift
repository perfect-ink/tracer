import AppKit
import SwiftUI
import VoltaNative

/// The sizes Tracer's window can open at.
enum WindowSize: String, CaseIterable {
    case small, medium, large, extraLarge

    /// The least the controls need without being cut off.
    static let minimum = NSSize(width: 860, height: 460)
    private static let key = "windowSize"

    var name: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra Large"
        }
    }

    var size: NSSize {
        switch self {
        case .small: NSSize(width: 900, height: 560)
        case .medium: NSSize(width: 1120, height: 680)
        case .large: NSSize(width: 1360, height: 780)
        case .extraLarge: NSSize(width: 1720, height: 1000)
        }
    }

    /// The size chosen last, in any project.
    static var saved: WindowSize {
        get { UserDefaults.standard.string(forKey: key).flatMap(WindowSize.init) ?? .small }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// The sizes that fit on a screen, with room for the host's title bar.
    @MainActor static func fitting(_ screen: NSScreen?) -> [WindowSize] {
        guard let room = screen?.visibleFrame.size else { return allCases }
        return allCases.filter { $0 == .small || ($0.size.width <= room.width && $0.size.height + 40 <= room.height) }
    }
}

/// Asks the host for another window size. A host may resize its window at
/// once, or keep it until the next time it opens. Tracer can't see which.
@MainActor
final class WindowSizer: ObservableObject {
    @Published private(set) var selected = WindowSize.saved
    /// A size was chosen since the window opened, which a host may only follow on reopening.
    @Published private(set) var hasChosen = false

    /// The host lets people resize the window itself, so Tracer needn't offer sizes.
    /// A host doesn't say so, but the window changes without Tracer asking.
    @Published private(set) var hostResizes = false
    /// The popover is open.
    @Published var isChoosing = false

    private weak var controller: NSViewController?
    private var shownSize: NSSize?
    /// Until when changes may be the host still following a request, or opening the window.
    private var settlesAt = Date.distantFuture

    init(controller: NSViewController) {
        self.controller = controller
    }

    func select(_ size: WindowSize) {
        selected = size
        WindowSize.saved = size
        hasChosen = true
        settlesAt = Date(timeIntervalSinceNow: 1)
        request(size.size)
    }

    /// Picks up a size chosen in another Tracer, and forgets the reminder to reopen.
    func windowWillOpen() {
        shownSize = nil
        settlesAt = Date(timeIntervalSinceNow: 1)
        hasChosen = false
        selected = WindowSize.saved
        // A host that resizes the window itself also remembers its size.
        if !hostResizes { request(selected.size) }
    }

    /// The host may size the view before showing it again, which isn't someone resizing it.
    func windowWillClose() {
        settlesAt = .distantFuture
    }

    /// In a plugin's own process the host only hears of a new size when the
    /// window holding the view there changes. In the host's process that
    /// window is the host's own, so it's left alone.
    private func request(_ size: NSSize) {
        controller?.preferredContentSize = size
        if Bundle.main.bundlePath.hasSuffix(".appex") {
            controller?.view.window?.setContentSize(size)
        }
    }

    /// Notices when the host changed the window by itself.
    func windowChanged(to size: NSSize) {
        defer { shownSize = size }
        guard !hostResizes, let shownSize, Date() > settlesAt,
              Self.differ(size, shownSize), Self.differ(size, selected.size) else { return }
        hostResizes = true
    }

    private static func differ(_ a: NSSize, _ b: NSSize) -> Bool {
        abs(a.width - b.width) > 2 || abs(a.height - b.height) > 2
    }
}

/// The toolbar's Window Size button, gone once the host resizes the window itself.
struct WindowSizeButton<Label: View>: View {
    @ObservedObject var sizer: WindowSizer
    @ViewBuilder let label: () -> Label

    var body: some View {
        if !sizer.hostResizes {
            Button { sizer.isChoosing = true } label: { label() }
                .buttonStyle(.voltaHover)
                .help("Window Size")
                .accessibilityLabel("Window Size")
                .anchorPreference(key: WindowSizeButtonBounds.self, value: .bounds) { $0 }
        }
    }
}

/// Where the toolbar's Window Size button is.
private struct WindowSizeButtonBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

extension View {
    /// Shows the Window Size popover under its button. It belongs to the whole
    /// toolbar, because a new size can swap the compact toolbar for the full
    /// one, which would close a popover that belongs to the button.
    func windowSizePopover(_ sizer: WindowSizer) -> some View {
        overlayPreferenceValue(WindowSizeButtonBounds.self) { bounds in
            GeometryReader { toolbar in
                WindowSizePopover(sizer: sizer, button: bounds.map { toolbar[$0] } ?? .zero)
            }
        }
    }
}

private struct WindowSizePopover: View {
    @ObservedObject var sizer: WindowSizer
    let button: CGRect

    var body: some View {
        Color.clear
            .frame(width: button.width, height: button.height)
            .popover(isPresented: $sizer.isChoosing, arrowEdge: .bottom) { WindowSizeView(sizer: sizer) }
            .offset(x: button.minX, y: button.minY)
            .allowsHitTesting(false)
    }
}

/// The Window Size popover: a few sizes side by side, or a menu of more.
private struct WindowSizeView: View {
    @ObservedObject var sizer: WindowSizer

    private var selection: Binding<WindowSize> {
        Binding(get: { sizer.selected }, set: { sizer.select($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Window Size").font(.headline)
            let sizes = WindowSize.fitting(NSScreen.main)
            if sizes.count <= 3 {
                VoltaSegmentedControl("Window Size", options: sizes.map { VoltaOption($0.name, value: $0) },
                                      selection: selection)
            } else {
                Menu(sizer.selected.name) {
                    ForEach(sizes, id: \.self) { size in
                        // A toggle in a menu gets a checkmark when it's on.
                        Toggle(size.name, isOn: Binding(get: { sizer.selected == size }, set: { _ in sizer.select(size) }))
                    }
                }
                .frame(width: 120, alignment: .leading)
            }
            if sizer.hasChosen {
                Text("If the window looks cut off, close it and open it again.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 260, alignment: .leading)
        .voltaControls()
    }
}
