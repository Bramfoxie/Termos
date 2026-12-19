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
        ("Red Hat Enterprise Linux 9.4", .rhel),
        ("Fedora Linux 41", .fedora),
        ("openSUSE Leap 15.6", .openSUSE),
        ("SLES 15 SP6", .sles),
        ("Oracle Linux Server 9.5", .oracleLinux),
        ("Amazon Linux 2023", .linux),
        ("Alpine Linux 3.20", .alpine),
        ("Arch Linux", .arch),
        ("Manjaro Linux", .manjaro),
        ("Gentoo Linux", .gentoo),
        ("NixOS 24.11", .nixos),
        ("Kali Linux 2024.4", .kali),
        ("Linux Mint 22", .linuxMint),
        ("Raspberry Pi OS 12", .raspberryPi),
        ("Proxmox VE 8.3", .proxmox),
        ("OpenWrt 23.05.5", .openWrt),
        ("BusyBox 1.36", .linux),
        ("Flatcar 4081", .flatcar),
        ("Synology DSM 7.2", .synology),
        ("TrueNAS SCALE 24.10", .trueNAS),
        ("Unraid 7.0", .unraid),
        ("VMware ESXi 8.0", .vmware),
        ("MikroTik RouterOS 7.16", .mikrotik),
        ("Linux 6.8", .linux),
        ("FreeBSD 14.2", .freeBSD),
        ("OpenBSD 7.6", .openBSD),
        ("NetBSD 10.1", .netBSD),
        ("macOS 26.1", .macOS),
        ("Windows Server 2022", .windows),
        ("Android 15", .android),
        ("Darwin 24.2.0", .macOS),
        ("Other Unix", .unknown),
    ])
    func systemMark(name: String, expected: OSGlyph) {
        #expect(OSGlyph(detectedName: name) == expected)
    }

    @Test(arguments: [
        ("ubuntu", "", OSGlyph.ubuntu),
        ("debian", "", .debian),
        ("centos", "", .centOS),
        ("almalinux", "", .alma),
        ("rocky", "", .rocky),
        ("rhel", "", .rhel),
        ("fedora", "", .fedora),
        ("opensuse-leap", "", .openSUSE),
        ("opensuse-tumbleweed", "", .openSUSE),
        ("sles", "", .sles),
        ("ol", "fedora", .oracleLinux),
        ("amzn", "", .linux),
        ("alpine", "", .alpine),
        ("arch", "", .arch),
        ("manjaro", "arch", .manjaro),
        ("gentoo", "", .gentoo),
        ("nixos", "", .nixos),
        ("kali", "debian", .kali),
        ("linuxmint", "ubuntu debian", .linuxMint),
        ("raspbian", "debian", .raspberryPi),
        ("proxmox-ve", "debian", .proxmox),
        ("openwrt", "", .openWrt),
        ("flatcar", "", .flatcar),
        ("busybox", "", .linux),
        ("synology", "", .synology),
        ("truenas", "", .trueNAS),
        ("unraid", "", .unraid),
        ("esxi", "", .vmware),
        ("routeros", "", .mikrotik),
        ("freebsd", "", .freeBSD),
        ("openbsd", "", .openBSD),
        ("netbsd", "", .netBSD),
        ("darwin", "", .macOS),
        ("android", "", .android),
        ("endeavouros", "arch", .arch),
        ("pop", "ubuntu debian", .ubuntu),
        ("unknownos", "opensuse-tumbleweed", .openSUSE),
    ])
    func markForID(id: String, idLike: String, expected: OSGlyph) {
        #expect(OSGlyph(osReleaseID: id, idLike: idLike) == expected)
    }

    @Test func unknownIDHasNoExactMark() {
        #expect(OSGlyph(osReleaseID: "unknownos") == nil)
        #expect(OSGlyph(osReleaseID: " ") == nil)
    }

    @Test func resolveFallsBackThroughNameToGenericLinux() {
        #expect(OSGlyph.resolve(osReleaseID: "endeavouros", idLike: "arch", detectedName: "EndeavourOS") == .arch)
        #expect(OSGlyph.resolve(osReleaseID: "mysteryos", detectedName: "MysteryOS 1.0") == .unknown)
        #expect(OSGlyph.resolve(osReleaseID: "mysteryos", detectedName: " ") == .linux)
        #expect(OSGlyph.resolve(osReleaseID: "", detectedName: "FreeBSD 14.2") == .freeBSD)
        #expect(OSGlyph.resolve(osReleaseID: "", detectedName: " ") == nil)
    }

    @Test func everyMarkHasPathDataInsideItsBox() {
        for glyph in OSGlyph.allCases {
            let bounds = glyph.path.boundingRect
            #expect(bounds.width > 0 && bounds.height > 0, "\(glyph)")
            #expect(bounds.minX >= 0 && bounds.minY >= 0 && bounds.maxX <= 24 && bounds.maxY <= 24, "\(glyph) \(bounds)")
        }
    }

    @Test func noDetectedNameHasNoMark() {
        #expect(OSGlyph(detectedName: " \n ") == nil)
    }
}
