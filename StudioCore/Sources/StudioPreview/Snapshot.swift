import Foundation
import Metal
import MetalSplatter
import SplatIO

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
        let expected = try expectedSize(of: data)
        guard data.count == expected else { throw SnapshotError.unexpectedSize(expected: expected, actual: data.count) }
        let points = try await SplatPLYSceneReader(data).readAll()
        return try SplatChunk(device: device, from: points)
    }

    /// Header length plus, for each element, its count times the size of its properties.
    static func expectedSize(of data: Data) throws -> Int {
        let end = Data("end_header\n".utf8)
        guard let headerEnd = data.prefix(1 << 16).firstRange(of: end)?.upperBound,
              let header = String(data: data[..<headerEnd], encoding: .ascii)
        else { throw SnapshotError.unsupportedFormat }

        var size = headerEnd
        var count = 0
        var isBinary = false
        for line in header.split(separator: "\n") {
            let words = line.split(separator: " ")
            switch words.first {
            case "format":
                isBinary = words.count > 1 && words[1] == "binary_little_endian"
            case "element":
                guard words.count == 3, let value = Int(words[2]), value >= 0 else { throw SnapshotError.unsupportedFormat }
                count = value
            case "property":
                guard words.count == 3, let width = byteWidths[String(words[1])] else { throw SnapshotError.unsupportedFormat }
                size += count * width
            default:
                break
            }
        }
        guard isBinary else { throw SnapshotError.unsupportedFormat }
        return size
    }

    /// Fixed-size PLY property types; lists have no fixed size.
    private static let byteWidths = [
        "char": 1, "uchar": 1, "int8": 1, "uint8": 1, "short": 2, "ushort": 2, "int16": 2, "uint16": 2,
        "int": 4, "uint": 4, "int32": 4, "uint32": 4, "float": 4, "float32": 4, "double": 8, "float64": 8,
    ]
}
