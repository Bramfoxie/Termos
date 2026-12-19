import AppKit
import SwiftUI

enum FontCatalog {
    @MainActor static let monospacedFamilies: [String] = {
        let manager = NSFontManager.shared
        let families = manager.availableFontFamilies.filter { family in
            guard let font = NSFont(name: family, size: 13) ?? manager.font(withFamily: family, traits: [], weight: 5, size: 13) else { return false }
            return font.isFixedPitch
        }
        var result = ["SF Mono"]
        for family in families.sorted() where family != "SF Mono" && !family.hasPrefix(".") {
            result.append(family)
        }
        return result
    }()

    /// SF Mono is not installed as a named family; apps reach it only through the monospaced system design.
    @MainActor static func font(family: String, size: Double) -> Font {
        if family == AppSettings.defaultFontFamily || NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) == nil {
            return .system(size: size, design: .monospaced)
        }
        return .custom(family, size: size)
    }
}
