import Foundation

struct FolderSymbolGroup: Identifiable {
    struct Symbol {
        let name: String
        let label: L10n

        init(_ name: String, _ label: L10n) {
            self.name = name
            self.label = label
        }
    }

    let title: L10n
    var symbols: [Symbol]
    var id: L10n { title }

    static func matching(_ search: String, localizer: Localizer) -> [Self] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return all.compactMap { group in
            if localizer(group.title).range(of: query, options: options, locale: localizer.locale) != nil {
                return group
            }
            let matches = group.symbols.filter { symbol in
                symbol.name.localizedStandardContains(query)
                    || localizer(symbol.label).range(of: query, options: options, locale: localizer.locale) != nil
            }
            return matches.isEmpty ? nil : Self(title: group.title, symbols: matches)
        }
    }

    static let all: [Self] = [
        Self(title: .folderIconInfrastructure, symbols: [
            Symbol("server.rack", .symbolRack),
            Symbol("cloud", .symbolCloud),
            Symbol("cpu", .symbolCPU),
            Symbol("macmini", .symbolMini),
            Symbol("laptopcomputer", .symbolLaptop),
            Symbol("desktopcomputer", .folderIconDesktop),
            Symbol("display", .folderIconDisplay),
            Symbol("externaldrive", .symbolDrive),
        ]),
        Self(title: .folderIconNetworks, symbols: [
            Symbol("network", .symbolNetwork),
            Symbol("globe", .symbolGlobe),
            Symbol("wifi", .folderIconWifi),
            Symbol("antenna.radiowaves.left.and.right", .folderIconAntenna),
            Symbol("point.topleft.down.to.point.bottomright.curvepath", .folderIconRoute),
            Symbol("link", .folderIconLink),
            Symbol("personalhotspot", .folderIconHotspot),
            Symbol("shield", .folderIconShield),
        ]),
        Self(title: .folderIconData, symbols: [
            Symbol("folder.fill", .symbolFolder),
            Symbol("cylinder.split.1x2", .symbolDatabase),
            Symbol("shippingbox", .symbolBox),
            Symbol("archivebox", .folderIconArchive),
            Symbol("doc.text", .folderIconDocument),
            Symbol("tray", .folderIconTray),
            Symbol("chart.line.uptrend.xyaxis", .symbolChart),
            Symbol("lock", .symbolLock),
        ]),
        Self(title: .folderIconCode, symbols: [
            Symbol("apple.terminal", .folderIconTerminal),
            Symbol("chevron.left.forwardslash.chevron.right", .folderIconSourceCode),
            Symbol("hammer", .symbolHammer),
            Symbol("flask", .symbolFlask),
            Symbol("ladybug", .folderIconBug),
            Symbol("wrench.and.screwdriver", .folderIconTools),
            Symbol("gearshape", .folderIconGear),
            Symbol("curlybraces", .folderIconBraces),
        ]),
        Self(title: .folderIconPlaces, symbols: [
            Symbol("house", .symbolHouse),
            Symbol("building.2", .symbolBuilding),
            Symbol("mappin", .folderIconPin),
            Symbol("map", .folderIconMap),
            Symbol("location", .folderIconLocation),
            Symbol("mountain.2", .folderIconMountains),
            Symbol("airplane", .folderIconAirplane),
            Symbol("flag", .folderIconFlag),
        ]),
        Self(title: .folderIconBusiness, symbols: [
            Symbol("briefcase", .symbolBriefcase),
            Symbol("person.2", .symbolPeople),
            Symbol("person", .folderIconPerson),
            Symbol("calendar", .folderIconCalendar),
            Symbol("creditcard", .folderIconCard),
            Symbol("list.clipboard", .folderIconClipboard),
            Symbol("cart", .folderIconCart),
            Symbol("tag", .folderIconTag),
        ]),
        Self(title: .folderIconMisc, symbols: [
            Symbol("flame", .symbolFlame),
            Symbol("leaf", .symbolLeaf),
            Symbol("bolt", .symbolBolt),
            Symbol("star", .folderIconStar),
            Symbol("heart", .folderIconHeart),
            Symbol("sparkles", .folderIconSparkles),
            Symbol("moon", .folderIconMoon),
            Symbol("bell", .folderIconBell),
        ]),
    ]
}
