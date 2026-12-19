import SwiftUI
import TermosDesign

/// Searches the scrollback of the terminal.
struct FindBar: View {
    @Bindable var handle: SessionHandle
    @FocusState private var focused: Bool
    @State private var summary: (index: Int, total: Int) = (0, 0)
    @Environment(\.localizer) private var l

    var body: some View {
        HStack(spacing: 8) {
            PrismSearchField(text: $handle.findText, prompt: l(.findPlaceholder), clearLabel: l(.commonClear), focus: $focused)
                .frame(width: 240)
                .onSubmit { step(forward: true) }
            Text(verbatim: countText)
                .font(PrismTextStyle.monoCaption.font)
                .foregroundStyle(PrismColorToken.inkTertiary)
                .frame(minWidth: 64)
            PrismIconButton(systemImage: "chevron.up", accessibilityLabel: l(.findPrevious), diameter: 26) { step(forward: false) }
            PrismIconButton(systemImage: "chevron.down", accessibilityLabel: l(.findNext), diameter: 26) { step(forward: true) }
            Button { close() } label: { Text(verbatim: l(.commonDone)) }
                .buttonStyle(.prism(.secondary, size: .small))
                .keyboardShortcut(.cancelAction)
        }
        .padding(8)
        .prismGlass(in: Capsule(), level: .strong, shadow: .float)
        // The field joins the window after this view appears, and focus set before that
        // is lost; the next turn of the main queue finds it in place.
        .onChange(of: handle.findRequest, initial: true) {
            DispatchQueue.main.async { focused = true }
        }
        // Reopening recreates this view while the query stays on the handle:
        // run it again instead of reporting no matches for a query never run.
        .onAppear {
            if !handle.findText.isEmpty { step(forward: true) }
        }
        .onChange(of: handle.findText) { _, _ in step(forward: true) }
    }

    private var countText: String {
        if handle.findText.isEmpty { return "" }
        if summary.total == 0 { return l(.findNone) }
        return l(.findCount, summary.index, summary.total)
    }

    private func step(forward: Bool) {
        let term = handle.findText
        guard !term.isEmpty else {
            handle.terminal.clearSearch()
            summary = (0, 0)
            return
        }
        _ = forward ? handle.terminal.findNext(term) : handle.terminal.findPrevious(term)
        summary = handle.terminal.searchMatchSummary(term)
    }

    private func close() {
        handle.terminal.clearSearch()
        handle.isFinding = false
    }
}
