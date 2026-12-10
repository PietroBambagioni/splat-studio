import Foundation
import SQLite3

public enum ColmapDatabaseError: Error, Equatable, LocalizedError {
    case sqlite(String)
    case unsupportedDescriptors(imageID: Int64, type: Int64, columns: Int64)
    case corruptDescriptors(imageID: Int64)

    public var errorDescription: String? {
        switch self {
        case .sqlite(let message): "COLMAP database: \(message)"
        case .unsupportedDescriptors(let id, let type, let columns):
            "Image \(id) has descriptors of type \(type) with \(columns) columns; only uint8 SIFT (128) is supported."
        case .corruptDescriptors(let id): "The descriptors of image \(id) are shorter than their size says."
        }
    }
}

/// The parts of a COLMAP 4.2.1 `database.db` the GPU matcher needs: SIFT descriptors in, raw
/// matches out. Schema from `colmap/scene/database_sqlite.cc`.
final class ColmapDatabase {
    struct Descriptors: Sendable {
        let imageID: Int64
        let name: String
        /// Row-major, `count` × 128.
        let values: [UInt8]
        var count: Int { values.count / ColmapDatabase.siftDimension }
    }

    static let siftDimension = 128
    /// `descriptors.type` of uint8 SIFT in COLMAP 4.x.
    static let siftType: Int64 = 0
    /// `pair_id = id1 * maxImageID + id2` with `id1 < id2`.
    static let maxImageID: Int64 = 2_147_483_647

    private var handle: OpaquePointer?

    init(at url: URL) throws {
        guard sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw ColmapDatabaseError.sqlite(message)
        }
    }

    deinit {
        sqlite3_close(handle)
    }

    static func pairID(_ a: Int64, _ b: Int64) -> Int64 {
        min(a, b) * maxImageID + max(a, b)
    }

    /// Every image with its descriptors, by image id. Images without descriptors have none.
    func descriptors() throws -> [Descriptors] {
        let sql = """
            SELECT i.image_id, i.name, d.type, d.rows, d.cols, d.data
            FROM images i LEFT JOIN descriptors d ON d.image_id = i.image_id ORDER BY i.image_id
            """
        return try query(sql) { statement in
            let id = sqlite3_column_int64(statement, 0)
            let name = String(cString: sqlite3_column_text(statement, 1))
            let rows = sqlite3_column_int64(statement, 3)
            guard rows > 0 else { return Descriptors(imageID: id, name: name, values: []) }
            let type = sqlite3_column_int64(statement, 2)
            let columns = sqlite3_column_int64(statement, 4)
            guard type == Self.siftType, columns == Self.siftDimension else {
                throw ColmapDatabaseError.unsupportedDescriptors(imageID: id, type: type, columns: columns)
            }
            let length = Int(rows) * Self.siftDimension
            guard Int(sqlite3_column_bytes(statement, 5)) >= length, let blob = sqlite3_column_blob(statement, 5) else {
                throw ColmapDatabaseError.corruptDescriptors(imageID: id)
            }
            return Descriptors(imageID: id, name: name, values: Array(UnsafeRawBufferPointer(start: blob, count: length)))
        }
    }

    /// Raw matches by pair id, as (index in the image with the smaller id, index in the other).
    func matches() throws -> [Int64: [SIMD2<UInt32>]] {
        let rows = try query("SELECT pair_id, rows, data FROM matches") { statement -> (Int64, [SIMD2<UInt32>]) in
            let count = Int(sqlite3_column_int64(statement, 1))
            guard count > 0, let blob = sqlite3_column_blob(statement, 2),
                  Int(sqlite3_column_bytes(statement, 2)) >= count * 8
            else { return (sqlite3_column_int64(statement, 0), []) }
            let values = UnsafeRawBufferPointer(start: blob, count: count * 8).bindMemory(to: UInt32.self)
            return (sqlite3_column_int64(statement, 0), (0..<count).map { SIMD2(values[2 * $0], values[2 * $0 + 1]) })
        }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }

    func matchCount() throws -> Int {
        try query("SELECT count(*) FROM matches") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    /// Writes raw matches as COLMAP stores them: `rows` × 2 uint32 (index in the image with the
    /// smaller id, index in the other). Replaces an existing row for the same pair.
    func writeMatches(_ matches: [(a: Int64, b: Int64, pairs: [SIMD2<UInt32>])]) throws {
        try execute("BEGIN")
        do {
            let statement = try prepare("INSERT OR REPLACE INTO matches (pair_id, rows, cols, data) VALUES (?, ?, 2, ?)")
            defer { sqlite3_finalize(statement) }
            for (a, b, pairs) in matches {
                let ordered = a < b ? pairs : pairs.map { SIMD2($0.y, $0.x) }
                sqlite3_reset(statement)
                sqlite3_bind_int64(statement, 1, Self.pairID(a, b))
                sqlite3_bind_int64(statement, 2, Int64(ordered.count))
                let bound = ordered.withUnsafeBytes {
                    sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func query<T>(_ sql: String, row: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var results: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: results.append(try row(statement))
            case SQLITE_DONE: return results
            default: throw lastError()
            }
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastError() }
        return statement
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func lastError() -> ColmapDatabaseError {
        .sqlite(String(cString: sqlite3_errmsg(handle)))
    }
}
