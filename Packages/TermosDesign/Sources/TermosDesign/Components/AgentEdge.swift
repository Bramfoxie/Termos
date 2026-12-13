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

    public init(cornerRadius: CGFloat = PrismRadius.window, lineWidth: CGFloat = 2.5) {
        self.cornerRadius = cornerRadius
        self.lineWidth = lineWidth
    }

    public var body: some View {
        Group {
            if reduceMotion {
                edge(angle: .degrees(210))
            } else {
                TimelineView(.animation(minimumInterval: 1 / 60)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    edge(angle: .degrees(t.truncatingRemainder(dividingBy: 9) * 40))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func edge(angle: Angle) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let gradient = AngularGradient(
            colors: PrismGradient.agentEdgeStops.map(\.color),
            center: .center,
            angle: angle
        )
        return ZStack {
            shape
                .strokeBorder(gradient, lineWidth: lineWidth * 5)
                .blur(radius: 14)
                .opacity(0.55)
                .clipShape(shape)
            shape.strokeBorder(gradient, lineWidth: lineWidth)
        }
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
