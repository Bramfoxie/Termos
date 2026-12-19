import SwiftUI
import TermosDesign
import TermosSession

/// Progress of a connection, one row per hop.
struct ConnectingCard: View {
    let summary: HostSummary
    let progress: ConnectProgress
    let title: String
    let onCancel: () -> Void
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 0) {
            HostTile(symbol: summary.symbol, color: summary.color, size: 56)
                .statusRing(.connecting, tileSize: 56)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            if progress.hops.count > 1, let active = progress.activeHop {
                Text(verbatim: l(.sessionConnectingHopOf, String(active + 1), String(progress.hops.count)))
                    .font(PrismTextStyle.callout.font)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .padding(.top, 4)
            }
            if !progress.hops.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(progress.hops.enumerated()), id: \.offset) { index, hop in
                        hopRow(hop, index: index)
                        if index < progress.hops.count - 1 {
                            PrismHairline()
                        }
                    }
                }
                .padding(.horizontal, 12)
                .background {
                    let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                    shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                }
                .padding(.top, 14)
            }
            Button(action: onCancel) { Text(verbatim: l(.sessionCancel)) }
                .buttonStyle(.prism(.secondary, fullWidth: true))
                .keyboardShortcut(.cancelAction)
                .padding(.top, 18)
        }
        .padding(24)
        .frame(width: 400)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
    }

    private func hopRow(_ hop: RouteHop, index: Int) -> some View {
        let active = progress.activeHop ?? 0
        let status: ConnectionStatus = index < active ? .connected : (index == active ? .connecting : .idle)
        let current = progress.phase == .authenticating ? l(.sessionConnectingHopSigningIn) : l(.sessionConnectingHopActive)
        let text = index < active ? l(.sessionConnectingHopDone) : (index == active ? current : l(.sessionConnectingHopWaiting))
        let role = index == progress.hops.count - 1 ? l(.sessionConnectingHopTarget) : l(.sessionConnectingHopJump)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: hop.name)
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(PrismColorToken.inkPrimary)
                    .lineLimit(1)
                // The address wraps rather than being cut: it is what tells two jump hosts apart.
                Text(verbatim: role + "\u{00A0}\u{00B7} " + hop.address)
                    .font(PrismTextStyle.monoCaption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            StatusLabel(text, status: status, size: .small)
                .fixedSize()
        }
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}
