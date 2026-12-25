import SwiftUI

extension View {
    /*
     Fills the width it's given and says whether that's at least `width`.
     ViewThatFits would measure every layout at every size, several times over
     inside stacks, which made resizing the window choppy.
     */
    func switchesLayout(_ isWide: Binding<Bool>, atWidth width: CGFloat) -> some View {
        frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Bool.self) { $0.size.width >= width } action: { isWide.wrappedValue = $0 }
    }
}
