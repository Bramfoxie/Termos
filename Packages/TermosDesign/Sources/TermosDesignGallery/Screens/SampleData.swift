import SwiftUI
import TermosDesign

/// Fake hosts and text of the mockup. Gallery only; the gallery is not localized.
enum Sample {
    static let apiEU = HostSummary(id: "api-eu-1", name: "api-eu-1", address: "deploy@10.0.4.12", symbol: .bolt, color: .coral, os: .ubuntu, osName: "Ubuntu 24.04")
    static let dbPrimary = HostSummary(id: "db-primary", name: "db-primary", address: "postgres@10.0.6.20", symbol: .database, color: .teal, os: .debian, osName: "Debian 12")
    static let stagingWeb = HostSummary(id: "staging-web", name: "staging-web", address: "deploy@staging.example.com", symbol: .flask, color: .violet, os: .ubuntu, osName: "Ubuntu 22.04")
    static let edgeProxy = HostSummary(id: "edge-proxy", name: "edge-proxy", address: "root@edge.example.com", symbol: .globe, color: .amber, os: .alpine, osName: "Alpine 3.20")
    static let buildMac = HostSummary(id: "build-mac", name: "build-mac", address: "milana@mac-mini.local", symbol: .mini, color: .slate, os: .macOS, osName: "macOS 26.1")
    static let nas = HostSummary(id: "nas", name: "nas", address: "admin@192.168.1.40", symbol: .drive, color: .green, os: .linux, osName: "Linux")
    static let ciRunner = HostSummary(id: "ci-runner-03", name: "ci-runner-03", address: "ci@10.0.9.11", symbol: .hammer, color: .indigo, os: .linux, osName: "Linux 6.8")
    static let grafana = HostSummary(id: "grafana", name: "grafana", address: "ops@metrics.example.com", symbol: .chart, color: .orange, os: .debian, osName: "Debian 12")
    static let acmeShop = HostSummary(id: "acme-shop", name: "acme-shop", address: "deploy@shop.example.com", symbol: .briefcase, color: .pink, os: .ubuntu, osName: "Ubuntu 22.04")
    static let k8sNode = HostSummary(id: "k8s-node-2", name: "k8s-node-2", address: "core@10.0.5.22", symbol: .rack, color: .blue, os: .linux, osName: "Flatcar 4081")

    static func colorName(_ color: HostColor) -> String {
        color.rawValue.capitalized
    }

    static func symbolName(_ symbol: HostSymbol) -> String {
        switch symbol {
        case .system(let name): name
        case .os(let glyph): glyph.rawValue
        }
    }

    static let tabLabels = TabStripLabels(home: "Home", newTab: "New tab", close: "Close tab", overflow: "All tabs", agent: "Agent is driving")
    static let secretLabels = SecretField.Labels(reveal: "Show", hide: "Hide", copy: "Copy")

    static func tabs(agent: Bool = false) -> [TabItem<String>] {
        [
            TabItem(id: "api-eu-1", title: "api-eu-1", symbol: .bolt, color: .coral, status: .connected, statusAccessibilityText: "Connected"),
            TabItem(id: "db-primary", title: "db-primary", symbol: .database, color: .teal, status: .connected, statusAccessibilityText: "Connected"),
            TabItem(id: "staging-web", title: "staging-web", symbol: .flask, color: .violet, status: .connecting, statusText: "Reconnecting 3 s", statusAccessibilityText: "Reconnecting"),
        ] + (agent ? [TabItem(id: "edge-proxy", title: "edge-proxy", symbol: .globe, color: .amber, status: .connected, statusAccessibilityText: "Connected", isAgentActive: true)] : [])
    }
}

/// Terminal text drawn with the terminal palette of the current appearance.
struct FakeTerminalText: View {
    enum Tone {
        case fg, dim, red, green, yellow, blue, magenta, cyan
        case bold
        case inverse
    }

    typealias Line = [(String, Tone)]

    var lines: [Line]
    var fontSize: CGFloat
    var lineHeight: CGFloat

    @Environment(\.prismAppearance) private var appearance

    var body: some View {
        let palette = TerminalPalette.resolved(for: appearance)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(attributed(line, palette: palette))
                    .frame(height: lineHeight, alignment: .leading)
            }
        }
        .font(.system(size: fontSize, design: .monospaced))
        .foregroundStyle(palette.foreground.color)
        .fixedSize()
    }

    private func attributed(_ line: Line, palette: TerminalPalette) -> AttributedString {
        line.reduce(into: AttributedString()) { result, run in
            var part = AttributedString(run.0)
            switch run.1 {
            case .fg: part.foregroundColor = palette.foreground.color
            case .dim: part.foregroundColor = palette.dim.color
            case .red: part.foregroundColor = palette.red.color
            case .green: part.foregroundColor = palette.green.color
            case .yellow: part.foregroundColor = palette.yellow.color
            case .blue: part.foregroundColor = palette.blue.color
            case .magenta: part.foregroundColor = palette.magenta.color
            case .cyan: part.foregroundColor = palette.cyan.color
            case .bold:
                part.foregroundColor = palette.foreground.color
                part.inlinePresentationIntent = .stronglyEmphasized
            case .inverse:
                part.foregroundColor = palette.background.color
                part.backgroundColor = palette.green.color
            }
            result += part
        }
    }
}

enum FakeTerminal {
    typealias L = FakeTerminalText.Line

    static let session: [L] = [
        [("Welcome to Ubuntu 24.04.1 LTS (GNU/Linux 6.8.0-49-generic x86_64)", .dim)],
        [("", .fg)],
        [("  System load:  1.42               Processes:             184", .fg)],
        [("  Usage of /:   38.2% of 96.73GB   Users logged in:       1", .fg)],
        [("  Memory usage: 38%                IPv4 address for eth0: 10.0.4.12", .fg)],
        [("", .fg)],
        [("Last login: Sat Dec 12 16:02:41 2026 from 10.0.9.11", .dim)],
        [("deploy@api-eu-1", .green), (":", .fg), ("~", .blue), ("$ htop", .fg)],
        [("  0[", .fg), ("||||||||||||", .green), ("|||||||", .red), ("            47.2%]   ", .fg), ("Tasks: ", .cyan), ("184", .bold), (", 412 thr; ", .fg), ("3", .green), (" running", .fg)],
        [("  1[", .fg), ("||||||||||", .green), ("|||", .red), ("                   31.8%]   ", .fg), ("Load average: ", .cyan), ("1.42", .bold), (" 1.18 0.97", .fg)],
        [("  2[", .fg), ("||||||||||||||||", .green), ("||||||", .red), ("        61.0%]   ", .fg), ("Uptime: ", .cyan), ("41 days, 06:12:44", .bold)],
        [("  3[", .fg), ("||||||", .green), ("                         18.4%]", .fg)],
        [("Mem[", .cyan), ("||||||||||||||", .green), ("||||||", .blue), ("||||", .yellow), ("     5.92G/15.6G]", .fg)],
        [("Swp[", .cyan), ("|", .red), ("                        12.0M/2.00G]", .fg)],
        [("", .fg)],
        [("  PID USER       PRI  NI  VIRT   RES   SHR S  CPU% MEM%   TIME+  Command              ", .inverse)],
        [(" 4121 deploy      20   0  812M 96.4M 21.2M ", .fg), ("S", .green), ("  ", .fg), ("42.1", .bold), ("  0.6  1h04:11 ", .fg), ("node", .green), (" /srv/api/server.js", .fg)],
        [(" 4189 deploy      20   0  806M 88.0M 20.7M ", .fg), ("S", .green), ("  ", .fg), ("28.3", .bold), ("  0.6  0:58.42 ", .fg), ("node", .green), (" /srv/api/worker.js", .fg)],
        [("  902 ", .fg), ("postgres", .magenta), ("    20   0  412M 61.2M 18.0M S   6.1  0.4  4:12.09 postgres: checkpointer", .fg)],
        [(" 1337 ", .fg), ("www-data", .blue), ("    20   0  142M 14.8M  9.1M S   2.4  0.1  2:31.77 nginx: worker process", .fg)],
        [("  311 ", .fg), ("root", .red), ("        20   0  188M 12.3M  8.4M S   0.7  0.1 12:40.77 /usr/bin/dockerd -H fd://", .fg)],
        [("", .fg)],
        [("deploy@api-eu-1", .green), (":", .fg), ("~/termos-api", .blue), ("$ git log --oneline --graph -6", .fg)],
        [("* ", .red), ("9f2c1ab", .yellow), (" (", .fg), ("HEAD -> main", .cyan), (", ", .fg), ("origin/main", .red), (") Raise upload cap to 2 GB for release bundles", .fg)],
        [("* ", .red), ("41bd77e", .yellow), (" Reconnect with bounded backoff after network changes", .fg)],
        [("*   ", .red), ("7d03e5f", .yellow), (" Merge branch 'feature/metrics'", .fg)],
        [("|\\", .red)],
        [("| ", .red), ("* ", .green), ("c81a2b4", .yellow), (" Export request latency histogram", .fg)],
        [("* ", .red), ("| ", .green), ("2b9e610", .yellow), (" Pin node to 22.11 in Dockerfile", .fg)],
        [("deploy@api-eu-1", .green), (":", .fg), ("~/termos-api", .blue), ("$ sudo systemctl restart termos-api", .fg)],
    ]

    static let htopMini: [L] = [
        [("0", .green), ("[", .fg), ("||||||||", .green), ("||||", .red), ("        47.2%]  ", .fg), ("Tasks 184", .dim)],
        [("1", .green), ("[", .fg), ("||||||", .green), ("||", .red), ("          31.8%]  ", .fg), ("Load 1.42", .dim)],
        [("M", .green), ("[", .fg), ("||||||||", .green), ("|||", .blue), ("  5.92G/15.6G]", .fg)],
        [("  PID USER     CPU% Command        ", .inverse)],
        [(" 4121 deploy   42.1 node server.js", .fg)],
        [(" 4189 deploy   28.3 node worker.js", .fg)],
    ]

    static let psqlMini: [L] = [
        [("termos_prod=#", .cyan), (" select count(*), state", .fg)],
        [("termos_prod-#", .cyan), (" from pg_stat_activity group by 2;", .fg)],
        [(" count | state", .fg)],
        [("-------+---------------------", .fg)],
        [("    14 | ", .fg), ("active", .green)],
        [("    37 | idle", .fg)],
        [("     2 | ", .fg), ("idle in transaction", .yellow)],
    ]

    static let buildMini: [L] = [
        [("deploy@staging", .green), (":", .fg), ("~/web", .blue), ("$ npm run build", .fg)],
        [("> web@3.8.0 build", .fg)],
        [("> vite build", .fg)],
        [("\u{2713}", .green), (" 1284 modules transformed.", .fg)],
        [("dist/assets/index-4f1c.js  ", .fg), ("212.4 kB", .dim)],
        [("Connection to staging.example.com lost", .yellow)],
    ]
}

/// Renders fake terminal lines to an image for the thumbnails of live session cards.
@MainActor
enum FakeThumbnail {
    static func image(_ lines: [FakeTerminalText.Line], appearance: PrismAppearance) -> Image? {
        let view = FakeTerminalText(lines: lines, fontSize: 9, lineHeight: 13)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 252, height: 104, alignment: .topLeading)
            .environment(\.colorScheme, appearance.colorScheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage else { return nil }
        return Image(decorative: image, scale: 2)
    }
}
