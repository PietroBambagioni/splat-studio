import Foundation

public enum EditError: Error, Equatable, LocalizedError {
    case notAPLY

    public var errorDescription: String? {
        switch self {
        case .notAPLY: "The editor's export is not a PLY file."
        }
    }
}

/// A splat file saved from the editor: `edits/<id>.ply`, described by `edits/<id>.json`. The id
/// is the save time, `yyyyMMdd-HHmmss`, with `-2`, `-3`… for saves in the same second.
public struct EditRecord: Codable, Equatable, Sendable {
    public static let directory = "edits"

    /// What was open in the editor.
    public enum Source: Codable, Equatable, Hashable, Sendable {
        /// An export of a training run: its folder in `runs/` and the step.
        case run(folder: String, step: Int)
        /// An earlier edit.
        case edit(id: String)
    }

    public var source: Source
    public var splatCount: Int
    public var savedAt: Date
}

extension ProjectStore {
    /// Moves `file`, a PLY the editor exported, into `edits/` and records `source`. Returns the id.
    public func saveEdit(_ file: URL, source: EditRecord.Source) throws -> String {
        let count = try Self.vertexCount(of: file)
        let directory = root.appending(path: EditRecord.directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let savedAt = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = formatter.string(from: savedAt)
        var attempt = 1
        while true {
            let id = attempt == 1 ? name : "\(name)-\(attempt)"
            do {
                // Moving claims the id: it fails if the file exists.
                try FileManager.default.moveItem(at: file, to: directory.appending(path: "\(id).ply"))
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                attempt += 1
                continue
            }
            let record = EditRecord(source: source, splatCount: count, savedAt: savedAt)
            try Self.encoder().encode(record).write(to: directory.appending(path: "\(id).json"), options: .atomic)
            return id
        }
    }

    /// The saved edits, newest first. Edits without a readable record are skipped.
    public nonisolated func edits() throws -> [(id: String, file: URL, record: EditRecord)] {
        let directory = root.appending(path: EditRecord.directory)
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
            .filter { $0.hasSuffix(".json") }
            .compactMap { name -> (id: String, file: URL, record: EditRecord)? in
                let id = String(name.dropLast(".json".count))
                let file = directory.appending(path: "\(id).ply")
                guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)),
                      let data = try? Data(contentsOf: directory.appending(path: name)),
                      let record = try? Self.decoder().decode(EditRecord.self, from: data)
                else { return nil }
                return (id, file, record)
            }
            .sorted { ($0.record.savedAt, $0.id) > ($1.record.savedAt, $1.id) }
    }

    /// The vertex count in a PLY header.
    private static func vertexCount(of file: URL) throws -> Int {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 1 << 16) ?? Data()
        guard head.starts(with: Data("ply\n".utf8)),
              let end = head.firstRange(of: Data("end_header\n".utf8)),
              let header = String(data: head[..<end.lowerBound], encoding: .ascii),
              let match = header.firstMatch(of: /\nelement vertex (\d+)\n/), let count = Int(match.1)
        else { throw EditError.notAPLY }
        return count
    }
}
