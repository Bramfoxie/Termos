import Foundation
import TermosDesign
import TermosStore

/// How hosts, folders and forwards look: colors, symbols, addresses and dates.
enum Presentation {
    static let selectableColors: [HostColor] = HostColor.allCases

    /// The colors a record without a color falls back to. Pink and slate are left out,
    /// so a record keeps the fallback it had before those two could be chosen.
    private static let fallbackColors: [HostColor] = Array(HostColor.allCases.prefix(8))

    static let defaultHostSymbol = HostSymbol.rack
    static let defaultFolderSymbol = "folder.fill"

    /// Symbols offered for folders, as SF Symbol names.
    static let folderSymbols: [String] = [
        "folder.fill", "server.rack", "cloud", "cpu", "network", "shippingbox",
        "flame", "leaf", "bolt", "globe", "lock", "hammer",
        "flask", "cylinder.split.1x2", "house", "briefcase", "building.2", "person.2",
    ]

    static func color(tint: TintName?, id: UUID) -> HostColor {
        tint.flatMap { HostColor(rawValue: $0.rawValue) } ?? defaultColor(for: id)
    }

    static func tint(for color: HostColor) -> TintName? {
        TintName(rawValue: color.rawValue)
    }

    /// A stable color for a record without one, from an FNV-1a hash of its id.
    static func defaultColor(for id: UUID) -> HostColor {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in id.uuidString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return fallbackColors[Int(hash % UInt64(fallbackColors.count))]
    }

    static func osGlyph(for detectedOS: String) -> OSGlyph? {
        let os = detectedOS.lowercased()
        guard !os.isEmpty else { return nil }
        if os.contains("ubuntu") { return .ubuntu }
        if os.contains("debian") { return .debian }
        if os.contains("alpine") { return .alpine }
        if os.contains("macos") || os.contains("darwin") { return .macOS }
        return .linux
    }

    /// `user@host`, with `:port` when the port is not 22.
    static func address(host: String, port: Int, user: String) -> String {
        var hostText = host
        if port != StoreValidation.defaultSSHPort, host.contains(":") { hostText = "[\(host)]" }
        var text = user.isEmpty ? hostText : "\(user)@\(hostText)"
        if port != StoreValidation.defaultSSHPort { text += ":\(port)" }
        return text
    }

    @MainActor
    static func summary(for host: HostSnapshot, library: Library, decorations: RecordDecorations) -> HostSummary {
        HostSummary(
            id: host.id.uuidString,
            name: host.label,
            address: address(host: host.hostname, port: host.port, user: library.username(for: host)),
            symbol: decorations.symbol(forHost: host.id) ?? defaultHostSymbol,
            color: color(tint: host.tint, id: host.id),
            os: osGlyph(for: host.detectedOS),
            osName: host.detectedOS.isEmpty ? nil : host.detectedOS
        )
    }

    @MainActor
    static func folderColor(_ folder: FolderSnapshot, decorations: RecordDecorations) -> HostColor {
        decorations.color(forFolder: folder.id) ?? defaultColor(for: folder.id)
    }

    /// "Just now", "5 min ago", "Yesterday" or a date, in the localizer's language.
    static func lastSeen(_ date: Date?, now: Date, localizer: Localizer) -> String? {
        guard let date else { return nil }
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 { return localizer(.dateJustNow) }
        if elapsed < 7 * 24 * 3600 {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = localizer.locale
            formatter.unitsStyle = .short
            formatter.dateTimeStyle = .named
            return formatter.localizedString(for: date, relativeTo: now)
        }
        return date.formatted(.dateTime.day().month(.abbreviated).locale(localizer.locale))
    }

    /// The date above the home title, such as "Saturday, 12 December".
    static func homeDate(_ date: Date, localizer: Localizer) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(localizer.locale))
    }
}
