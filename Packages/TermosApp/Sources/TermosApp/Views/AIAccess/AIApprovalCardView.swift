import SwiftUI
import TermosAI
import TermosDesign

/// An agent request waiting for the user: the exact operation, the host in its color, and
/// the decisions the request allows.
///
/// The buttons resolve this card's id only. There is no Return shortcut: a card can appear
/// while the user types in a terminal, and a keystroke must never approve it.
struct AIApprovalCardView: View {
    let card: AIPendingApproval
    let center: AIApprovalCenter
    var compact = false
    @Environment(\.localizer) private var l
    @Environment(\.appEnvironment) private var environment

    var body: some View {
        let text = AIPresentation.describe(card, localizer: l)
        let summary = environment.map { AIPresentation.summary(hostID: card.hostID, label: card.hostLabel, library: $0.library) }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                ZStack(alignment: .bottomTrailing) {
                    BrandMark(size: compact ? 34 : 40, glyph: .system("sparkles"))
                    if let summary {
                        HostTile(symbol: summary.symbol, color: summary.color, size: 20)
                            .offset(x: 6, y: 6)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: text.title)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(PrismColorToken.inkPrimary)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 12)
                        Countdown(deadline: card.expiresAt, duration: card.expiresAt.timeIntervalSince(card.presentedAt))
                    }
                    Text(verbatim: text.reason)
                        .font(PrismTextStyle.callout.font)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .padding(.top, 2)
                    CommandBlock(command: text.body, prompt: text.prompt)
                        .overlay(alignment: .leading) {
                            if let summary {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(summary.color.color)
                                    .frame(width: 3)
                                    .padding(.vertical, 6)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.top, 12)
                        .accessibilityLabel(Text(verbatim: text.body))
                    HStack(spacing: 16) {
                        if let summary {
                            HStack(spacing: 6) {
                                Circle().fill(summary.color.color).frame(width: 8, height: 8)
                                Text(verbatim: summary.name).fontWeight(.semibold)
                            }
                            .foregroundStyle(PrismColorToken.inkSecondary)
                        }
                        ForEach(text.effects, id: \.self) { effect in
                            HStack(spacing: 6) {
                                Image(systemName: effect.systemImage).font(.system(size: 12, weight: .semibold))
                                Text(verbatim: effect.text)
                            }
                            .foregroundStyle(effect.isWarning ? PrismColorToken.statusWarnText : PrismColorToken.inkTertiary)
                        }
                    }
                    .font(.system(size: 12))
                    .padding(.top, 10)
                }
            }
            HStack(spacing: 8) {
                Button { center.decide(card.id, .reject) } label: { Text(verbatim: l(.agentReject)) }
                    .buttonStyle(.prismDestructive)
                    .fixedSize()
                Spacer(minLength: 12)
                if card.offersSessionDecision {
                    Button { center.decide(card.id, .allowSession) } label: { Text(verbatim: l(.agentAllowSession)) }
                        .buttonStyle(.prismSecondary)
                        .fixedSize()
                        .help(Text(verbatim: l(.agentAllowSessionHelp)))
                }
                Button { center.decide(card.id, .allowOnce) } label: { Text(verbatim: l(.agentAllowOnce)) }
                    .buttonStyle(.prismPrimary)
                    .fixedSize()
            }
            .padding(.leading, compact ? 0 : 54)
        }
        .padding(compact ? 16 : 20)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous), level: .bright, shadow: .float)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: text.title))
    }
}

/// Seconds left before the card is rejected by itself.
private struct Countdown: View {
    var deadline: Date
    var duration: TimeInterval
    @Environment(\.localizer) private var l

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, deadline.timeIntervalSince(context.date))
            let fraction = duration > 0 ? remaining / duration : 0
            let urgent = remaining < 15
            HStack(spacing: 6) {
                ZStack {
                    Circle().stroke(PrismColorToken.hairlineStrong, lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(urgent ? PrismColorToken.statusWarnRing : PrismColorToken.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 12, height: 12)
                Text(verbatim: l(.agentCountdown, Int(remaining.rounded(.up))))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(urgent ? PrismColorToken.statusWarnText : PrismColorToken.inkTertiary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
