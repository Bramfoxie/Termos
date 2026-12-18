import SwiftUI
import TermosDesign

struct InputsPage: View {
    @State private var color: HostColor = .coral
    @State private var symbol: HostSymbol = .bolt
    @State private var on = true
    @State private var off = false

    var body: some View {
        CatalogPage(title: "Inputs") {
            CatalogSection(title: "Text field", note: "Label on the left, error under the field.") {
                StatesRow(title: "with value", states: [.normal, .hover, .focused, .disabled], spacing: 18) { _ in
                    PrismTextField("Address", text: .constant("10.0.4.12"), monospaced: true, labelWidth: 64).frame(width: 250)
                }
                StatesRow(title: "secure", states: [.normal, .hover, .focused, .disabled], spacing: 18) { _ in
                    PrismTextField("Password", text: .constant("correct horse"), labelWidth: 64, isSecure: true).frame(width: 250)
                }
                HStack(alignment: .top, spacing: 18) {
                    PrismTextField("Name", text: .constant(""), prompt: "api-eu-1", labelWidth: 64).frame(width: 250)
                    PrismTextField("Port", text: .constant("70000"), error: "Port must be between 1 and 65535", monospaced: true, labelWidth: 64).frame(width: 250)
                    PrismTextField(nil, text: .constant("deploy"), labelWidth: nil).frame(width: 180)
                    PrismMenuField(accessibilityLabel: "Jump host") {
                        Button {} label: { Text(verbatim: "None") }
                    } label: {
                        Text(verbatim: "bastion.example.com").prismText(.body)
                    }
                    .frame(width: 230)
                }
            }
            CatalogSection(title: "Multiline input") {
                PrismTextArea(text: .constant(""), prompt: "Paste a private key", accessibilityLabel: "Private key", monospaced: true)
                    .frame(width: 440)
            }
            CatalogSection(title: "Search and quick connect") {
                StatesRow(title: "search", states: [.normal, .hover, .focused, .disabled], spacing: 18) { state in
                    PrismSearchField(text: .constant(state == .normal ? "" : "prod"), prompt: "Search hosts", clearLabel: "Clear").frame(width: 250)
                }
                StatesRow(title: "quick connect", states: [.normal, .hover, .focused], spacing: 18) { state in
                    QuickConnectField(text: .constant(state == .focused ? "deploy@10.0.4.12" : ""), prompt: Text(verbatim: "Connect to a host or user@address"), accessibilityLabel: "Quick connect", onSubmit: {})
                        .frame(width: 340)
                }
            }
            CatalogSection(title: "Secret field", note: "The saved password or key can be viewed and copied.") {
                HStack(alignment: .top, spacing: 18) {
                    SecretField("Password", value: .constant("hunter2-correct-horse"), isRevealed: false, labels: Sample.secretLabels, onToggleReveal: {}, onCopy: {})
                    SecretField("Password", value: .constant("hunter2-correct-horse"), isRevealed: true, labels: Sample.secretLabels, onToggleReveal: {}, onCopy: {})
                    SecretField("Private key", systemImage: "key", value: .constant(""), isRevealed: false, concealedText: "ed25519 \u{00B7} SHA256:p2Qx\u{2026}7fA", footnote: "Stored in Keychain", labels: Sample.secretLabels, onToggleReveal: {}, onCopy: {})
                }
                .frame(maxWidth: .infinity)
            }
            HStack(alignment: .top, spacing: 40) {
                CatalogSection(title: "Color swatches") {
                    StatesRow(title: "", states: [.normal, .focused, .disabled], spacing: 26) { _ in
                        ColorSwatchPicker(selection: $color, colors: Array(HostColor.allCases.prefix(5)), colorName: Sample.colorName)
                    }
                    ColorSwatchPicker(selection: $color, colorName: Sample.colorName)
                }
                CatalogSection(title: "Symbol grid") {
                    StatesRow(title: "", states: [.normal, .focused, .disabled], spacing: 20) { _ in
                        SymbolPickerGrid(selection: $symbol, symbols: Array(HostSymbol.pickerSet.prefix(6)), tint: color, columns: 3, symbolName: Sample.symbolName)
                            .frame(width: 130)
                    }
                }
            }
            HStack(alignment: .top, spacing: 40) {
                CatalogSection(title: "Toggle rows") {
                    PrismGroup {
                        ToggleRow("Keep alive", subtitle: "Send a packet every 30 s", systemImage: "heart", isOn: $on)
                        ToggleRow("Agent forwarding", systemImage: "person.badge.key", isOn: $off)
                        ToggleRow("Compression", isOn: $on).prismForcedInteraction(.focused)
                        ToggleRow("X11 forwarding", subtitle: "Disabled, off", isOn: .constant(false)).disabled(true)
                        ToggleRow("Terminal alerts", subtitle: "Disabled, on", isOn: .constant(true)).disabled(true)
                    }
                    .frame(width: 520)
                }
                CatalogSection(title: "Key value rows") {
                    PrismGroup {
                        KeyValueRow("Host", value: "10.0.4.12", monospaced: true)
                        KeyValueRow("User", value: "deploy")
                        KeyValueRow("Key", value: "ed25519") {
                            Button {} label: { Text(verbatim: "Show") }.buttonStyle(.prismLink)
                        }
                        FormRow("Theme") {
                            PrismSegmentedControl(selection: .constant(1), segments: [PrismSegment(0, title: "Day"), PrismSegment(1, title: "Night")])
                        }
                    }
                    .frame(width: 520)
                }
            }
        }
    }
}

struct FeedbackPage: View {
    var body: some View {
        CatalogPage(title: "Feedback") {
            CatalogSection(title: "Empty state") {
                GlassCard(padding: PrismSpacing.s32) {
                    PrismEmptyState(systemImage: "arrow.left.arrow.right", title: "No forwards", message: "Create a forward to reach a service through SSH.") {
                        Button("New forward") {}.buttonStyle(.prism(.primary))
                    }
                }
                .frame(width: 760)
            }
            CatalogSection(title: "Service rows") {
                VStack(spacing: PrismSpacing.s8) {
                    ServiceRowCard(symbol: .system("arrow.right"), tint: .teal, title: "Staging database", subtitle: "Local · localhost:5432") {
                        EmptyView()
                    } actions: {
                        StatusLabel("Listening", status: .connected, size: .small)
                        Toggle("Enable forward", isOn: .constant(true))
                            .labelsHidden()
                            .toggleStyle(PrismSwitchToggleStyle())
                    }
                    ServiceRowCard(symbol: .globe, tint: .indigo, title: "Staging network", subtitle: "10.10.0.0/16", isSelected: true) {
                        EmptyView()
                    } actions: {
                        StatusLabel("Off", status: .idle, size: .small)
                        Toggle("Enable route", isOn: .constant(false))
                            .labelsHidden()
                            .toggleStyle(PrismSwitchToggleStyle())
                    }
                }
                .frame(width: 760)
            }
            CatalogSection(title: "Banners") {
                VStack(spacing: 12) {
                    Banner(.info, title: "Update available", message: "Termos 1.1 adds jump host chains.", actionTitle: "Restart", action: {}, dismissLabel: "Dismiss", onDismiss: {})
                    Banner(.warning, title: "Connection is slow", message: "Round trip 840 ms. Typing may lag.")
                    Banner(.error, title: "Authentication failed", message: "The server rejected the key ed25519 for deploy.", actionTitle: "Edit host", action: {})
                    Banner(.info, title: "Focused banner action", actionTitle: "Open", action: {}).prismForcedInteraction(.focused)
                }
                .frame(width: 760)
            }
            CatalogSection(title: "Progress") {
                VStack(alignment: .leading, spacing: 16) {
                    PrismProgressBar(value: 0.62, accessibilityLabel: "Upload")
                    PrismProgressBar(value: 0.35, tint: .teal, accessibilityLabel: "Download")
                    PrismProgressBar(value: 0.48, tint: .violet, isPaused: true, accessibilityLabel: "Paused")
                    PrismProgressBar(value: nil, tint: .coral, accessibilityLabel: "Preparing")
                }
                .frame(width: 520)
            }
            CatalogSection(title: "Transfer rows") {
                HStack(alignment: .top, spacing: 30) {
                    VStack(spacing: 10) {
                        TransferRow(fileName: "backup-2026-12-12.tar.zst", direction: .download, color: .teal, progress: 0.62, state: .running, detail: "1.2 GB of 1.9 GB \u{00B7} 48 MB/s", trailingNote: "14 s", action: .init(systemImage: "pause.fill", accessibilityLabel: "Pause") {}, fileSystemImage: "archivebox")
                        TransferRow(fileName: "site.zip", direction: .upload, color: .coral, progress: 0.3, state: .paused, detail: "Paused at 120 MB", action: .init(systemImage: "play.fill", accessibilityLabel: "Resume") {})
                        TransferRow(fileName: "dump.sql", direction: .download, color: .indigo, progress: 0.8, state: .failed("Connection lost"), detail: "Stopped at 802 MB", action: .init(title: "Retry", systemImage: "arrow.clockwise", accessibilityLabel: "Retry") {})
                        TransferRow(fileName: "nginx.conf", direction: .upload, color: .amber, progress: 1, state: .finished, detail: "4 KB")
                    }
                    .frame(width: 560)
                    PrismGroup {
                        TransferRow(fileName: "release.dmg", direction: .upload, color: .violet, progress: 0.44, state: .running, detail: "44%", style: .compact)
                        TransferRow(fileName: "logs.tgz", direction: .download, color: .green, progress: nil, state: .running, detail: "Preparing", style: .compact)
                        TransferRow(fileName: "photo.heic", direction: .download, color: .pink, progress: 1, state: .finished, detail: "Done", style: .compact)
                    }
                    .padding(10)
                    .frame(width: 320)
                    .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.popover, style: .continuous), level: .sheet, shadow: .float)
                }
            }
            CatalogSection(title: "Empty state") {
                HStack(spacing: 24) {
                    EmptyState(title: "No hosts yet", message: "Add a host or connect to user@address from the bar above.") {
                        Button {} label: { Text(verbatim: "New host") }.buttonStyle(.prismPrimary)
                        Button {} label: { Text(verbatim: "Import config") }.buttonStyle(.prismSecondary)
                    }
                    .frame(width: 620, height: 420)
                    .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous))
                    EmptyState(title: "No forwards", message: "Forward a port to reach a service behind the host.", mark: .system("point.3.connected.trianglepath.dotted"), markSize: 72)
                        .frame(width: 440, height: 420)
                        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.panel, style: .continuous))
                }
            }
        }
    }
}

struct ConfirmationPage: View {
    var body: some View {
        CatalogPage(title: "Confirmations") {
            CatalogSection(title: "Destructive", note: "Cancel takes focus; Return presses Cancel and Escape cancels.") {
                PrismConfirmationCard(
                    title: "Delete the host \"api-eu-1\"?",
                    message: "The host and its settings are removed. Identities stay.",
                    details: ["api-eu-1", "db-primary-eu-west-1"],
                    actions: [.init("Delete", role: .destructive) {}],
                    cancelTitle: "Cancel"
                )
            }
            CatalogSection(title: "Primary") {
                PrismConfirmationCard(
                    title: "Replace the token?",
                    message: "The current token stops working.",
                    actions: [.init("Regenerate", role: .primary) {}],
                    cancelTitle: "Cancel"
                )
            }
            CatalogSection(title: "Two actions") {
                PrismConfirmationCard(
                    title: "Close the agent tab?",
                    message: "The command it runs stops with the session.",
                    actions: [
                        .init("Keep session", role: .primary) {},
                        .init("Disconnect", role: .destructive) {},
                    ],
                    cancelTitle: "Cancel"
                )
            }
            CatalogSection(title: "Reduce transparency and increase contrast") {
                PrismConfirmationCard(
                    title: "Delete the identity \"deploy\"?",
                    details: ["api-eu-1", "db-primary-eu-west-1"],
                    actions: [.init("Delete", role: .destructive) {}],
                    cancelTitle: "Cancel"
                )
                .environment(\.prismReduceTransparencyOverride, true)
                .environment(\.prismIncreasedContrastOverride, true)
            }
        }
    }
}

struct AgentPage: View {
    private let labels = ApprovalCard.Labels(reject: "Reject", rejectHint: "Explain why, the agent reads your reply", allowForSession: "Allow for this session", allowOnce: "Allow once")

    var body: some View {
        CatalogPage(title: "Agent and trust") {
            CatalogSection(title: "Approval card", note: "Countdown runs out to reject. Return allows once, Escape rejects.") {
                VStack(alignment: .leading, spacing: 24) {
                    ApprovalCard(
                        title: "Run a command on api-eu-1",
                        reason: "Restart the web service after the config change.",
                        command: "sudo systemctl restart nginx",
                        effects: [
                            .init(systemImage: "lock.open", text: "Runs as root", isWarning: true),
                            .init(systemImage: "arrow.clockwise", text: "Restarts a service", isWarning: false),
                        ],
                        labels: labels,
                        deadline: Date(timeIntervalSinceNow: 42),
                        onReject: {}, onAllowForSession: {}, onAllowOnce: {}
                    )
                    .frame(width: 1000)
                    ApprovalCard(
                        title: "Upload a file to db-primary",
                        reason: "Copy the migration script.",
                        command: "put ./migrate.sql /tmp/migrate.sql",
                        labels: labels,
                        onReject: {}, onAllowForSession: {}, onAllowOnce: {}
                    )
                    .frame(width: 720)
                }
            }
            CatalogSection(title: "Host key card") {
                HStack(alignment: .top, spacing: 24) {
                    HostKeyCard(
                        variant: .unknown,
                        title: "First connection to edge-proxy",
                        message: "Compare the fingerprint with the one your administrator gave you.",
                        fingerprint: .init(caption: "ED25519 SHA256", value: "p2QxV8m1Kc0rT4yZ9wLb3nHf6uJd5sEa7gRk2oPi7fA"),
                        details: ["edge.example.com:22"],
                        copyLabel: "Copy", onCopy: {},
                        actions: [.init("Reject", role: .secondary) {}, .init("Trust and connect", role: .primary) {}]
                    )
                    .frame(width: 520)
                    HostKeyCard(
                        variant: .changed,
                        title: "The key of db-primary changed",
                        message: "Someone may be intercepting the connection, or the server was reinstalled.",
                        fingerprint: .init(caption: "New ED25519", value: "Zr8tQ1yN4bXc7vLm2kPj9sDf3hGa6wEu5iOq0nB8cT4"),
                        trustedFingerprint: .init(caption: "Trusted", value: "p2QxV8m1Kc0rT4yZ9wLb3nHf6uJd5sEa7gRk2oPi7fA"),
                        copyLabel: "Copy", onCopy: {},
                        actions: [.init("Disconnect", role: .secondary) {}, .init("Replace key", role: .destructive) {}]
                    )
                    .frame(width: 520)
                }
            }
            CatalogSection(title: "Command block") {
                CommandBlock(command: "kubectl rollout restart deploy/api -n prod", prompt: "$")
                    .frame(width: 520)
            }
        }
    }
}
