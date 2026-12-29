import AppKit
import SwiftUI

struct VeyraIcon: View {
    let size: CGFloat
    private static let mark: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = (NSImage(named: "VeyraMark")?.copy() as? NSImage) ?? NSImage(size: size)
        image.size = size
        image.isTemplate = false
        return image
    }()

    var body: some View {
        Image(nsImage: Self.mark)
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Typography rendered from the supplied SVG, tinted for the current appearance.
struct VeyraWordmark: View {
    var width: CGFloat = 72
    private static let image: NSImage = {
        let image = (NSImage(named: "VeyraWordmark")?.copy() as? NSImage)
            ?? NSImage(size: NSSize(width: 72, height: 29))
        image.size = NSSize(width: 72, height: 29)
        image.isTemplate = true
        return image
    }()

    var body: some View {
        Image(nsImage: Self.image)
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: width, height: width * 29 / 72)
            .accessibilityLabel("Veyra")
    }
}
