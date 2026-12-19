import SwiftUI

/// The request of an agent to run a command, with reject, allow for the session and allow once.
///
/// Escape rejects and Return allows once while the card is in the key window. With a
/// `deadline` the card counts down; `onExpire` runs once when it passes, and the caller decides
/// what expiry means.
public struct ApprovalCard: View {
    public struct Effect: Hashable, Sendable {
        public var systemImage: String
        public var text: String
        /// Warnings are drawn in the warning color, other effects in tertiary ink.
        public var isWarning: Bool

        public init(systemImage: String, text: String, isWarning: Bool) {
            self.systemImage = systemImage
            self.text = text
            self.isWarning = isWarning
        }
    }

    public struct Labels: Sendable {
        public var reject: String
        public var rejectHint: String?
        public var allowForSession: String
        public var allowOnce: String

        public init(reject: String, rejectHint: String? = nil, allowForSession: String, allowOnce: String) {
            self.reject = reject
            self.rejectHint = rejectHint
            self.allowForSession = allowForSession
            self.allowOnce = allowOnce
        }
    }

    var title: String
    var reason: String
    var command: String
    var effects: [Effect]
    var labels: Labels
    var deadline: Date?
    var duration: TimeInterval
    var countdownText: (Int) -> String
    var onReject: () -> Void
    var onAllowForSession: () -> Void
    var onAllowOnce: () -> Void
    var onExpire: (() -> Void)?

    /// - Parameters:
    ///   - duration: the full countdown length, used to draw the remaining fraction.
    ///   - countdownText: the localized remaining time for a number of whole seconds.
    public init(
        title: String,
        reason: String,
        command: String,
        effects: [Effect] = [],
        labels: Labels,
        deadline: Date? = nil,
        duration: TimeInterval = 60,
        countdownText: @escaping (Int) -> String = { "\($0) s" },
        onReject: @escaping () -> Void,
        onAllowForSession: @escaping () -> Void,
        onAllowOnce: @escaping () -> Void,
        onExpire: (() -> Void)? = nil
    ) {
        self.title = title
        self.reason = reason
        self.command = command
        self.effects = effects
        self.labels = labels
        self.deadline = deadline
        self.duration = duration
        self.countdownText = countdownText
        self.onReject = onReject
        self.onAllowForSession = onAllowForSession
        self.onAllowOnce = onAllowOnce
        self.onExpire = onExpire
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                BrandMark(size: 40, glyph: .system("sparkles"))
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: title)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(PrismColorToken.inkPrimary)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 12)
                        if let deadline {
                            ApprovalCountdown(deadline: deadline, duration: duration, text: countdownText, onExpire: onExpire)
                        }
                    }
                    Text(verbatim: reason)
                        .font(PrismTextStyle.callout.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .padding(.top, 2)
                    CommandBlock(command: command)
                        .padding(.top, 12)
                    if !effects.isEmpty {
                        HStack(spacing: 16) {
                            ForEach(effects, id: \.self) { effect in
                                Label {
                                    Text(verbatim: effect.text)
                                } icon: {
                                    Image(systemName: effect.systemImage)
                                }
                                .labelStyle(PrismButtonLabelStyle())
                                .font(.system(size: 12))
                                .foregroundStyle(effect.isWarning ? PrismColorToken.statusWarnText : PrismColorToken.inkTertiary)
                            }
                        }
                        .padding(.top, 10)
                    }
                }
            }
            HStack(spacing: 8) {
                Button(action: onReject) {
                    HStack(spacing: 6) {
                        Text(verbatim: labels.reject)
                        KeyHint("esc")
                    }
                }
                .buttonStyle(.prismDestructive)
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                if let hint = labels.rejectHint {
                    Text(verbatim: hint)
                        .font(.system(size: 12))
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .lineLimit(1)
                        .padding(.leading, 8)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 12)
                Button(action: onAllowForSession) { Text(verbatim: labels.allowForSession) }
                    .buttonStyle(.prismSecondary)
                    .fixedSize()
                Button(action: onAllowOnce) {
                    HStack(spacing: 6) {
                        Text(verbatim: labels.allowOnce)
                        KeyHint("\u{21A9}", onAccent: true)
                    }
                }
                .buttonStyle(.prismPrimary)
                .fixedSize()
                .keyboardShortcut(.defaultAction)
            }
            .padding(.leading, 54)
        }
        .padding(20)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous), level: .bright, shadow: .float)
        .accessibilityElement(children: .contain)
    }
}

/// A command in the terminal palette, as shown for approval.
public struct CommandBlock: View {
    var command: String
    var prompt: String

    public init(command: String, prompt: String = "#") {
        self.command = command
        self.prompt = prompt
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: prompt)
                .foregroundStyle(PrismColorToken.terminalGreen)
                .accessibilityHidden(true)
            Text(verbatim: command)
                .foregroundStyle(PrismColorToken.terminalForeground)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
            shape
                .fill(PrismColorToken.terminalBackground)
                .overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
        }
    }
}

struct ApprovalCountdown: View {
    var deadline: Date
    var duration: TimeInterval
    var text: (Int) -> String
    var onExpire: (() -> Void)?

    @State private var expired = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, deadline.timeIntervalSince(context.date))
            let fraction = duration > 0 ? remaining / duration : 0
            HStack(spacing: 6) {
                ZStack {
                    Circle().stroke(PrismColorToken.hairlineStrong, lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(remaining < 10 ? PrismColorToken.statusWarnText : PrismColorToken.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 12, height: 12)
                Text(verbatim: text(Int(remaining.rounded(.up))))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(remaining < 10 ? PrismColorToken.statusWarnText : PrismColorToken.inkTertiary)
            }
            .onChange(of: remaining <= 0) { _, isOver in
                if isOver && !expired {
                    expired = true
                    onExpire?()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The alert for an unknown or changed host key, with the fingerprint to compare.
extension String {
    /// A key fingerprint laid out for comparing by eye: the "SHA256:" style prefix on its own
    /// line, then the digest in groups of four on balanced lines of at most six groups. A last
    /// group of one character joins the group before it. Values with colons, such as MD5 hex
    /// pairs, are already grouped and come back unchanged.
    var groupedForReading: String {
        var prefix = ""
        var body = Substring(self)
        if let colon = firstIndex(of: ":"), distance(from: startIndex, to: colon) <= 8,
            self[..<colon].allSatisfy({ $0.isLetter || $0.isNumber })
        {
            prefix = String(self[...colon])
            body = self[index(after: colon)...]
        }
        guard !body.isEmpty, !body.contains(":"), !body.contains(" ") else { return self }
        var groups: [String] = []
        var rest = body
        while !rest.isEmpty {
            groups.append(String(rest.prefix(4)))
            rest = rest.dropFirst(4)
        }
        if groups.count > 1, groups[groups.count - 1].count == 1 {
            groups[groups.count - 2] += groups.removeLast()
        }
        let lineCount = (groups.count + 5) / 6
        let (base, extra) = groups.count.quotientAndRemainder(dividingBy: lineCount)
        var lines: [String] = prefix.isEmpty ? [] : [prefix]
        var start = 0
        for line in 0..<lineCount {
            let size = base + (line < extra ? 1 : 0)
            lines.append(groups[start..<start + size].joined(separator: " "))
            start += size
        }
        return lines.joined(separator: "\n")
    }
}

public struct HostKeyCard: View {
    public enum Variant: String, CaseIterable, Sendable {
        /// First connection: the key is not known yet.
        case unknown
        /// The host offers a different key than the trusted one.
        case changed
    }

    public struct Fingerprint: Hashable, Sendable {
        public var caption: String
        public var value: String

        public init(caption: String, value: String) {
            self.caption = caption
            self.value = value
        }
    }

    public struct Action {
        public enum Role: Sendable {
            case primary
            case secondary
            case destructive
        }

        var title: String
        var role: Role
        var handler: () -> Void

        public init(_ title: String, role: Role, handler: @escaping () -> Void) {
            self.title = title
            self.role = role
            self.handler = handler
        }
    }

    var variant: Variant
    var title: String
    var message: String
    var fingerprint: Fingerprint
    var trustedFingerprint: Fingerprint?
    var details: [String]
    var copyLabel: String?
    var onCopy: (() -> Void)?
    var actions: [Action]

    @Environment(\.prismAppearance) private var appearance

    /// - Parameters:
    ///   - fingerprint: the key the host offers now.
    ///   - trustedFingerprint: for `.changed`, the key trusted before; drawn struck through.
    ///   - details: short facts under the fingerprint, such as address and provider.
    ///   - actions: in order from top; the first `.primary` action is the default for Return.
    public init(
        variant: Variant,
        title: String,
        message: String,
        fingerprint: Fingerprint,
        trustedFingerprint: Fingerprint? = nil,
        details: [String] = [],
        copyLabel: String? = nil,
        onCopy: (() -> Void)? = nil,
        actions: [Action]
    ) {
        self.variant = variant
        self.title = title
        self.message = message
        self.fingerprint = fingerprint
        self.trustedFingerprint = trustedFingerprint
        self.details = details
        self.copyLabel = copyLabel
        self.onCopy = onCopy
        self.actions = actions
    }

    public var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                BrandMark(size: 64)
                badge
            }
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: message)
                .font(PrismTextStyle.callout.font)
                .lineSpacing(2)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            fingerprintBox
                .padding(.top, 14)
            VStack(spacing: 8) {
                ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                    actionButton(action, isDefault: index == actions.firstIndex { $0.role == .primary })
                }
            }
            .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 420)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }

    private var badge: some View {
        let isChanged = variant == .changed
        return Image(systemName: isChanged ? "exclamationmark.shield" : "touchid")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(isChanged ? PrismColorToken.onStatus : .onAccent)
            .frame(width: PrismControlSize.regular.height, height: PrismControlSize.regular.height)
            .background(Circle().fill(isChanged ? PrismColorToken.statusBadText : .accentFill))
            .overlay(Circle().strokeBorder(PrismColorToken.sheetFill, lineWidth: PrismStroke.outline))
            .accessibilityHidden(true)
    }

    private var fingerprintBox: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let trustedFingerprint {
                caption(trustedFingerprint.caption, token: .inkTertiary)
                Text(verbatim: trustedFingerprint.value.groupedForReading)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .strikethrough(true, color: PrismColorToken.statusBadText.color(in: appearance))
                    .padding(.top, 3)
                caption(fingerprint.caption, token: .statusBadText)
                    .padding(.top, 10)
                Text(verbatim: fingerprint.value.groupedForReading)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(PrismColorToken.statusBadText)
                    .padding(.top, 3)
            } else {
                caption(fingerprint.caption, token: .inkTertiary)
                Text(verbatim: fingerprint.value.groupedForReading)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .padding(.top, 4)
            }
            if !details.isEmpty || onCopy != nil {
                HStack(spacing: 8) {
                    Text(verbatim: details.joined(separator: "  \u{00B7}  "))
                        .font(.system(size: 12))
                        .foregroundStyle(PrismColorToken.inkSecondary)
                    Spacer(minLength: 4)
                    if let onCopy, let copyLabel {
                        PrismIconButton(systemImage: "doc.on.doc", accessibilityLabel: copyLabel, diameter: 24, action: onCopy)
                    }
                }
                .padding(.top, 10)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
            shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
        }
    }

    private func caption(_ text: String, token: PrismColorToken) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.4)
            .textCase(.uppercase)
            .foregroundStyle(token)
    }

    @ViewBuilder private func actionButton(_ action: Action, isDefault: Bool) -> some View {
        let button = Button(action: action.handler) { Text(verbatim: action.title) }
        switch action.role {
        case .primary:
            if isDefault {
                button.buttonStyle(.prism(.primary, fullWidth: true)).keyboardShortcut(.defaultAction)
            } else {
                button.buttonStyle(.prism(.primary, fullWidth: true))
            }
        case .secondary:
            button.buttonStyle(.prism(.secondary, fullWidth: true))
        case .destructive:
            button.buttonStyle(.prism(.destructive, fullWidth: true))
        }
    }
}
