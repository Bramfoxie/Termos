import Testing
@testable import TermosDesign

@Suite("Operating system marks")
struct OSGlyphTests {
    @Test(arguments: [
        ("Ubuntu 24.04 LTS", OSGlyph.ubuntu),
        ("Debian 12", .debian),
        ("CentOS Stream 9", .centOS),
        ("AlmaLinux 9.5", .alma),
        ("Rocky Linux 9.5", .rocky),
        ("Fedora Linux 41", .fedora),
        ("Alpine Linux 3.20", .alpine),
        ("Arch Linux", .arch),
        ("Flatcar 4081", .linux),
        ("FreeBSD 14.2", .freeBSD),
        ("macOS 26.1", .macOS),
        ("Windows Server 2022", .windows),
        ("Other Unix", .unknown),
    ])
    func systemMark(name: String, expected: OSGlyph) {
        #expect(OSGlyph(detectedName: name) == expected)
        let bounds = expected.path.boundingRect
        #expect(bounds.width > 0 && bounds.height > 0)
        #expect(bounds.minX >= 2 && bounds.minY >= 2 && bounds.maxX <= 22 && bounds.maxY <= 22)
    }

    @Test func noDetectedNameHasNoMark() {
        #expect(OSGlyph(detectedName: " \n ") == nil)
    }
}
