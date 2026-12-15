import Darwin

public enum InterfaceName {
    /// `IFNAMSIZ` minus the terminating zero.
    public static let maxLength = 15

    /// Lowercase letters followed by letters or digits, as BSD interface names are. Loopback
    /// interfaces are not valid route targets.
    public static func isValid(_ name: some StringProtocol) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...maxLength).contains(bytes.count), (0x61...0x7a).contains(bytes[0]) else { return false }
        guard bytes.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) }) else { return false }
        return !name.hasPrefix("lo")
    }

    /// True when the system has an interface of that name now.
    public static func exists(_ name: String) -> Bool {
        isValid(name) && if_nametoindex(name) != 0
    }
}
