import SwiftUI

public enum ConnectionStatus: String, CaseIterable, Sendable, Codable {
    case idle
    case connecting
    case connected
    case failed

    public var textToken: PrismColorToken {
        switch self {
        case .idle: .statusIdle
        case .connecting: .statusWarnText
        case .connected: .statusOkText
        case .failed: .statusBadText
        }
    }

    public var ringToken: PrismColorToken? {
        switch self {
        case .idle: nil
        case .connecting: .statusWarnRing
        case .connected: .statusOkRing
        case .failed: .statusBadRing
        }
    }
}

/// The ring drawn around a host tile of side `tileSize`. Idle draws nothing. Connecting is a
/// dashed ring that turns slowly unless Reduce Motion is on. Failed adds an exclamation badge.
///
/// The ring lies outside the tile frame and does not take layout space. A ring is never the
/// only sign of a status: put a `StatusLabel` next to it.
public struct StatusRing: View {
    var status: ConnectionStatus
    var tileSize: CGFloat
    var showsFailureBadge: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.prismAppearance) private var appearance

    public init(status: ConnectionStatus, tileSize: CGFloat, showsFailureBadge: Bool = true) {
        self.status = status
        self.tileSize = tileSize
        self.showsFailureBadge = showsFailureBadge
    }

    private var inset: CGFloat { tileSize >= 64 ? 6 : 4 }
    private var lineWidth: CGFloat { tileSize >= 64 ? 3 : 2 }

    public var body: some View {
        ZStack {
            if let ring = status.ringToken {
                let shape = RoundedRectangle(cornerRadius: PrismRadius.tile(tileSize) + inset, style: .continuous)
                if status == .connecting {
                    if reduceMotion {
                        dashed(shape, ring: ring, phase: 0)
                    } else {
                        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                            let t = context.date.timeIntervalSinceReferenceDate
                            dashed(shape, ring: ring, phase: CGFloat(t.truncatingRemainder(dividingBy: 2)) * -6)
                        }
                    }
                } else {
                    shape.strokeBorder(ring, lineWidth: lineWidth)
                }
            }
            if status == .failed && showsFailureBadge {
                FailureBadge(diameter: tileSize >= 64 ? 26 : 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .offset(x: inset * 0.75, y: inset * 0.75)
            }
        }
        .frame(width: tileSize + inset * 2, height: tileSize + inset * 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func dashed(_ shape: RoundedRectangle, ring: PrismColorToken, phase: CGFloat) -> some View {
        shape.strokeBorder(
            ring,
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, dash: [lineWidth * 2.2, lineWidth * 1.8], dashPhase: phase)
        )
    }
}

struct FailureBadge: View {
    var diameter: CGFloat

    var body: some View {
        Text(verbatim: "!")
            .font(.system(size: diameter * 0.6, weight: .heavy))
            .foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(PrismColorToken.statusBadRing))
            .background(Circle().inset(by: -2).fill(PrismColorToken.background))
    }
}

extension View {
    /// Overlays a `StatusRing` on a host tile of side `tileSize`.
    public func statusRing(_ status: ConnectionStatus, tileSize: CGFloat, showsFailureBadge: Bool = true) -> some View {
        overlay {
            StatusRing(status: status, tileSize: tileSize, showsFailureBadge: showsFailureBadge)
        }
    }
}

/// A status glyph followed by a word, in the status color. The glyph shape differs per
/// status, so the label reads without color.
public struct StatusLabel: View {
    public enum Size: Sendable {
        case regular
        case small
    }

    var text: String
    var status: ConnectionStatus
    var size: Size

    public init(_ text: String, status: ConnectionStatus, size: Size = .regular) {
        self.text = text
        self.status = status
        self.size = size
    }

    public var body: some View {
        HStack(spacing: 6) {
            StatusGlyph(status: status)
            Text(verbatim: text)
                .font(.system(size: size == .regular ? 12 : 11.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(status.textToken)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: text))
    }
}

/// The 8 point glyph of a status: ring with a dot, dotted ring, diamond or hollow ring.
public struct StatusGlyph: View {
    var status: ConnectionStatus
    var diameter: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(status: ConnectionStatus, diameter: CGFloat = 8) {
        self.status = status
        self.diameter = diameter
    }

    public var body: some View {
        Group {
            switch status {
            case .connected:
                ZStack {
                    Circle().inset(by: diameter * 0.125).stroke(.foreground, lineWidth: diameter * 0.25)
                    Circle().frame(width: diameter * 0.25, height: diameter * 0.25)
                }
            case .connecting:
                if reduceMotion {
                    dotted(rotation: .zero)
                } else {
                    TimelineView(.animation(minimumInterval: 1 / 20)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        dotted(rotation: .degrees(t.truncatingRemainder(dividingBy: 3) * 120))
                    }
                }
            case .failed:
                RoundedRectangle(cornerRadius: diameter * 0.2)
                    .frame(width: diameter * 0.78, height: diameter * 0.78)
                    .rotationEffect(.degrees(45))
            case .idle:
                Circle().inset(by: diameter * 0.125).stroke(.foreground, lineWidth: diameter * 0.25)
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }

    private func dotted(rotation: Angle) -> some View {
        Circle()
            .inset(by: diameter * 0.125)
            .stroke(.foreground, style: StrokeStyle(lineWidth: diameter * 0.25, lineCap: .round, dash: [0.1, diameter * 0.45]))
            .rotationEffect(rotation)
    }
}
