import SwiftUI

/// Annotator's supplied logo in the current foreground style.
struct AnnotatorMark: View {
    var size: CGFloat = 16

    var body: some View {
        Image("brand-annotator-sidebar")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel("Annotator")
    }
}

/// Annotator's app icon artwork for app-icon tiles: a black mark on a white square in both
/// appearances. The mark is 67.2% of the square, as in the shipped app icon.
struct AnnotatorAppIconArtwork: View {
    var size: CGFloat

    var body: some View {
        ZStack {
            Color.white
            AnnotatorMark(size: size * 0.672)
                .foregroundStyle(.black)
        }
        .frame(width: size, height: size)
    }
}
