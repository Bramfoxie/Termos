import Foundation

public struct SFTPOpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let read = SFTPOpenFlags(rawValue: 0x1)
    public static let write = SFTPOpenFlags(rawValue: 0x2)
    public static let append = SFTPOpenFlags(rawValue: 0x4)
    public static let create = SFTPOpenFlags(rawValue: 0x8)
    public static let truncate = SFTPOpenFlags(rawValue: 0x10)
    public static let exclusive = SFTPOpenFlags(rawValue: 0x20)
}

public struct SFTPHandle: Sendable, Hashable {
    public var bytes: Data

    public init(bytes: Data) {
        self.bytes = bytes
    }
}

public enum SFTPFileType: Sendable, Hashable {
    case fifo
    case characterDevice
    case directory
    case blockDevice
    case regularFile
    case symbolicLink
    case socket
    case unknown
}

public struct SFTPExtendedAttribute: Sendable, Hashable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct SFTPAttributes: Sendable, Equatable {
    public var size: UInt64?
    public var userID: UInt32?
    public var groupID: UInt32?
    public var permissions: UInt32?
    public var accessedAt: UInt32?
    public var modifiedAt: UInt32?
    public var extended: [SFTPExtendedAttribute]

    public init(
        size: UInt64? = nil,
        userID: UInt32? = nil,
        groupID: UInt32? = nil,
        permissions: UInt32? = nil,
        accessedAt: UInt32? = nil,
        modifiedAt: UInt32? = nil,
        extended: [SFTPExtendedAttribute] = []
    ) {
        self.size = size
        self.userID = userID
        self.groupID = groupID
        self.permissions = permissions
        self.accessedAt = accessedAt
        self.modifiedAt = modifiedAt
        self.extended = extended
    }

    public var fileType: SFTPFileType? {
        guard let permissions else {
            return nil
        }
        switch permissions & 0o170000 {
        case 0o010000: return .fifo
        case 0o020000: return .characterDevice
        case 0o040000: return .directory
        case 0o060000: return .blockDevice
        case 0o100000: return .regularFile
        case 0o120000: return .symbolicLink
        case 0o140000: return .socket
        default: return .unknown
        }
    }

    public var isDirectory: Bool {
        fileType == .directory
    }

    public var isSymbolicLink: Bool {
        fileType == .symbolicLink
    }

    public var isRegularFile: Bool {
        fileType == .regularFile
    }
}

public struct SFTPEntry: Sendable, Equatable {
    public var name: SFTPPath
    public var longname: String
    public var attributes: SFTPAttributes

    public init(name: SFTPPath, longname: String, attributes: SFTPAttributes) {
        self.name = name
        self.longname = longname
        self.attributes = attributes
    }

    public init(filename: String, longname: String, attributes: SFTPAttributes) {
        self.init(name: SFTPPath(filename), longname: longname, attributes: attributes)
    }

    /// Display text. Use name to address the file.
    public var filename: String {
        name.string
    }
}

public struct SFTPStatVFS: Sendable, Equatable {
    public var blockSize: UInt64
    public var fragmentSize: UInt64
    public var blocks: UInt64
    public var blocksFree: UInt64
    public var blocksAvailable: UInt64
    public var files: UInt64
    public var filesFree: UInt64
    public var filesAvailable: UInt64
    public var fileSystemID: UInt64
    public var mountFlags: UInt64
    public var maxNameLength: UInt64

    public init(
        blockSize: UInt64,
        fragmentSize: UInt64,
        blocks: UInt64,
        blocksFree: UInt64,
        blocksAvailable: UInt64,
        files: UInt64,
        filesFree: UInt64,
        filesAvailable: UInt64,
        fileSystemID: UInt64,
        mountFlags: UInt64,
        maxNameLength: UInt64
    ) {
        self.blockSize = blockSize
        self.fragmentSize = fragmentSize
        self.blocks = blocks
        self.blocksFree = blocksFree
        self.blocksAvailable = blocksAvailable
        self.files = files
        self.filesFree = filesFree
        self.filesAvailable = filesAvailable
        self.fileSystemID = fileSystemID
        self.mountFlags = mountFlags
        self.maxNameLength = maxNameLength
    }
}
