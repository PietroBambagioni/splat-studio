import Foundation
import Metal
import MetalSplatter
import SplatIO
import StudioCore

public enum SnapshotError: Error, Equatable, LocalizedError {
    /// The file is shorter (still being written) or longer than its header says.
    case unexpectedSize(expected: Int, actual: Int)
    /// Not a binary PLY with fixed-size properties, the only kind Brush writes.
    case unsupportedFormat

    public var errorDescription: String? {
        switch self {
        case let .unexpectedSize(expected, actual): "The snapshot has \(actual) bytes instead of \(expected)."
        case .unsupportedFormat: "The snapshot is not a binary PLY as Brush writes them."
        }
    }
}

public enum Snapshot {
    /// Loads a PLY snapshot written by Brush.
    ///
    /// The bytes are read first and their size checked against the header: Brush writes snapshots
    /// in place, and SplatIO at 464eb37 never returns from a PLY that ends early or runs long (the
    /// error of its element stream is lost in an unstructured task).
    public static func load(_ url: URL, device: MTLDevice) async throws -> SplatChunk {
        let data = try Data(contentsOf: url)
        guard let expected = PLYHeader(data)?.fileSize else { throw SnapshotError.unsupportedFormat }
        guard data.count == expected else { throw SnapshotError.unexpectedSize(expected: expected, actual: data.count) }
        let points = try await SplatPLYSceneReader(data).readAll()
        return try SplatChunk(device: device, from: points)
    }
}
