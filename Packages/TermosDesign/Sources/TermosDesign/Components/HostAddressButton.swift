import SwiftUI

public struct HostAddressButton: View {
    let address: String
    let copyLabel: String
    let copiedLabel: String
    let onCopy: () -> Void

    @State private var confirmation: UUID?
    @State private var isHovering = false
    @FocusState private var isFocused: Bool

    public init(address: String, copyLabel: String, copiedLabel: String, onCopy: @escaping () -> Void) {
        self.address = address
        self.copyLabel = copyLabel
        self.copiedLabel = copiedLabel
        self.onCopy = onCopy
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        Button {
            onCopy()
            confirmation = UUID()
            AccessibilityNotification.Announcement(copiedLabel).post()
        } label: {
            Text(verbatim: address)
                .font(PrismTextStyle.monoSmall.font)
                .underline(isHovering && confirmation == nil)
                .foregroundStyle(confirmation == nil ? PrismColorToken.inkSecondary : .statusOkText)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(confirmation == nil ? 1 : 0)
                .overlay(alignment: .leading) {
                    if confirmation != nil {
                        Text(verbatim: copiedLabel)
                            .font(PrismTextStyle.caption.font)
                            .foregroundStyle(PrismColorToken.statusOkText)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .focusEffectDisabled()
        .prismFocusRing(isFocused, in: shape)
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(verbatim: copyLabel))
        .help(Text(verbatim: copyLabel))
        .task(id: confirmation) {
            guard confirmation != nil else { return }
            do { try await Task.sleep(for: .seconds(1.25)) } catch { return }
            confirmation = nil
        }
    }
}
