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

/// Asks the host for another window size. A host may resize the window at
/// once, or only use the new size the next time it opens the window.
@MainActor
final class WindowSizer: ObservableObject {
    @Published private(set) var selected = WindowSize.saved
    /// The host kept the window as it was, so it has to be reopened.
    @Published private(set) var needsReopening = false

    private weak var controller: NSViewController?
    private var check: Task<Void, Never>?

    init(controller: NSViewController) {
        self.controller = controller
    }

    func select(_ size: WindowSize) {
        guard let controller else { return }
        selected = size
        WindowSize.saved = size
        needsReopening = false
        controller.preferredContentSize = size.size
        check?.cancel()
        check = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let shown = controller.view.bounds.size
            needsReopening = abs(shown.width - size.size.width) > 2 || abs(shown.height - size.size.height) > 2
        }
    }

    /// Picks up a size chosen in another Tracer, and forgets the reminder to reopen.
    func windowWillOpen() {
        needsReopening = false
        selected = WindowSize.saved
        controller?.preferredContentSize = selected.size
    }
}

/// The Window Size popover.
struct WindowSizeView: View {
    @ObservedObject var sizer: WindowSizer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Window Size").font(.headline)
            VoltaSegmentedControl("Window Size", options: WindowSize.fitting(NSScreen.main).map {
                VoltaOption($0.name, value: $0)
            }, selection: Binding(get: { sizer.selected }, set: { sizer.select($0) }))
            if sizer.needsReopening {
                Text("Close Tracer's window and open it again to see the new size.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .voltaControls()
    }
}
