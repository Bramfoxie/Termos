import CoreFoundation
import Foundation
import TermosSSH

/// Shell text of supervised commands on a Windows host.
///
/// The default shell only ever runs `execLine`: `powershell -EncodedCommand` with a fixed
/// script, a command line that cmd.exe and PowerShell parse the same way. The script reads the
/// shell kind, the shell's path and the command from stdin, reports its process ID on stderr
/// with the POSIX wrapper's marker, and runs the command in the host's default shell as sshd
/// would: `cmd.exe /s /c "<command>"`, or PowerShell with the command as its script. The
/// command inherits stdout and stderr and gets no input. Console output is switched to UTF-8
/// first; programs that still write in the OEM code page are decoded by `WindowsOutputDecoder`.
public enum WindowsCommandScript {
    /// PowerShell 5.1 syntax. `$__termos` keeps the bootstrap's variable apart from the
    /// command's own variables, since the command is dot-sourced into the same scope.
    static let wrapper = #"""
        $ErrorActionPreference='Stop'
        $u=New-Object Text.UTF8Encoding $false
        try{[Console]::OutputEncoding=$u}catch{}
        $r=New-Object IO.StreamReader([Console]::OpenStandardInput(),$u)
        $k=$r.ReadLine()
        $f=$u.GetString([Convert]::FromBase64String($r.ReadLine()))
        $c=$u.GetString([Convert]::FromBase64String($r.ReadLine()))
        $null=$r.ReadToEnd()
        $e=[Console]::OpenStandardError()
        $m=[Text.Encoding]::ASCII.GetBytes([string][char]1+'termos-pgid '+$PID+" 1`n")
        $e.Write($m,0,$m.Length)
        $e.Flush()
        $i=New-Object Diagnostics.ProcessStartInfo
        $i.FileName=$f
        $i.UseShellExecute=$false
        $i.RedirectStandardInput=$true
        if($k -eq 'cmd'){$i.Arguments='/s /c "'+$c+'"'}else{
        $b='try{[Console]::OutputEncoding=New-Object Text.UTF8Encoding $false}catch{};$__termos=(New-Object IO.StreamReader([Console]::OpenStandardInput(),(New-Object Text.UTF8Encoding $false))).ReadToEnd();. ([ScriptBlock]::Create($__termos))'
        $i.Arguments='-NonInteractive -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($b))}
        $p=[Diagnostics.Process]::Start($i)
        if($k -eq 'cmd'){$p.StandardInput.Close()}else{
        $w=New-Object IO.StreamWriter($p.StandardInput.BaseStream,$u)
        $w.Write($c)
        $w.Close()}
        $p.WaitForExit()
        exit $p.ExitCode
        """#

    public static let execLine = PowerShell.commandLine(wrapper, readsInput: true)

    /// The wrapper's stdin: the shell kind, then the shell path and the command in base64 of
    /// UTF-8, one per line.
    static func input(_ command: String, host: WindowsHost) -> String {
        let path = Data(host.shellPath.utf8).base64EncodedString()
        let text = Data(command.utf8).base64EncodedString()
        return "\(host.shell.rawValue)\n\(path)\n\(text)\n"
    }

    /// Ends the wrapper and every process below it with `taskkill /T /F`, then any process of
    /// that tree that outlived its parent. Exits 0 only when all of them are gone.
    static func stop(_ process: RemoteProcess) -> String {
        """
        $ErrorActionPreference='SilentlyContinue'
        $t=\(process.pid)
        $all=@(Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId)
        $ids=New-Object 'Collections.Generic.List[int]'
        $ids.Add($t)
        for($n=0;$n -lt $ids.Count;$n++){foreach($q in $all){$x=[int]$q.ProcessId;if([int]$q.ParentProcessId -eq $ids[$n] -and -not $ids.Contains($x)){$ids.Add($x)}}}
        $null=& taskkill.exe /T /F /PID $t 2>&1
        foreach($x in $ids){Stop-Process -Id $x -Force}
        for($n=0;$n -lt 25;$n++){
        $left=@($ids | Where-Object {Get-Process -Id $_})
        if($left.Count -eq 0){exit 0}
        Start-Sleep -Milliseconds 200
        }
        exit 1
        """
    }

    static func stop(_ process: RemoteProcess, on connection: any SSHConnection) async -> RemoteStopResult {
        do {
            let result = try await connection.exec(PowerShell.commandLine(stop(process), readsInput: false), stdin: nil, timeout: 20)
            return result.exitStatus == 0 ? .stopped : .unconfirmed
        } catch {
            return .unconfirmed
        }
    }
}

/// Turns output of a Windows command into UTF-8. A chunk that is valid UTF-8 passes unchanged;
/// any other chunk is decoded from the host's OEM code page, the encoding of console programs
/// that ignore the UTF-8 console setting. A UTF-8 sequence split across chunks is held back
/// until the next chunk.
struct WindowsOutputDecoder {
    private let encoding: String.Encoding?
    private var carry: [UInt8] = []

    init(codePage: Int?) {
        encoding = codePage.flatMap(Self.encoding(codePage:))
    }

    static func encoding(codePage: Int) -> String.Encoding? {
        guard codePage > 0, codePage != 65001 else { return codePage == 65001 ? .utf8 : nil }
        let converted = CFStringConvertWindowsCodepageToEncoding(UInt32(codePage))
        guard converted != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(converted))
    }

    mutating func feed(_ chunk: Data) -> Data {
        var bytes = carry
        bytes.append(contentsOf: chunk)
        let cut = Self.incompleteTail(bytes)
        // A chunk that is not UTF-8 before its tail is OEM text, and so is its tail.
        guard cut == bytes.endIndex || String(validating: bytes[..<cut], as: UTF8.self) != nil else {
            carry = []
            return decode(bytes[...])
        }
        carry = Array(bytes[cut...])
        return decode(bytes[..<cut])
    }

    mutating func finish() -> Data {
        defer { carry = [] }
        return decode(carry[...])
    }

    private func decode(_ bytes: ArraySlice<UInt8>) -> Data {
        guard !bytes.isEmpty else { return Data() }
        if String(validating: bytes, as: UTF8.self) != nil { return Data(bytes) }
        if let encoding, let text = String(data: Data(bytes), encoding: encoding) { return Data(text.utf8) }
        return Data(String(decoding: bytes, as: UTF8.self).utf8)
    }

    /// The start of a UTF-8 sequence at the end of `bytes` that lacks continuation bytes, or
    /// `bytes.endIndex` when there is none.
    static func incompleteTail(_ bytes: [UInt8]) -> Int {
        let end = bytes.endIndex
        var index = end
        while index > max(0, end - 4) {
            index -= 1
            let byte = bytes[index]
            if byte & 0xC0 == 0x80 { continue }
            let length: Int
            switch byte {
            case 0xC2...0xDF: length = 2
            case 0xE0...0xEF: length = 3
            case 0xF0...0xF4: length = 4
            default: return end
            }
            return end - index < length ? index : end
        }
        return end
    }
}
