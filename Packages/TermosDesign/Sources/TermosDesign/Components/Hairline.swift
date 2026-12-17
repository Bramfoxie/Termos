import SwiftUI

/// A separator one device pixel thick.
///
/// Layout rounds view edges to whole pixels, so a 0.5 pt line on a 1x display takes one pixel or
/// none, depending on its position.
public struct PrismHairline: View {
    var axis: Axis
    var color: PrismColorToken
    @Environment(\.displayScale) private var displayScale

    public init(_ axis: Axis = .horizontal, color: PrismColorToken = .hairline) {
        self.axis = axis
        self.color = color
    }

    public var body: some View {
        let thickness = 1 / max(displayScale, 1)
        Rectangle()
            .fill(color)
            .frame(width: axis == .vertical ? thickness : nil, height: axis == .horizontal ? thickness : nil)
    }
}
