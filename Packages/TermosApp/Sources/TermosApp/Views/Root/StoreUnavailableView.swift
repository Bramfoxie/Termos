import AppKit
import SwiftUI
import TermosDesign

/// Shown instead of the library while the store file is not open, so an empty in-memory store
/// never looks like lost hosts.
struct StoreUnavailableView: View {
    @State private var model: StoreUnavailableModel
    @Environment(\.localizer) private var l

    init(model: StoreUnavailableModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        let inUse = if case .inUse = model.status { true } else { false }
        VStack(spacing: 0) {
            EmptyState(
                title: l(inUse ? .storageInUseTitle : .storageOpenFailedTitle),
                message: l(inUse ? .storageInUseMessage : .storageOpenFailedMessage),
                mark: .system(inUse ? "lock.fill" : "exclamationmark.triangle.fill"),
                markSize: 96
            ) {
                Button { model.tryAgain() } label: { Text(verbatim: l(.commonTryAgain)) }
                    .buttonStyle(.prismPrimary)
                if let folder = model.dataFolder {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([folder]) } label: {
                        Text(verbatim: l(.storageShowDataFolder))
                    }
                    .buttonStyle(.prismSecondary)
                }
                Button { NSApp.terminate(nil) } label: { Text(verbatim: l(.storageQuit)) }
                    .buttonStyle(.prismSecondary)
            }
            if model.stillInUse {
                Banner(.warning, title: l(.storageStillInUse))
                    .frame(maxWidth: 470)
                    .padding(.top, 24)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowBackdrop(colors: [.amber, .coral], intensity: 0.6))
    }
}
