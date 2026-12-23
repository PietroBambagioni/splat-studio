import AppleArchive
import Foundation
import System

public enum RunArchiveError: Error, Equatable, LocalizedError {
    /// The trainer is still writing the snapshots.
    case running
    case noSplats
    case noArchive
    case unsupportedPLY
    /// The archive cannot be read, or does not hold what was put into it.
    case damaged

    public var errorDescription: String? {
        switch self {
        case .running: "The run is still training."
        case .noSplats: "The run has no splats to archive."
        case .noArchive: "The run has no archive to restore."
        case .unsupportedPLY: "The splats are not a complete PLY of a trainer, so they were left as they are."
        case .damaged: "The archive is damaged: its splats cannot be read back."
        }
    }
}

/// The archive of a run: `runs/<id>/<id>.aar`, an Apple Archive that macOS opens, with a folder that has the files of the
/// run and its last splats as a compressed PLY. It takes the place of the snapshots, and is 6-8 times smaller.
extension TrainingRun {
    private static func archiveURL(of folder: URL) -> URL { folder.appending(path: "\(folder.lastPathComponent).aar") }

    /// The archive of a run whose splats are only there. Snapshots next to an archive come first: archiving was interrupted.
    public static func archive(in folder: URL) -> URL? {
        let url = archiveURL(of: folder)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)), (try? exports(in: folder).isEmpty) == true else { return nil }
        return url
    }

    /// Puts the last snapshot of a run into its archive, reads it back, and deletes the snapshots. If anything fails they stay.
    @concurrent public static func archive(_ folder: URL) async throws {
        let files = FileManager.default, id = folder.lastPathComponent, exports = try exports(in: folder)
        let run = try ProjectStore.decoder().decode(TrainingRun.self, from: Data(contentsOf: folder.appending(path: fileName)))
        guard run.status != .running else { throw RunArchiveError.running }
        guard let last = exports.last else { throw RunArchiveError.noSplats }
        let archive = archiveURL(of: folder), work = try workFolder(in: folder)
        defer { try? files.removeItem(at: work) }

        let content = work.appending(path: "content"), inside = content.appending(path: id), splats = "\(last.url.deletingPathExtension().lastPathComponent).compressed.ply"
        try files.createDirectory(at: inside, withIntermediateDirectories: true)
        for name in try files.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        where !name.hasPrefix(".") && name != archive.lastPathComponent && !exports.contains(where: { $0.url.lastPathComponent == name }) {
            try files.copyItem(at: folder.appending(path: name), to: inside.appending(path: name))
        }
        let packed = try CompressedPLY.encode(Data(contentsOf: last.url, options: .alwaysMapped))
        try packed.write(to: inside.appending(path: splats))
        let written = work.appending(path: archive.lastPathComponent), back = work.appending(path: "back")
        try write(content, to: written)
        try extract(written, to: back)
        guard try Data(contentsOf: back.appending(path: id).appending(path: splats), options: .alwaysMapped) == packed else { throw RunArchiveError.damaged }
        _ = try CompressedPLY.decode(packed)

        if files.fileExists(atPath: archive.path(percentEncoded: false)) { try files.removeItem(at: archive) }
        try files.moveItem(at: written, to: archive)
        for export in exports { try files.removeItem(at: export.url) }
    }

    /// Writes the splats of the archive as a PLY again, and deletes the archive.
    @concurrent public static func restore(_ folder: URL) async throws {
        guard let archive = archive(in: folder) else { throw RunArchiveError.noArchive }
        let files = FileManager.default, work = try workFolder(in: folder)
        defer { try? files.removeItem(at: work) }
        try extract(archive, to: work)
        let inside = work.appending(path: folder.lastPathComponent), suffix = ".compressed.ply"
        guard let name = try? files.contentsOfDirectory(atPath: inside.path(percentEncoded: false)).first(where: { $0.hasSuffix(suffix) })
        else { throw RunArchiveError.damaged }
        let ply = "\(name.dropLast(suffix.count)).ply", written = work.appending(path: ply)
        try CompressedPLY.decode(Data(contentsOf: inside.appending(path: name))).write(to: written)
        try files.moveItem(at: written, to: folder.appending(path: ply))
        try files.removeItem(at: archive)
    }

    /// In the run's folder, so that moving a finished file out of it is one step; hidden, and emptied if a crash left it.
    private static func workFolder(in folder: URL) throws -> URL {
        let work = folder.appending(path: ".archiving")
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        return work
    }

    private static func write(_ directory: URL, to archive: URL) throws {
        guard let file = ArchiveByteStream.fileStream(
            path: FilePath(archive.path(percentEncoded: false)), mode: .writeOnly, options: [.create, .truncate], permissions: [.ownerReadWrite, .groupRead, .otherRead]),
            let compressed = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file), let entries = ArchiveStream.encodeStream(writingTo: compressed)
        else { throw CocoaError(.fileWriteUnknown) }
        // Closing writes what is left, from the inside out.
        try entries.writeDirectoryContents(archiveFrom: FilePath(directory.path(percentEncoded: false)), keySet: .init("TYP,PAT,DAT,MOD,MTM")!)
        try entries.close()
        try compressed.close()
        try file.close()
    }

    private static func extract(_ archive: URL, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path(percentEncoded: false)), mode: .readOnly, options: [], permissions: []),
                  let data = ArchiveByteStream.decompressionStream(readingFrom: file), let entries = ArchiveStream.decodeStream(readingFrom: data),
                  let output = ArchiveStream.extractStream(extractingTo: FilePath(directory.path(percentEncoded: false)))
            else { throw RunArchiveError.damaged }
            defer { try? entries.close(); try? data.close(); try? file.close() }
            _ = try ArchiveStream.process(readingFrom: entries, writingTo: output)
            try output.close()
        } catch { throw RunArchiveError.damaged }
    }
}
