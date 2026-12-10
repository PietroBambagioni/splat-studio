import Foundation
import Metal
import MetalSplatter
import SplatIO

/// A trained splat file, as Brush exports it, loaded for `SplatRenderer`.
public enum Snapshot {
    /// Reads `url` (any SH degree) into a chunk. Brush writes positions in COLMAP's world frame,
    /// so the chunk overlays the sparse model with no transform.
    public static func load(_ url: URL, device: MTLDevice) async throws -> SplatChunk {
        let points = try await AutodetectSceneReader(url).readAll()
        return try SplatChunk(device: device, from: points)
    }
}
