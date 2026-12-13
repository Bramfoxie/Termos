import SwiftUI
import TermosDesign

/// The wallpaper and window of the mockup frames: 1600 by 1000 with a 1440 by 900 window.
/// It stands in for the desktop and the system window frame, which the app does not draw.
struct MockFrame<Content: View>: View {

    var windowFill: PrismColorToken
    var content: Content

    init(windowFill: PrismColorToken = .background, @ViewBuilder content: () -> Content) {
        self.windowFill = windowFill
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.window, style: .continuous)
        let rect = MockMetrics.windowRect
        ZStack(alignment: .topLeading) {
            Wallpaper()
            ZStack(alignment: .topLeading) {
                Rectangle().fill(windowFill)
                content
            }
            .frame(width: rect.width, height: rect.height, alignment: .topLeading)
            .clipShape(shape)
            .overlay(shape.strokeBorder(PrismColorToken.hairlineStrong, lineWidth: 0.5))
            .background(OuterWindowShadow(shape: shape))
            .offset(x: rect.minX, y: rect.minY)
        }
        .frame(width: MockMetrics.size.width, height: MockMetrics.size.height, alignment: .topLeading)
        .clipped()
    }
}

enum MockMetrics {
    static let size = CGSize(width: 1600, height: 1000)
    static let windowRect = CGRect(x: 80, y: 50, width: 1440, height: 900)
}

struct OuterWindowShadow<S: Shape>: View {
    var shape: S
    var body: some View {
        shape.fill(.black).prismShadow(.float)
    }
}

/// The desktop behind the mockup window.
struct Wallpaper: View {
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        let dark = appearance.isDark
        ZStack {
            LinearGradient(
                stops: dark
                    ? [.init(color: rgb(0x1C1022), location: 0), .init(color: rgb(0x120F2A), location: 0.6), .init(color: rgb(0x0A1C22), location: 1)]
                    : [.init(color: rgb(0xF7E9F1), location: 0), .init(color: rgb(0xE9EAFB), location: 0.6), .init(color: rgb(0xE3F4F4), location: 1)],
                startPoint: UnitPoint(x: 0.33, y: 0),
                endPoint: UnitPoint(x: 0.67, y: 1)
            )
            Canvas { context, size in
                let blobs: [(UInt32, CGFloat, CGFloat, CGFloat, CGFloat)] = dark
                    ? [(0x5A2340, 0.10, 0.0, 1100, 700), (0x2C2470, 1.0, 0.0, 1000, 800), (0x0F4A4E, 0.55, 1.15, 900, 700)]
                    : [(0xFFD9C9, 0.12, 0.0, 1200, 700), (0xD9D2FF, 0.95, 0.10, 1000, 800), (0xC8F1EC, 0.60, 1.10, 900, 700)]
                for blob in blobs {
                    let center = CGPoint(x: blob.1 * size.width, y: blob.2 * size.height)
                    var layer = context
                    layer.translateBy(x: center.x, y: center.y)
                    layer.scaleBy(x: 1, y: blob.4 / blob.3)
                    layer.fill(
                        Path(ellipseIn: CGRect(x: -blob.3, y: -blob.3, width: blob.3 * 2, height: blob.3 * 2)),
                        with: .radialGradient(
                            Gradient(stops: [.init(color: rgb(blob.0), location: 0), .init(color: rgb(blob.0).opacity(0), location: 0.6)]),
                            center: .zero, startRadius: 0, endRadius: blob.3
                        )
                    )
                }
            }
        }
    }

    private func rgb(_ hex: UInt32) -> Color { PrismRGBA(hex: hex).color }
}

/// Stand-in for the system traffic lights of the mock window.
struct TrafficLights: View {
    var body: some View {
        HStack(spacing: 8) {
            ForEach([0xFF5F57, 0xFEBC2E, 0x28C840] as [UInt32], id: \.self) { hex in
                Circle()
                    .fill(PrismRGBA(hex: hex).color)
                    .overlay(Circle().strokeBorder(.black.opacity(0.18), lineWidth: 0.5))
                    .frame(width: 12, height: 12)
            }
        }
        .accessibilityHidden(true)
    }
}
