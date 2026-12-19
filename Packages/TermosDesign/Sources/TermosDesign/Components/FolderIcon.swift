public enum FolderIcon {
    /// `value` when it is exactly one emoji as drawn in color, nil for symbol names and other text.
    public static func emoji(in value: String) -> String? {
        guard value.count == 1 else { return nil }
        let scalars = value.unicodeScalars
        guard let first = scalars.first else { return nil }

        if scalars.last?.value == 0x20E3 {
            guard first == "#" || first == "*" || (48...57).contains(first.value) else { return nil }
            let suffix = scalars.dropFirst().dropLast()
            return suffix.isEmpty || suffix.map(\.value) == [0xFE0F] ? value : nil
        }
        if isRegionalIndicator(first) {
            return scalars.count == 2 && scalars.allSatisfy(isRegionalIndicator) ? value : nil
        }
        if first.value == 0x1F3F4, scalars.last?.value == 0xE007F {
            let tags = scalars.dropFirst().dropLast()
            return !tags.isEmpty && tags.allSatisfy { (0xE0020...0xE007E).contains($0.value) } ? value : nil
        }

        let parts = scalars.split(separator: "\u{200D}", omittingEmptySubsequences: false)
        return parts.allSatisfy { isEmojiPart($0, joined: parts.count > 1) } ? value : nil
    }

    private static func isRegionalIndicator(_ scalar: Unicode.Scalar) -> Bool {
        (0x1F1E6...0x1F1FF).contains(scalar.value)
    }

    private static func isEmojiPart(_ scalars: String.UnicodeScalarView.SubSequence, joined: Bool) -> Bool {
        guard let base = scalars.first, base.value > 0x7F, base.properties.isEmoji,
              !base.properties.isEmojiModifier, !isRegionalIndicator(base) else { return false }
        var suffix = scalars.dropFirst()
        let hasEmojiSelector = suffix.first?.value == 0xFE0F
        if hasEmojiSelector { suffix = suffix.dropFirst() }
        if base.properties.isEmojiModifierBase, suffix.first?.properties.isEmojiModifier == true {
            return suffix.count == 1
        }
        return suffix.isEmpty && (base.properties.isEmojiPresentation || hasEmojiSelector || joined)
    }
}
