import Foundation

/// Byte channel carrying SFTP packets. The SSH package supplies this by
/// starting the sftp subsystem; tests supply a process running sftp-server.
public protocol SFTPChannel: Sendable {
    /// Next chunk of bytes, suspending while none is available. Returns nil
    /// at end of stream. At most one concurrent reader.
    func read() async throws -> Data?

    /// Writes every byte before returning. Concurrent calls are serialized
    /// by the client, so implementations need no write lock.
    func write(_ data: Data) async throws

    func close() async
}
