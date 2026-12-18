# Termos backup

A `.termosbackup` file contains an encrypted snapshot of the library and portable
app settings. Restore keeps record IDs and relationships. Credentials are optional.
SSH host keys are saved for endpoints in the library. The AI token, logs, transfer
history, window state, Keychain references and route interface bindings are excluded.

## File format 1

| Offset | Bytes | Field |
| --- | ---: | --- |
| 0 | 8 | ASCII `TERMOSBK` |
| 8 | 2 | Format version |
| 10 | 1 | Password KDF ID, 1 for PBKDF2-HMAC-SHA256 |
| 11 | 1 | AEAD ID, 1 for AES-256-GCM |
| 12 | 4 | PBKDF2 iteration count |
| 16 | 8 | Ciphertext length |
| 24 | 16 | Random PBKDF2 salt |
| 40 | 12 | Random AES-GCM nonce |
| 52 | Variable | Ciphertext |
| After ciphertext | 16 | AES-GCM tag |
| After tag | 32 | SHA-256 of all preceding bytes |

Integers are unsigned and big-endian. AES-GCM authenticates bytes 0 through 51.
The payload is UTF-8 JSON encoded with Foundation Codable. Dates use seconds
relative to Apple's reference date. Passwords use their UTF-8 bytes as entered.
CommonCrypto PBKDF2 derives 32 bytes at 600,000 iterations. The reader accepts up
to 3,000,000 iterations and 16 MiB of ciphertext. It checks length and checksum
before running the KDF. If the checksum is recomputed after tampering, a tag failure
and a wrong password produce the same error.

## Integration

Use `BackupService` with `LiveLibraryArchiveRepository`, the identity secret store
and `OpenSSHBackupHostKeyStore` pointed at the OpenSSH state directory. The caller
bounds the file read with `maximumFileSize` and writes only the encrypted data
returned by `export`. `inspect` returns previews for both modes. The inspection
holds the decrypted records in memory, so keep it only through the restore flow.

`apply` requires a current preview on the same service. The add-only mode leaves
existing records and app settings in place. Replace mode returns settings to apply
after successful restore. Credential-free replacement preserves an existing secret
of the same identity kind. The result lists restored password and key identities
that need a credential. SSH pins are merged by endpoint and algorithm. Existing
matches are kept in add-only mode. A busy trust store can be retried.

Imported forwards retain their saved enabled and auto-start settings. Restore only
writes records. App integration must refresh the library without starting forwards
or routes as a side effect. Imported routes are disabled and must be bound to a
local interface before activation when their route type requires one.

SwiftData writes the library in one save. Credential writes use fresh references
and are removed on failure. Old references are retired in the library save and
removed by the existing orphan reconciliation. A Keychain rollback failure is
reported separately. Reconciliation can remove staged orphans after a process
interruption. SwiftData, Keychain and the host-key file have no common durable
transaction.
