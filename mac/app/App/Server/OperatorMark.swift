import SwiftUI

/// The supplied product logo, shared with the app icon and mobile artwork.
struct OperatorMark: View {
    var height: CGFloat = 34
    var body: some View {
        Image("brand-operator-sidebar")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: height, height: height)
            .accessibilityLabel("Operator")
            .accessibilityHidden(true)
    }
}
