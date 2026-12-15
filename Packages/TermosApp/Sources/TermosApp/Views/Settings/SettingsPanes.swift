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

struct TerminalSettingsPane: View {
    @Bindable var settings: AppSettings
    @State private var scrollbackText = ""
    @Environment(\.localizer) private var l
    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: l(.settingsTerminal))
            GroupLabel(l(.settingsPalette)).padding(.bottom, 8)
            HStack(alignment: .top, spacing: 14) {
                paletteOption(.automatic, palette: TerminalPalette.resolved(for: appearance), note: l(.paletteAutomaticDescription))
                paletteOption(.night, palette: .night, note: l(.paletteNightDescription))
                paletteOption(.day, palette: .day, note: l(.paletteDayDescription))
            }
            .padding(.bottom, 22)

            HStack(alignment: .top, spacing: 20) {
                SettingsSection(title: l(.settingsFont)) {
                    FormRow(l(.settingsFontFamily), labelWidth: 72) {
                        PrismMenuField(accessibilityLabel: l(.settingsFontFamily)) {
                            ForEach(FontCatalog.monospacedFamilies, id: \.self) { family in
                                Button { settings.fontFamily = family } label: { Text(verbatim: family) }
                            }
                        } label: { Text(verbatim: settings.fontFamily) }
                    }
                    FormRow(l(.settingsFontSize), labelWidth: 72) {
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
                        Spacer()
                    }
                    ToggleRow(l(.settingsCursorBlink), isOn: $settings.cursorBlink)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    GroupLabel(l(.hostEditorPreview)).padding(.bottom, 8)
                    preview
                }
                .frame(maxWidth: .infinity)
            }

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
                    Stepper(value: Binding(
                        get: { settings.scrollbackLines },
                        set: { settings.scrollbackLines = $0; scrollbackText = String($0) }
                    ), in: AppSettings.scrollbackRange, step: 1000) { Text(verbatim: l(.settingsScrollbackLines)) }
                    .labelsHidden()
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

    private func paletteOption(_ choice: TerminalPaletteChoice, palette: TerminalPalette, note: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TerminalPaletteSwatch(palette: palette, isSelected: settings.defaultPalette == choice, accessibilityLabel: l.paletteName(choice)) {
                settings.defaultPalette = choice
            }
            HStack {
                Text(verbatim: l.paletteName(choice))
                    .font(PrismTextStyle.bodyEmphasis.font)
                    .foregroundStyle(settings.defaultPalette == choice ? PrismColorToken.accent : PrismColorToken.inkPrimary)
                Spacer()
                Text(verbatim: note)
                    .font(PrismTextStyle.caption.font)
                    .foregroundStyle(PrismColorToken.inkTertiary)
            }
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    private var preview: some View {
        let palette: TerminalPalette = switch settings.defaultPalette {
        case .automatic: .resolved(for: appearance)
        case .night: .night
        case .day: .day
        }
        let font = FontCatalog.font(family: settings.fontFamily, size: settings.fontSize)
        return VStack(alignment: .leading, spacing: 4) {
            Text(AttributedString.colored([("deploy@api-eu-1", palette.green), (":~$ ", palette.foreground), ("ssh db-primary", palette.foreground)]))
            Text(verbatim: "Quick fox 0O 1lI {} [] => !=")
                .foregroundStyle(palette.foreground.color)
            Text(verbatim: "Last login: Sat Dec 12 18:20")
                .foregroundStyle(palette.dim.color)
            HStack(spacing: 0) {
                Text(AttributedString.colored([("postgres@db-primary", palette.green), (":~$ ", palette.foreground)]))
                TerminalCursor(color: .coral, width: settings.fontSize * 0.6, height: settings.fontSize * 1.3)
            }
        }
        .font(font)
        .lineLimit(1)
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous).fill(palette.background.color))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: l(.settingsPreviewAccessibility, settings.fontFamily, HostEditorModel.format(size: settings.fontSize))))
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
                KeyValueRow(l(.settingsForwardsSaved), value: l(.forwardsSummary, forwards.count, enabled), keyWidth: 160)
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
