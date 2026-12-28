import Foundation

/// The header of a binary PLY: what the trainers and SuperSplat write.
package struct PLYHeader {
    package struct Element {
        package var name: Substring
        package var count: Int
        /// The types among the properties.
        package var types: Set<Substring> = []
        /// The names of the properties, in order.
        package var names: [Substring] = []
    }

    /// The header is looked for in this many bytes.
    package static let longest = 1 << 16
    private static let widths: [Substring: Int] = [
        "char": 1, "uchar": 1, "int8": 1, "uint8": 1, "short": 2, "ushort": 2, "int16": 2, "uint16": 2,
        "int": 4, "uint": 4, "int32": 4, "uint32": 4, "float": 4, "float32": 4, "double": 8, "float64": 8,
    ]

    /// Whole lines.
    package private(set) var comments: [Substring] = []
    package private(set) var elements: [Element] = []
    /// Bytes of the header.
    package private(set) var length: Int
    /// Bytes of the file, header included, if it is whole.
    package private(set) var fileSize: Int

    /// Nil if `data`, a file or its start, has no header of a binary little-endian PLY. Lists are refused:
    /// they have no fixed size.
    package init?(_ data: Data) {
        guard let end = data.prefix(Self.longest).firstRange(of: Data("end_header\n".utf8))?.upperBound,
              let text = String(data: data[data.startIndex..<end], encoding: .utf8),
              text.hasPrefix("ply\nformat binary_little_endian 1.0\n")
        else { return nil }
        length = end - data.startIndex
        fileSize = length
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ")
            switch words.first {
            case "comment": comments.append(line)
            case "element":
                // No file has more: the size below cannot overflow.
                guard words.count == 3, let count = Int(words[2]), (0...1 << 40).contains(count) else { return nil }
                elements.append(Element(name: words[1], count: count))
            case "property":
                guard words.count == 3, let width = Self.widths[words[1]], let last = elements.indices.last else { return nil }
                elements[last].types.insert(words[1])
                elements[last].names.append(words[2])
                fileSize += elements[last].count * width
            default: break
            }
        }
    }
}
