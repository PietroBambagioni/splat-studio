import CryptoKit
import Foundation

/// SHA-256 digests, as lowercase hex, of values and files.
enum Fingerprint {
    /// Digest of the value's canonical JSON (sorted keys), so equal values always match.
    static func of(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return hex(SHA256.hash(data: try encoder.encode(value)))
    }

    /// Digest of a file's contents, read in chunks so large videos are never held in memory.
    static func ofFile(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
