import Foundation

/// A remote path as the bytes the server sent. SFTP version 3 does not fix
/// an encoding, so names that are not valid UTF-8 survive a round trip.
public struct SFTPPath: Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let bytes: Data

    public init(bytes: Data) {
        self.bytes = Data(bytes)
    }

    public init(_ string: String) {
        self.bytes = Data(string.utf8)
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    /// Lossy text for display. Invalid UTF-8 becomes U+FFFD, so never build a
    /// request from it.
    public var string: String {
        String(decoding: bytes, as: UTF8.self)
    }

    public var description: String {
        string
    }

    public var isValidUTF8: Bool {
        String(data: bytes, encoding: .utf8) != nil
    }

    public var isEmpty: Bool {
        bytes.isEmpty
    }

    /// Appends a component after exactly one slash.
    public func appending(_ component: SFTPPath) -> SFTPPath {
        var joined = Data(bytes)
        if joined.last != 0x2F {
            joined.append(0x2F)
        }
        joined.append(component.bytes)
        return SFTPPath(bytes: joined)
    }

    public func appending(_ component: String) -> SFTPPath {
        appending(SFTPPath(component))
    }

    /// The text after the last slash, or the whole path when it has none.
    public var lastComponent: SFTPPath {
        guard let slash = bytes.lastIndex(of: 0x2F) else {
            return self
        }
        return SFTPPath(bytes: bytes[(slash + 1)...])
    }

    /// The text before the last slash. A path without a slash gives ".", a
    /// path whose only slash is the first byte gives "/".
    public var parent: SFTPPath {
        guard let slash = bytes.lastIndex(of: 0x2F) else {
            return SFTPPath(".")
        }
        if slash == bytes.startIndex {
            return SFTPPath("/")
        }
        return SFTPPath(bytes: bytes[..<slash])
    }

    /// True for a name that is safe to join below a directory: not empty, not
    /// "." or "..", no slash and no NUL.
    public var isSingleComponent: Bool {
        guard !bytes.isEmpty, bytes != Data([0x2E]), bytes != Data([0x2E, 0x2E]) else {
            return false
        }
        return !bytes.contains(0x2F) && !bytes.contains(0)
    }
}

/// Lets every client operation take a String or an SFTPPath.
public protocol SFTPPathConvertible: Sendable {
    var sftpPath: SFTPPath { get }
}

extension String: SFTPPathConvertible {
    public var sftpPath: SFTPPath {
        SFTPPath(self)
    }
}

extension SFTPPath: SFTPPathConvertible {
    public var sftpPath: SFTPPath {
        self
    }
}
