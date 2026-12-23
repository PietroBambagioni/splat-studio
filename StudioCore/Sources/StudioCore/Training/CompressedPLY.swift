import Foundation
import simd

/// The compressed PLY of PlayCanvas, which SuperSplat opens: a quarter of a trainer's PLY, for 0.04-0.15 dB (see
/// `DECISIONS.md`). Splats go in groups of 256 neighbours; positions, scales and colors are fractions of the range they
/// have in the group, rotations take 32 bits, opacity and harmonics 8.
enum CompressedPLY {
    private static let groupSize = 256
    private static let bounds = ["x", "y", "z", "scale_x", "scale_y", "scale_z", "r", "g", "b"]
    private static let packed = ["packed_position", "packed_rotation", "packed_scale", "packed_color"]
    /// Degree-0 harmonic of a color c: (c - 0.5) / C0.
    private static let c0: Float = 0.28209479177387814

    /// A splat as the trainers write it: scales are logarithms, opacity a logit, the rotation is w, x, y, z.
    private struct Splat {
        var position = SIMD3<Float>(), scale = SIMD3<Float>(), color = SIMD3<Float>(), rotation = SIMD4<Float>(), opacity: Float = 0
    }

    // MARK: Header

    private struct Header {
        var comments: [Substring] = []
        var elements: [(name: Substring, count: Int, types: Set<Substring>, names: [Substring])] = []
        var length = 0

        /// Nil if `data` is not a binary PLY with as many bytes as the header says, all its properties 4 bytes wide except those of `sh`.
        init?(_ data: Data) {
            guard let end = data.prefix(1 << 16).firstRange(of: Data("end_header\n".utf8))?.upperBound,
                  let text = String(data: data[data.startIndex..<end], encoding: .utf8), text.hasPrefix("ply\nformat binary_little_endian 1.0\n")
            else { return nil }
            length = end - data.startIndex
            var size = length
            for line in text.split(separator: "\n") {
                let words = line.split(separator: " ")
                switch words[0] {
                case "comment": comments.append(line)
                case "element":
                    guard words.count == 3, let count = Int(words[2]), (0...data.count).contains(count) else { return nil }
                    elements.append((words[1], count, [], []))
                case "property":
                    guard words.count == 3, ["float", "uint", "uchar"].contains(words[1]), let i = elements.indices.last else { return nil }
                    elements[i].types.insert(words[1])
                    elements[i].names.append(words[2])
                    size += elements[i].count * (words[1] == "uchar" ? 1 : 4)
                default: break
                }
            }
            guard size == data.count else { return nil }
        }
    }

    // MARK: Encoding

    static func encode(_ ply: Data) throws -> Data {
        guard let header = Header(ply), header.elements.count == 1, let vertex = header.elements.first, vertex.name == "vertex", vertex.types == ["float"]
        else { throw RunArchiveError.unsupportedPLY }
        let width = vertex.names.count, count = vertex.count, rest = vertex.names.count { $0.hasPrefix("f_rest_") }
        let columns = Dictionary(vertex.names.enumerated().map { ($1, $0) }) { first, _ in first }
        func column(_ name: String) throws -> Int {
            guard let column = columns[Substring(name)] else { throw RunArchiveError.unsupportedPLY }
            return column
        }
        guard [0, 9, 24, 45].contains(rest) else { throw RunArchiveError.unsupportedPLY }
        let position = try ["x", "y", "z"].map(column), scale = try (0..<3).map { try column("scale_\($0)") }, color = try (0..<3).map { try column("f_dc_\($0)") }
        let rotation = try (0..<4).map { try column("rot_\($0)") }, opacity = try column("opacity"), harmonics = try (0..<rest).map { try column("f_rest_\($0)") }

        // The header ends anywhere: the copy is aligned.
        let rows = [Float](unsafeUninitializedCapacity: count * width) { buffer, filled in
            filled = ply.dropFirst(header.length).copyBytes(to: buffer) / 4
        }
        let order = try neighboursTogether((0..<count).map { i in SIMD3(rows[i * width + position[0]], rows[i * width + position[1]], rows[i * width + position[2]]) })

        let groups = (count + groupSize - 1) / groupSize
        var text = "ply\nformat binary_little_endian 1.0\n" + header.comments.map { "\($0)\n" }.joined() + "element chunk \(groups)\n"
        for part in 0..<3 {
            for end in ["min", "max"] { text += bounds[3 * part..<3 * part + 3].map { "property float \(end)_\($0)\n" }.joined() }
        }
        text += "element vertex \(count)\n" + packed.map { "property uint \($0)\n" }.joined()
        if rest > 0 { text += "element sh \(count)\n" + (0..<rest).map { "property uchar f_rest_\($0)\n" }.joined() }
        text += "end_header\n"

        var body = [UInt8](repeating: 0, count: groups * 72 + count * (16 + rest))
        rows.withUnsafeBufferPointer { rows in
            body.withUnsafeMutableBytes { body in
                nonisolated(unsafe) let rows = rows, body = body
                DispatchQueue.concurrentPerform(iterations: groups) { group in
                    let range = group * groupSize..<min((group + 1) * groupSize, count)
                    let splats = range.map { place in
                        let row = rows.baseAddress! + Int(order[place]) * width
                        for (k, column) in harmonics.enumerated() {
                            body[groups * 72 + count * 16 + place * rest + k] = UInt8(clamping: Int(((row[column] / 8 + 0.5) * 256).rounded(.down).clamped(0, 255)))
                        }
                        return Splat(
                            position: [row[position[0]], row[position[1]], row[position[2]]],
                            scale: simd_clamp([row[scale[0]], row[scale[1]], row[scale[2]]], .init(repeating: -20), .init(repeating: 20)),
                            color: [row[color[0]], row[color[1]], row[color[2]]] * c0 + 0.5,
                            rotation: [row[rotation[0]], row[rotation[1]], row[rotation[2]], row[rotation[3]]], opacity: row[opacity])
                    }
                    var offset = group * 72
                    func storeBounds(_ value: KeyPath<Splat, SIMD3<Float>>) -> (SIMD3<Float>, SIMD3<Float>) {
                        let low = splats.reduce(splats[0][keyPath: value]) { simd_min($0, $1[keyPath: value]) }
                        let high = splats.reduce(splats[0][keyPath: value]) { simd_max($0, $1[keyPath: value]) }
                        for end in [low, high] {
                            for k in 0..<3 { body.storeBytes(of: end[k], toByteOffset: offset, as: Float.self); offset += 4 }
                        }
                        return (low, high)
                    }
                    let positions = storeBounds(\.position), scales = storeBounds(\.scale), colors = storeBounds(\.color)
                    for (place, splat) in zip(range, splats) {
                        let p = fraction(splat.position, positions), s = fraction(splat.scale, scales), c = fraction(splat.color, colors)
                        let words = SIMD4(
                            unorm(p.x, 11) << 21 | unorm(p.y, 10) << 11 | unorm(p.z, 11), pack(splat.rotation),
                            unorm(s.x, 11) << 21 | unorm(s.y, 10) << 11 | unorm(s.z, 11),
                            unorm(c.x, 8) << 24 | unorm(c.y, 8) << 16 | unorm(c.z, 8) << 8 | unorm(1 / (1 + exp(-splat.opacity)), 8))
                        body.storeBytes(of: words, toByteOffset: groups * 72 + place * 16, as: SIMD4<UInt32>.self)
                    }
                }
            }
        }
        return Data(text.utf8) + body
    }

    /// The splats along a Morton curve, so that those of a group are near each other. With 21 bits an axis, a few splats
    /// hundreds of units away do not spoil the order of the others.
    private static func neighboursTogether(_ points: [SIMD3<Float>]) throws -> [UInt32] {
        guard let first = points.first else { return [] }
        var low = first, high = first
        for point in points {
            guard (point.x + point.y + point.z).isFinite else { throw RunArchiveError.unsupportedPLY }
            low = simd_min(low, point); high = simd_max(high, point)
        }
        let origin = SIMD3<Double>(low), size = simd_max(SIMD3<Double>(high) - origin, .init(repeating: 1e-9))
        func spread(_ value: Double) -> UInt64 {
            var x = UInt64(value)
            x = (x | x << 32) & 0x1f00000000ffff
            x = (x | x << 16) & 0x1f0000ff0000ff
            x = (x | x << 8) & 0x100f00f00f00f00f
            x = (x | x << 4) & 0x10c30c30c30c30c3
            return (x | x << 2) & 0x1249249249249249
        }
        var keys = points.enumerated().map { i, point in
            let cell = (SIMD3<Double>(point) - origin) / size * Double(1 << 21 - 1)
            return (key: spread(cell.x) | spread(cell.y) << 1 | spread(cell.z) << 2, splat: UInt32(i))
        }
        keys.sort { ($0.key, $0.splat) < ($1.key, $1.splat) }
        return keys.map(\.splat)
    }

    private static func fraction(_ value: SIMD3<Float>, _ range: (low: SIMD3<Float>, high: SIMD3<Float>)) -> SIMD3<Float> {
        let size = range.high - range.low
        return simd_clamp((value - range.low) / size.replacing(with: 1, where: size .< 1e-5), .zero, .one)
    }

    private static func unorm(_ value: Float, _ bits: UInt32) -> UInt32 {
        let top = Float(1 << bits - 1)
        return UInt32((value * top + 0.5).rounded(.down).clamped(0, top))
    }

    /// Which component is the largest, in 2 bits, and the other three in 10 bits each, with the largest made positive.
    private static func pack(_ rotation: SIMD4<Float>) -> UInt32 {
        let length = simd_length(rotation)
        var q = length > 0 ? rotation / length : [1, 0, 0, 0]
        var largest = 0
        for k in 1..<4 where abs(q[k]) > abs(q[largest]) { largest = k }
        if q[largest] < 0 { q = -q }
        var word = UInt32(largest)
        for k in 0..<4 where k != largest { word = word << 10 | unorm(q[k] * Float(0.5).squareRoot() + 0.5, 10) }
        return word
    }

    // MARK: Decoding

    /// The PLY of a trainer, without normals.
    static func decode(_ data: Data) throws -> Data {
        guard let header = Header(data), header.elements.count >= 2, header.elements[0].name == "chunk", header.elements[0].names.count == 18,
              header.elements[0].types == ["float"], header.elements[1].name == "vertex", header.elements[1].names.elementsEqual(packed.map { Substring($0) }),
              header.elements[1].types == ["uint"], header.elements[0].count == (header.elements[1].count + groupSize - 1) / groupSize
        else { throw RunArchiveError.damaged }
        let groups = header.elements[0].count, count = header.elements[1].count, rest = header.elements.count > 2 ? header.elements[2].names.count : 0
        guard rest == 0 || header.elements[2].name == "sh" && header.elements[2].types == ["uchar"] && header.elements[2].count == count && [9, 24, 45].contains(rest)
        else { throw RunArchiveError.damaged }

        let names = ["x", "y", "z"] + (0..<3).map { "f_dc_\($0)" } + (0..<rest).map { "f_rest_\($0)" } + ["opacity"]
            + (0..<3).map { "scale_\($0)" } + (0..<4).map { "rot_\($0)" }
        let text = "ply\nformat binary_little_endian 1.0\n" + header.comments.map { "\($0)\n" }.joined() + "element vertex \(count)\n"
            + names.map { "property float \($0)\n" }.joined() + "end_header\n"
        let width = names.count
        var rows = [Float](repeating: 0, count: count * width)
        data.dropFirst(header.length).withUnsafeBytes { body in
            rows.withUnsafeMutableBufferPointer { rows in
                nonisolated(unsafe) let rows = rows, body = body
                DispatchQueue.concurrentPerform(iterations: groups) { group in
                    func bound(_ k: Int) -> SIMD3<Float> {
                        func value(_ i: Int) -> Float { body.loadUnaligned(fromByteOffset: group * 72 + (3 * k + i) * 4, as: Float.self) }
                        return [value(0), value(1), value(2)]
                    }
                    let range = (0..<6).map(bound)
                    for place in group * groupSize..<min((group + 1) * groupSize, count) {
                        let words = body.loadUnaligned(fromByteOffset: groups * 72 + place * 16, as: SIMD4<UInt32>.self), row = rows.baseAddress! + place * width
                        func three(_ word: UInt32) -> SIMD3<Float> { [part(word >> 21, 11), part(word >> 11, 10), part(word, 11)] }
                        let color = SIMD3(part(words.w >> 24, 8), part(words.w >> 16, 8), part(words.w >> 8, 8))
                        let position = simd_mix(range[0], range[1], three(words.x)), scale = simd_mix(range[2], range[3], three(words.z))
                        let harmonic = (simd_mix(range[4], range[5], color) - 0.5) / c0, rotation = unpackRotation(words.y)
                        // The ends stand for all that rounds to them: a logit of 0 or 1 would be infinite.
                        let opacity = part(words.w, 8).clamped(0.25 / 255, 254.75 / 255)
                        for k in 0..<3 { row[k] = position[k]; row[3 + k] = harmonic[k]; row[7 + rest + k] = scale[k] }
                        for k in 0..<rest {
                            let byte = body[groups * 72 + count * 16 + place * rest + k]
                            row[6 + k] = ((byte == 0 ? 0 : byte == 255 ? 1 : (Float(byte) + 0.5) / 256) - 0.5) * 8
                        }
                        row[6 + rest] = log(opacity / (1 - opacity))
                        for k in 0..<4 { row[10 + rest + k] = rotation[k] }
                    }
                }
            }
        }
        return Data(text.utf8) + rows.withUnsafeBytes { Data($0) }
    }

    /// The lowest `bits` of `word` as a fraction of their largest value.
    private static func part(_ word: UInt32, _ bits: UInt32) -> Float {
        let top: UInt32 = 1 << bits - 1
        return Float(word & top) / Float(top)
    }

    private static func unpackRotation(_ word: UInt32) -> SIMD4<Float> {
        let others = (SIMD3(part(word >> 20, 10), part(word >> 10, 10), part(word, 10)) - 0.5) * Float(2).squareRoot()
        var rotation = SIMD4<Float>(), next = 0
        let largest = Int(word >> 30)
        for k in 0..<4 where k != largest { rotation[k] = others[next]; next += 1 }
        rotation[largest] = max(0, 1 - simd_length_squared(others)).squareRoot()
        return rotation
    }
}

private extension Float {
    /// Not a number becomes the lower limit.
    func clamped(_ low: Float, _ high: Float) -> Float { self > low ? Swift.min(self, high) : low }
}
