import SwiftUI
import Testing
@testable import TermosDesign

@Suite("Hairline")
@MainActor
struct HairlineTests {
    /// Pixel rows of a list in its middle column that differ from the row fill.
    private func separatorRows(scale: CGFloat) throws -> [Int] {
        let list = PrismGroup {
            ForEach(0..<8, id: \.self) { _ in Color.white.frame(height: 46) }
        }
        .frame(width: 100)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: list)
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (4..<(image.height - 4)).filter { pixels[($0 * image.width + image.width / 2) * 4] < 250 }
    }

    @Test(arguments: [1, 2] as [CGFloat])
    func everyRowHasASeparatorOfOnePixel(scale: CGFloat) throws {
        let rows = try separatorRows(scale: scale)
        let pitch = Int(46 * scale) + 1
        #expect(rows == (1...7).map { $0 * pitch - 1 })
    }
}
