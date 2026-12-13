import TermosDesign

/// The string form of a host symbol in the store: an SF Symbol name, or `os:` and an OS glyph name.
enum HostSymbolCoding {
    static func encode(_ symbol: HostSymbol) -> String {
        switch symbol {
        case .system(let name): name
        case .os(let glyph): "os:" + glyph.rawValue
        }
    }

    static func decode(_ string: String) -> HostSymbol {
        if string.hasPrefix("os:"), let glyph = OSGlyph(rawValue: String(string.dropFirst(3))) {
            return .os(glyph)
        }
        return .system(string)
    }
}
