import Foundation
import simd

/// One splat of a test PLY. Scales are in log space and opacity is a logit, as Brush writes them.
struct TestSplat {
    var position: SIMD3<Float>
    /// Linear RGB 0-1; stored as the degree-0 SH coefficient.
    var color: SIMD3<Float> = [1, 1, 1]
    var logScale: SIMD3<Float> = [-3, -3, -3]
    var opacityLogit: Float = 4
    /// w, x, y, z.
    var rotation: SIMD4<Float> = [1, 0, 0, 0]
}

/// Writes `splats` as a binary PLY with Brush's property order, and `shDegree` sets of zero
/// higher-order coefficients.
func writeSplatPLY(_ splats: [TestSplat], shDegree: Int, to url: URL) throws {
    let restCount = [0, 9, 24, 45][shDegree]
    var header = """
        ply
        format binary_little_endian 1.0
        comment Exported from Brush
        element vertex \(splats.count)

        """
    let names = ["x", "y", "z", "scale_0", "scale_1", "scale_2", "opacity", "rot_0", "rot_1", "rot_2", "rot_3",
                 "f_dc_0", "f_dc_1", "f_dc_2"] + (0..<restCount).map { "f_rest_\($0)" }
    for name in names { header += "property float \(name)\n" }
    header += "end_header\n"

    // Degree-0 SH coefficient for a color c: (c - 0.5) / C0.
    let c0: Float = 0.28209479177387814
    var values: [Float] = []
    values.reserveCapacity(splats.count * names.count)
    for splat in splats {
        let dc = (splat.color - 0.5) / c0
        values += [splat.position.x, splat.position.y, splat.position.z,
                   splat.logScale.x, splat.logScale.y, splat.logScale.z, splat.opacityLogit,
                   splat.rotation.x, splat.rotation.y, splat.rotation.z, splat.rotation.w,
                   dc.x, dc.y, dc.z]
        values += Array(repeating: 0, count: restCount)
    }
    var data = Data(header.utf8)
    values.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress, count: $0.count)) }
    try data.write(to: url)
}
