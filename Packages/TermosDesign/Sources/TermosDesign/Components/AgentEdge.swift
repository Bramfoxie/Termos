import SwiftUI

/// The multicolor edge drawn around content while an agent drives a session.
///
/// The edge never takes hits and is hidden from accessibility: the agent state must also be
/// shown as text, for example in a `GlassCapsule` above the terminal. Under Reduce Motion the
/// gradient stands still.
public struct AgentEdge: View {
    var cornerRadius: CGFloat
    var lineWidth: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotation: Double = 0

    public init(cornerRadius: CGFloat = PrismRadius.window, lineWidth: CGFloat = 2.5) {
        self.cornerRadius = cornerRadius
        self.lineWidth = lineWidth
    }

    public var body: some View {
        GeometryReader { proxy in
            edge(size: proxy.size)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            if reduceMotion {
                rotation = 210
            } else {
                rotation = 0
                withAnimation(.linear(duration: 9).repeatForever(autoreverses: false)) {
                    rotation = 360
                }
            }
        }
        .onChange(of: reduceMotion) { _, reduce in
            if reduce {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { rotation = 210 }
            } else {
                withAnimation(.linear(duration: 9).repeatForever(autoreverses: false)) {
                    rotation = rotation + 360
                }
            }
        }
    }

    private func edge(size: CGSize) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let diameter = (size.width * size.width + size.height * size.height).squareRoot() + 8
        let raster: CGFloat = 512
        let rotating = Rectangle()
            .fill(
                AngularGradient(
                    colors: PrismGradient.agentEdgeStops.map(\.color),
                    center: .center,
                    angle: .zero
                )
            )
            .frame(width: raster, height: raster)
            .drawingGroup(opaque: true)
            .scaleEffect(diameter / raster)
            .rotationEffect(.degrees(reduceMotion ? 210 : rotation))
        return ZStack {
            rotating
                .mask {
                    shape.strokeBorder(lineWidth: lineWidth * 2)
                        .frame(width: size.width, height: size.height)
                }
                .frame(width: size.width, height: size.height)
                .blur(radius: 5)
                .opacity(0.45)
                .clipShape(shape)
            rotating
                .mask {
                    shape.strokeBorder(lineWidth: lineWidth)
                        .frame(width: size.width, height: size.height)
                }
                .frame(width: size.width, height: size.height)
        }
        .frame(width: size.width, height: size.height)
    }
}

extension View {
    /// Overlays an `AgentEdge` while `isActive` is true.
    public func agentEdge(_ isActive: Bool, cornerRadius: CGFloat = PrismRadius.window) -> some View {
        overlay {
            if isActive {
                AgentEdge(cornerRadius: cornerRadius)
                    .transition(.opacity)
            }
        }
        .prismAnimation(value: isActive)
    }
}
