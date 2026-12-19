import AppKit
import SwiftUI
import TermosDesign
import TermosStore

struct GeneralSettingsPane: View {
    @Bindable var settings: AppSettings
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsGeneral))
            SettingsSection(title: l(.settingsLanguage), note: l(.settingsLanguageNote)) {
                SettingsRow(title: l(.settingsLanguageLabel), systemImage: "globe") {
                    PrismSegmentedControl(selection: $settings.language, segments: [
                        PrismSegment(AppLanguage.system, title: l(.settingsLanguageSystem)),
                        PrismSegment(AppLanguage.english, title: "English"),
                        PrismSegment(AppLanguage.russian, title: "Русский"),
                    ])
                    .fixedSize()
                }
            }
            SettingsSection(title: l(.settingsAppearance)) {
                SettingsRow(title: l(.settingsAccent), subtitle: l(.settingsAccentNote), systemImage: "paintpalette") {
                    AccentSwatches(selection: $settings.accent, title: l(.settingsAccent), colorName: l.accentName)
                }
            }
            SettingsSection(title: l(.settingsLock)) {
                ToggleRow(l(.settingsDisconnectOnLock), subtitle: l(.settingsDisconnectOnLockNote), systemImage: "lock.display", isOn: $settings.disconnectOnLock)
            }
            SettingsSection(title: l(.settingsHosts)) {
                SettingsRow(title: l(.settingsHostLayout), systemImage: "square.grid.2x2") {
                    PrismSegmentedControl(selection: $settings.homeLayout, segments: [
                        PrismSegment(CollectionLayout.grid, title: l(.layoutGrid), systemImage: "square.grid.2x2"),
                        PrismSegment(CollectionLayout.list, title: l(.layoutList), systemImage: "list.bullet"),
                    ])
                    .fixedSize()
                }
            }
        }
    }
}

private struct AccentSwatches: View {
    @Binding var selection: PrismAccent
    let title: String
    let colorName: (PrismAccent) -> String
    @Environment(\.prismAppearance) private var appearance
    @FocusState private var focused: PrismAccent?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(PrismAccent.allCases) { accent in
                swatch(accent)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func swatch(_ accent: PrismAccent) -> some View {
        var sample = appearance
        sample.accent = accent
        let color = PrismColorToken.accentFill.rgba(in: sample)
        let isSelected = accent == selection
        let name = colorName(accent)
        return Button {
            selection = accent
        } label: {
            Circle()
                .fill(color.color)
                .frame(width: 20, height: 20)
                .overlay { Circle().strokeBorder(PrismColorToken.accent.color(in: sample), lineWidth: 1) }
                .overlay {
                    if isSelected || accent == .system {
                        Image(systemName: isSelected ? "checkmark" : "desktopcomputer")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(PrismColorToken.onAccent.color(in: sample))
                    }
                }
                .padding(4)
                .background {
                    if isSelected { Circle().strokeBorder(PrismColorToken.accent, lineWidth: 1) }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(interactions: .activate)
        .focused($focused, equals: accent)
        .focusEffectDisabled()
        .onKeyPress(.space) { selection = accent; return .handled }
        .onKeyPress(.return) { selection = accent; return .handled }
        .prismFocusRing(focused == accent, in: Circle())
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct TerminalSettingsPane: View {
    @Bindable var settings: AppSettings
    @State private var scrollbackText = ""
    @State private var fontGroupHeight: CGFloat?
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsTerminal))
            GroupLabel(l(.settingsPalette)).padding(.bottom, 8)
            TerminalPalettePicker(selection: $settings.defaultPalette)
                .padding(.bottom, PrismSpacing.s24)

            HStack(alignment: .top, spacing: PrismSpacing.s16) {
                VStack(alignment: .leading, spacing: PrismSpacing.s8) {
                    GroupLabel(l(.settingsFont))
                    PrismGroup {
                        SettingsRow(title: l(.settingsFontFamily)) {
                            PrismMenuField(accessibilityLabel: l(.settingsFontFamily)) {
                                ForEach(FontCatalog.monospacedFamilies, id: \.self) { family in
                                    Button { settings.fontFamily = family } label: { Text(verbatim: family) }
                                }
                            } label: { Text(verbatim: settings.fontFamily) }
                        }
                        SettingsRow(title: l(.settingsFontSize)) {
                            Text(verbatim: l(.settingsPoints, HostEditorModel.format(size: settings.fontSize)))
                                .font(PrismTextStyle.body.font.monospacedDigit())
                                .foregroundStyle(PrismColorToken.inkPrimary)
                                .frame(minWidth: 52, alignment: .leading)
                            PrismIconButton(systemImage: "minus", accessibilityLabel: l(.settingsFontSmaller), diameter: 26) {
                                settings.fontSize -= 1
                            }
                            .disabled(settings.fontSize <= AppSettings.fontSizeRange.lowerBound)
                            PrismIconButton(systemImage: "plus", accessibilityLabel: l(.settingsFontLarger), diameter: 26) {
                                settings.fontSize += 1
                            }
                            .disabled(settings.fontSize >= AppSettings.fontSizeRange.upperBound)
                        }
                        ToggleRow(l(.settingsCursorBlink), isOn: $settings.cursorBlink)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fontGroupHeight = $0 }
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: PrismSpacing.s8) {
                    GroupLabel(l(.hostEditorPreview))
                    preview
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.bottom, PrismSpacing.s24)

            SettingsSection(title: l(.settingsClipboard), note: l(.settingsClipboardNote)) {
                SettingsRow(title: l(.settingsClipboardWrite), subtitle: l(.settingsClipboardWriteNote), systemImage: "doc.on.clipboard") {
                    PrismSegmentedControl(selection: $settings.clipboardWritePolicy, segments: [
                        PrismSegment(ClipboardWritePolicy.ask, title: l(.clipboardAsk)),
                        PrismSegment(ClipboardWritePolicy.allow, title: l(.clipboardAllow)),
                        PrismSegment(ClipboardWritePolicy.deny, title: l(.clipboardDeny)),
                    ])
                    .fixedSize()
                }
                ToggleRow(l(.settingsConfirmPaste), subtitle: l(.settingsConfirmPasteNote), systemImage: "doc.on.doc", isOn: $settings.confirmPaste)
            }

            SettingsSection(title: l(.settingsScrollback), note: l(.settingsScrollbackNote)) {
                SettingsRow(title: l(.settingsScrollbackLines), systemImage: "text.line.first.and.arrowtriangle.forward") {
                    PrismTextField(nil, text: $scrollbackText, prompt: "10000", labelWidth: nil)
                        .frame(width: 96)
                        .accessibilityLabel(Text(verbatim: l(.settingsScrollbackLines)))
                        .onSubmit(commitScrollback)
                    PrismIconButton(systemImage: "minus", accessibilityLabel: l(.settingsScrollbackDecrease), diameter: PrismControlSize.small.height) {
                        stepScrollback(by: -1000)
                    }
                    .disabled(settings.scrollbackLines <= AppSettings.scrollbackRange.lowerBound)
                    PrismIconButton(systemImage: "plus", accessibilityLabel: l(.settingsScrollbackIncrease), diameter: PrismControlSize.small.height) {
                        stepScrollback(by: 1000)
                    }
                    .disabled(settings.scrollbackLines >= AppSettings.scrollbackRange.upperBound)
                }
            }
        }
        .onAppear { scrollbackText = String(settings.scrollbackLines) }
        .onDisappear(perform: commitScrollback)
    }

    private func commitScrollback() {
        let digits = scrollbackText.filter(\.isNumber)
        if let value = Int(digits) { settings.scrollbackLines = value }
        scrollbackText = String(settings.scrollbackLines)
    }

    private func stepScrollback(by amount: Int) {
        commitScrollback()
        settings.scrollbackLines += amount
        scrollbackText = String(settings.scrollbackLines)
    }

    private var preview: some View {
        let palette: TerminalPalette = switch settings.defaultPalette {
        case .automatic: .resolved(for: appearance)
        case .night: .night
        case .day: .day
        }
        let font = FontCatalog.font(family: settings.fontFamily, size: settings.fontSize)
        return ViewThatFits(in: .vertical) {
            previewLines(palette, showsCommand: true)
            previewLines(palette, showsCommand: false)
        }
        .font(font)
        .lineLimit(1)
        .padding(PrismSpacing.s12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: fontGroupHeight, alignment: .topLeading)
        .clipped()
        .background(RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous).fill(palette.background.color))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: l(.settingsPreviewAccessibility, settings.fontFamily, HostEditorModel.format(size: settings.fontSize))))
    }

    private func previewLines(_ palette: TerminalPalette, showsCommand: Bool) -> some View {
        VStack(alignment: .leading, spacing: PrismSpacing.s4) {
            if showsCommand {
                Text(AttributedString.colored([("deploy@api-eu-1", palette.green), (":~$ ssh db-primary", palette.foreground)]))
            }
            Text(verbatim: "Quick fox 0O 1lI {} [] => !=")
                .foregroundStyle(palette.foreground.color)
            HStack(spacing: 0) {
                Text(AttributedString.colored([("postgres@db-primary", palette.green), (":~$ ", palette.foreground)]))
                TerminalCursor(color: .coral, width: settings.fontSize * 0.6, height: settings.fontSize * 1.3)
            }
        }
    }
}

struct ForwardingSettingsPane: View {
    let environment: AppEnvironment
    @Environment(\.localizer) private var l

    var body: some View {
        @Bindable var settings = environment.settings
        let forwards = environment.library.forwards
        let enabled = forwards.filter(\.enabled).count
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsForwarding))
            SettingsSection(title: l(.settingsForwardingLaunch), note: l(.settingsForwardingLaunchNote)) {
                ToggleRow(l(.settingsRestoreForwards), subtitle: l(.settingsRestoreForwardsNote), systemImage: "arrow.clockwise", isOn: $settings.restoreForwardsAtLaunch)
                SettingsRow(title: l(.settingsForwardsSaved), systemImage: "arrow.left.arrow.right") {
                    Text(verbatim: l(.forwardsSummary, forwards.count, enabled))
                        .prismText(.body)
                        .foregroundStyle(PrismColorToken.inkSecondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }
}

struct AboutSettingsPane: View {
    @Environment(\.localizer) private var l

    var body: some View {
        VStack(spacing: 14) {
            BrandMark(size: 96)
                .padding(.top, 40)
            Text(verbatim: "Termos")
                .prismText(.title)
                .foregroundStyle(PrismColorToken.inkPrimary)
            Text(verbatim: l(.aboutVersion, version, build))
                .font(PrismTextStyle.body.font.monospacedDigit())
                .foregroundStyle(PrismColorToken.inkSecondary)
                .textSelection(.enabled)
            Text(verbatim: l(.aboutTagline))
                .font(PrismTextStyle.body.font)
                .foregroundStyle(PrismColorToken.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Text(verbatim: l(.aboutSystem, SystemVersion.current))
                .font(PrismTextStyle.caption.font)
                .foregroundStyle(PrismColorToken.inkTertiary)
        }
        .frame(maxWidth: .infinity)
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }
}

/// The macOS version as the About pane shows it, such as "27.2.1 (26B131)".
///
/// `operatingSystemVersionString` is localized by the system in its own language only, so the
/// text is built from the version numbers and the build number instead.
enum SystemVersion {
    static var current: String {
        text(ProcessInfo.processInfo.operatingSystemVersion, build: buildNumber())
    }

    /// The patch number is left out when it is zero, as macOS does.
    static func text(_ version: OperatingSystemVersion, build: String?) -> String {
        var number = "\(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion != 0 { number += ".\(version.patchVersion)" }
        guard let build, !build.isEmpty else { return number }
        return "\(number) (\(build))"
    }

    static func buildNumber() -> String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
