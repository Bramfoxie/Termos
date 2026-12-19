import CoreFoundation
import Foundation
import Synchronization
import TermosSSH

/// The shell that OpenSSH Server for Windows starts for a command.
public enum WindowsShell: String, Sendable, Equatable, CaseIterable {
    case cmd
    /// Windows PowerShell 5.1, powershell.exe.
    case powershell
    /// PowerShell 7 or later, pwsh.exe.
    case pwsh
}

/// What a Windows host runs commands with.
public struct WindowsHost: Sendable, Equatable {
    public var shell: WindowsShell
    /// The shell's executable as the host reported it, or its bare file name.
    public var shellPath: String
    /// The OEM code page, in which console programs write when they are not told otherwise.
    public var oemCodePage: Int?

    public init(shell: WindowsShell, shellPath: String? = nil, oemCodePage: Int? = nil) {
        self.shell = shell
        self.shellPath = shellPath ?? shell.executableName
        self.oemCodePage = oemCodePage
    }
}

extension WindowsShell {
    var executableName: String {
        switch self {
        case .cmd: "cmd.exe"
        case .powershell: "powershell.exe"
        case .pwsh: "pwsh.exe"
        }
    }
}

/// The kind of system behind a connection, which decides how commands are wrapped.
public enum RemotePlatform: Sendable, Equatable {
    /// A login shell that runs `sh`, which is every Unix-like system.
    case posix
    case windows(WindowsHost)
    /// The probe failed. Commands are run as on a POSIX host.
    case unknown

    public var windows: WindowsHost? {
        if case .windows(let host) = self { return host }
        return nil
    }
}

/// The platform of a connection and its OS name, such as "Ubuntu 24.04.1 LTS" or
/// "Windows 11 Pro 24H2".
public struct PlatformReport: Sendable, Equatable {
    public var platform: RemotePlatform
    public var osName: String?
    /// The os-release ID and ID_LIKE values, when the host reports them.
    public var osID: String?
    public var idLike: String?

    public init(platform: RemotePlatform, osName: String? = nil, osID: String? = nil, idLike: String? = nil) {
        self.platform = platform
        self.osName = osName
        self.osID = osID
        self.idLike = idLike
    }
}

/// The last platform seen per saved host, readable from any isolation.
public final class RemotePlatformBook: Sendable {
    private let known = Mutex<[UUID: RemotePlatform]>([:])

    public init() {}

    public func platform(forHost id: UUID) -> RemotePlatform? {
        known.withLock { $0[id] }
    }

    func record(_ platform: RemotePlatform, forHost id: UUID) {
        guard platform != .unknown else { return }
        known.withLock { $0[id] = platform }
    }
}

/// Finds the platform and OS name over an existing connection.
///
/// The POSIX probe goes first, so a Unix host answers in one exec as before. Its command line
/// is `sh -s` with the script on stdin, which cmd.exe and PowerShell reject without running
/// anything else. Only when it fails does the Windows probe run, through
/// `powershell -EncodedCommand`, which reads the same in cmd.exe and PowerShell.
enum PlatformProbe {
    static let posixCommand = "sh -s"

    static let posixScript = """
        printf 'termos-posix %s\\n' "$(uname -s 2>/dev/null)"
        if [ -r /etc/os-release ]; then . /etc/os-release; echo "${PRETTY_NAME:-$NAME $VERSION_ID}"; echo "termos-id=${ID:-}"; echo "termos-idlike=${ID_LIKE:-}"
        elif command -v sw_vers >/dev/null 2>&1; then echo "macOS $(sw_vers -productVersion)"
        else uname -sr; fi

        """

    /// PowerShell 5.1 syntax. The parent process is the shell sshd started for the command.
    /// Without CIM, PowerShell 7 still names the parent through Process.Parent.
    static let windowsScript = #"""
        $ErrorActionPreference='SilentlyContinue'
        [Console]::OutputEncoding=New-Object Text.UTF8Encoding $false
        $v=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $me=Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
        $up=$null
        if($me){$up=Get-CimInstance Win32_Process -Filter "ProcessId=$($me.ParentProcessId)"}
        if(-not $up){$gp=(Get-Process -Id $PID).Parent;if($gp){$up=[pscustomobject]@{Name=$gp.ProcessName;ExecutablePath=$gp.Path}}}
        $cp=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage'
        $ds=(Get-ItemProperty 'HKLM:\SOFTWARE\OpenSSH').DefaultShell
        'termos-windows'
        'parent='+$up.Name
        'parentpath='+$up.ExecutablePath
        'defaultshell='+$ds
        'product='+$v.ProductName
        'display='+$v.DisplayVersion
        'release='+$v.ReleaseId
        'build='+$v.CurrentBuildNumber
        'type='+$v.InstallationType
        'oemcp='+$cp.OEMCP
        """#

    static let windowsCommand = PowerShell.commandLine(windowsScript, readsInput: false)

    static func detect(on connection: any SSHConnection) async -> PlatformReport {
        var posix: (name: String?, emulated: Bool, osID: String?, idLike: String?)?
        if let result = try? await connection.exec(posixCommand, stdin: Data(posixScript.utf8), timeout: 10),
            result.exitStatus == 0
        {
            posix = parsePOSIX(result.stdoutText)
        }
        if let posix, !posix.emulated {
            return PlatformReport(platform: .posix, osName: posix.name, osID: posix.osID, idLike: posix.idLike)
        }
        guard !Task.isCancelled else { return PlatformReport(platform: posix == nil ? .unknown : .posix) }
        if let result = try? await connection.exec(windowsCommand, stdin: nil, timeout: 20), result.exitStatus == 0,
            let report = parseWindows(String(decoding: result.stdout, as: UTF8.self))
        {
            return report
        }
        if let posix { return PlatformReport(platform: .posix, osName: posix.name, osID: posix.osID, idLike: posix.idLike) }
        return PlatformReport(platform: .unknown)
    }

    /// The OS name, and whether `uname` names a POSIX layer on Windows (MSYS2, Git for Windows,
    /// Cygwin), whose login shell may still be cmd.exe. Nil without the probe's first line.
    static func parsePOSIX(_ output: String) -> (name: String?, emulated: Bool, osID: String?, idLike: String?)? {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let index = lines.firstIndex(where: { $0.hasPrefix("termos-posix") }) else { return nil }
        let kernel = lines[index].dropFirst("termos-posix".count).trimmingCharacters(in: .whitespaces).uppercased()
        let emulated = ["MINGW", "MSYS", "CYGWIN"].contains { kernel.hasPrefix($0) }
        let rest = lines[(index + 1)...].joined(separator: "\n")
        func field(_ prefix: String) -> String? {
            for line in lines[(index + 1)...] where line.hasPrefix(prefix) {
                let value = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
            return nil
        }
        return (osName(rest), emulated, field("termos-id="), field("termos-idlike="))
    }

    /// Nil when the output lacks the probe's marker line, or names a POSIX shell as the parent.
    static func parseWindows(_ output: String) -> PlatformReport? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let index = lines.firstIndex(of: "termos-windows") else { return nil }
        var fields: [String: String] = [:]
        for line in lines[(index + 1)...] {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals])
            if fields[key] == nil { fields[key] = String(line[line.index(after: equals)...]) }
        }
        let parent = fields["parent", default: ""]
        let shell: WindowsShell
        var path: String?
        if let known = shellNamed(parent) {
            shell = known
            path = fields["parentpath"].flatMap { $0.isEmpty ? nil : $0 }
        } else if ["bash.exe", "sh.exe", "zsh.exe", "fish.exe"].contains(parent.lowercased()) {
            return nil
        } else if let configured = fields["defaultshell"], !configured.isEmpty, let known = shellNamed(configured) {
            shell = known
            path = configured
        } else {
            shell = .cmd
        }
        let host = WindowsHost(shell: shell, shellPath: path, oemCodePage: fields["oemcp"].flatMap { Int($0) })
        return PlatformReport(platform: .windows(host), osName: windowsName(fields))
    }

    /// The shell a path or file name names, ignoring case and directories.
    static func shellNamed(_ text: String) -> WindowsShell? {
        let name = text.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map { $0.lowercased() } ?? ""
        let bare = name.hasSuffix(".exe") ? String(name.dropLast(4)) : name
        return WindowsShell(rawValue: bare)
    }

    /// "Windows 11 Pro 24H2" for a client, "Windows Server 2022 Datacenter" for a server.
    /// Windows 11 still reports "Windows 10" as its product name; build 22000 is its first.
    static func windowsName(_ fields: [String: String]) -> String? {
        var product = fields["product", default: ""].trimmingCharacters(in: .whitespaces)
        guard !product.isEmpty else { return nil }
        if let build = fields["build"].flatMap({ Int($0) }), build >= 22000, product.contains("Windows 10") {
            product = product.replacingOccurrences(of: "Windows 10", with: "Windows 11")
        }
        let server = fields["type", default: ""].localizedCaseInsensitiveContains("server")
            || product.localizedCaseInsensitiveContains("server")
        if !server {
            let version = [fields["display"], fields["release"]].compactMap { $0 }.first { !$0.isEmpty }
            if let version { product += " " + version }
        }
        return osName(product)
    }

    /// The first line of `output` without control characters, at most 64 characters.
    static func osName(_ output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let clean = String(line.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            .trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return nil }
        return String(clean.prefix(64))
    }
}

enum PowerShell {
    /// `script` as a Windows PowerShell command line that needs no quoting, so cmd.exe and
    /// PowerShell read it the same way. With `readsInput` false, PowerShell does not wait for
    /// stdin to end.
    static func commandLine(_ script: String, readsInput: Bool) -> String {
        let encoded = Data(script.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }).base64EncodedString()
        let input = readsInput ? "" : "-InputFormat None "
        return "powershell -NoProfile -NonInteractive \(input)-OutputFormat Text -EncodedCommand \(encoded)"
    }
}
