import SwiftUI

/// An inline message about the current surface.
public struct Banner: View {
    public enum Kind: String, CaseIterable, Sendable {
        case info
        case warning
        case error

        var systemImage: String {
            switch self {
            case .info: "info.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .error: "xmark.octagon.fill"
            }
        }

        var glyphToken: PrismColorToken {
            switch self {
            case .info: .accent
            case .warning: .statusWarnText
            case .error: .statusBadText
            }
        }

        var tintToken: PrismColorToken {
            switch self {
            case .info: .accent
            case .warning: .statusWarnRing
            case .error: .statusBadRing
            }
        }
    }

    var kind: Kind
    var title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?
    var dismissLabel: String?
    var onDismiss: (() -> Void)?

    @Environment(\.prismAppearance) private var appearance

    public init(
        _ kind: Kind,
        title: String,
        message: String? = nil,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil,
        dismissLabel: String? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.kind = kind
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
        self.dismissLabel = dismissLabel
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
        let tint = kind.tintToken.rgba(in: appearance)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: kind.systemImage)
                .font(.system(size: 15))
                .foregroundStyle(kind.glyphToken)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                if let message {
                    Text(verbatim: message)
                        .font(PrismTextStyle.callout.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(action: action) { Text(verbatim: actionTitle) }
                    .buttonStyle(.prism(.secondary, size: .small))
            }
            if let onDismiss, let dismissLabel {
                PrismIconButton(systemImage: "xmark", accessibilityLabel: dismissLabel, style: .toolbar, diameter: 24, action: onDismiss)
            }
        }
        .padding(12)
        .background {
            shape
                .fill(PrismColorToken.surface)
                .overlay(shape.fill(tint.withAlpha(appearance.isDark ? 0.09 : 0.06).color))
                .overlay(shape.strokeBorder(PrismColorToken.surfaceOutline, lineWidth: PrismStroke.outline))
        }
        .accessibilityElement(children: .combine)
    }
}

/// The centered welcome or empty state: a mark, a title, a message and actions.
public struct EmptyState<Actions: View>: View {
    var title: String
    var message: String
    var markSize: CGFloat
    var mark: BrandMark.Glyph
    var actions: Actions

    public init(title: String, message: String, mark: BrandMark.Glyph = .prompt, markSize: CGFloat = 104, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.message = message
        self.mark = mark
        self.markSize = markSize
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: 0) {
            BrandMark(size: markSize, glyph: mark)
            Text(verbatim: title)
                .prismText(.title)
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .padding(.top, 36)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: message)
                .font(.system(size: 15))
                .lineSpacing(4)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 470)
                .padding(.top, 14)
            HStack(spacing: 10) { actions }
                .padding(.top, 32)
        }
    }
}

extension EmptyState where Actions == EmptyView {
    public init(title: String, message: String, mark: BrandMark.Glyph = .prompt, markSize: CGFloat = 104) {
        self.init(title: title, message: message, mark: mark, markSize: markSize) { EmptyView() }
    }
}

/// A 5 point progress capsule. A `nil` value is indeterminate and sweeps unless Reduce
/// Motion is on.
public struct PrismProgressBar: View {
    var value: Double?
    var tint: HostColor?
    var isPaused: Bool
    var accessibilityLabel: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(value: Double?, tint: HostColor? = nil, isPaused: Bool = false, accessibilityLabel: String) {
        self.value = value.map { min(max($0, 0), 1) }
        self.tint = tint
        self.isPaused = isPaused
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(PrismColorToken.hairlineStrong)
                if let value {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(5, proxy.size.width * value))
                        .opacity(isPaused ? 0.5 : 1)
                } else if reduceMotion || isPaused {
                    Capsule().fill(fill).frame(width: proxy.size.width * 0.3).opacity(0.6)
                } else {
                    TimelineView(.animation(minimumInterval: 1 / 60)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        Capsule()
                            .fill(fill)
                            .frame(width: proxy.size.width * 0.3)
                            .offset(x: (proxy.size.width * 1.3) * t - proxy.size.width * 0.3)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 5)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .accessibilityValue(value.map { Text($0, format: .percent.precision(.fractionLength(0))) } ?? Text(verbatim: ""))
    }

    private var fill: AnyShapeStyle {
        if let tint { AnyShapeStyle(tint.color) } else { AnyShapeStyle(PrismColorToken.accent) }
    }
}

/// One file transfer: direction tile, name, progress and one action.
public struct TransferRow: View {
    public enum Direction: Sendable {
        case upload
        case download
    }

    public enum Style: Sendable {
        /// Direction tile, title line with an action, for the transfers popover.
        case standard
        /// File symbol and a percentage or note on the title line, for side panels.
        case compact
    }

    public enum State: Equatable, Sendable {
        case running
        case paused
        case failed(String)
        case finished
    }

    public struct Action {
        var title: String?
        var systemImage: String
        var accessibilityLabel: String
        var handler: () -> Void

        /// With a title the action is a small capsule button, without one an icon button.
        public init(title: String? = nil, systemImage: String, accessibilityLabel: String, handler: @escaping () -> Void) {
            self.title = title
            self.systemImage = systemImage
            self.accessibilityLabel = accessibilityLabel
            self.handler = handler
        }
    }

    var fileName: String
    var direction: Direction
    var color: HostColor
    var progress: Double?
    var state: State
    var detail: String
    var trailingNote: String?
    var action: Action?
    var style: Style
    var fileSystemImage: String

    public init(
        fileName: String,
        direction: Direction,
        color: HostColor,
        progress: Double?,
        state: State,
        detail: String,
        trailingNote: String? = nil,
        action: Action? = nil,
        style: Style = .standard,
        fileSystemImage: String = "doc"
    ) {
        self.fileName = fileName
        self.direction = direction
        self.color = color
        self.progress = progress
        self.state = state
        self.detail = detail
        self.trailingNote = trailingNote
        self.action = action
        self.style = style
        self.fileSystemImage = fileSystemImage
    }

    public var body: some View {
        switch style {
        case .standard: standardBody
        case .compact: compactBody
        }
    }

    private var compactBody: some View {
        HStack(spacing: 10) {
            Image(systemName: fileSystemImage)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(PrismColorToken.inkTertiary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: fileName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    if let trailingNote {
                        Text(verbatim: trailingNote)
                            .font(PrismTextStyle.monoCaption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                    }
                }
                if case .failed(let message) = state {
                    StatusLabel(message, status: .failed, size: .small).padding(.top, 4)
                } else {
                    PrismProgressBar(value: progress, tint: color, isPaused: state == .paused, accessibilityLabel: fileName)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                    Text(verbatim: detail)
                        .font(PrismTextStyle.monoCaption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var standardBody: some View {
        HStack(alignment: .top, spacing: 12) {
            HostTile(symbol: tileSymbol, color: state == .finished ? .green : color, size: 32)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center) {
                    Text(verbatim: fileName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PrismColorToken.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    actionView
                        .fixedSize()
                }
                .frame(minHeight: 22)
                if case .failed(let message) = state {
                    HStack {
                        StatusLabel(message, status: .failed)
                        Spacer()
                        if let trailingNote { note(trailingNote) }
                    }
                    .padding(.top, 4)
                } else {
                    if state != .finished {
                        PrismProgressBar(value: progress, tint: color, isPaused: state == .paused, accessibilityLabel: fileName)
                            .padding(.top, 6)
                            .padding(.bottom, 6)
                    }
                    HStack(alignment: .firstTextBaseline) {
                        // Speed and time left come last; they wrap to a new line instead of
                        // being cut off in a narrow popover.
                        Text(verbatim: detail)
                            .font(PrismTextStyle.monoCaption.font)
                            .foregroundStyle(PrismColorToken.inkTertiary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        if let trailingNote { note(trailingNote) }
                    }
                    .padding(.top, state == .finished ? 4 : 0)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }

    private var tileSymbol: HostSymbol {
        switch (state, direction) {
        case (.finished, _): .system("checkmark")
        case (_, .upload): .system("arrow.up")
        case (_, .download): .system("arrow.down")
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12))
            .foregroundStyle(PrismColorToken.inkTertiary)
    }

    @ViewBuilder private var actionView: some View {
        if let action {
            if let title = action.title {
                Button(action: action.handler) {
                    Label { Text(verbatim: title) } icon: { Image(systemName: action.systemImage) }
                }
                .buttonStyle(.prism(.secondary, size: .small))
                .accessibilityLabel(Text(verbatim: action.accessibilityLabel))
            } else {
                PrismIconButton(systemImage: action.systemImage, accessibilityLabel: action.accessibilityLabel, style: .toolbar, diameter: 22, action: action.handler)
            }
        }
    }
}
