import Foundation

public enum ColmapModelError: Error, Equatable, LocalizedError {
    case missingFile(String)
    case truncated(String)
    case unsupportedCameraModel(Int32)
    case invalidName(String)

    public var errorDescription: String? {
        switch self {
        case .missingFile(let name): "The COLMAP model has no \(name)."
        case .truncated(let name): "\(name) ends before the data it announces."
        case .unsupportedCameraModel(let id): "Camera model \(id) is not a perspective model."
        case .invalidName(let name): "An image name in \(name) is not valid UTF-8."
        }
    }
}

/// A COLMAP sparse model read from `cameras.bin`, `images.bin` and `points3D.bin`.
///
/// COLMAP 4.2.1 writes these three files in the same layout as 3.x (`reconstruction_io_binary.cc`);
/// rigs and frames go to separate files, not read here. Per-image 2D points and per-point tracks
/// are reduced to counts.
public struct ColmapModel: Sendable {
    /// Perspective camera models with their COLMAP ids.
    public enum CameraModel: Int32, Sendable, CaseIterable {
        case simplePinhole = 0, pinhole, simpleRadial, radial, openCV, openCVFisheye, fullOpenCV, fov
        case simpleRadialFisheye, radialFisheye, thinPrismFisheye, radTanThinPrismFisheye
        case simpleDivision, division, simpleFisheye, fisheye, eucm

        /// Focal lengths, principal point and distortion parameters, as in COLMAP's `models.h`.
        public var parameterCount: Int {
            switch self {
            case .simplePinhole, .simpleFisheye: 3
            case .pinhole, .simpleRadial, .simpleRadialFisheye, .simpleDivision, .fisheye: 4
            case .radial, .fov, .radialFisheye, .division: 5
            case .eucm: 6
            case .openCV, .openCVFisheye: 8
            case .fullOpenCV, .thinPrismFisheye: 12
            case .radTanThinPrismFisheye: 16
            }
        }
    }

    public struct Camera: Sendable, Equatable {
        public var id: UInt32
        public var model: CameraModel
        public var width: Int
        public var height: Int
        public var parameters: [Double]
    }

    public struct Image: Sendable, Equatable {
        public var id: UInt32
        /// Rotation from world to camera as a unit quaternion (w, x, y, z).
        public var rotation: SIMD4<Double>
        /// Translation from world to camera.
        public var translation: SIMD3<Double>
        public var cameraID: UInt32
        public var name: String
        public var keypointCount: Int
        /// Keypoints that are observations of a 3D point.
        public var observationCount: Int
    }

    public struct Point: Sendable, Equatable {
        public var position: SIMD3<Double>
        public var color: SIMD3<UInt8>
        /// Mean reprojection error in pixels, -1 if never computed.
        public var error: Double
        public var trackLength: Int
    }

    public var cameras: [Camera]
    public var images: [Image]
    public var points: [Point]

    public init(cameras: [Camera], images: [Image], points: [Point]) {
        self.cameras = cameras
        self.images = images
        self.points = points
    }

    /// Mean over points of their reprojection error, as COLMAP's `model_analyzer` reports it.
    public var meanReprojectionError: Double {
        let errors = points.lazy.map(\.error).filter { $0 != -1 }
        let count = errors.count
        return count == 0 ? 0 : errors.reduce(0, +) / Double(count)
    }

    public static func read(from directory: URL) throws -> ColmapModel {
        func data(_ name: String) throws -> Data {
            let url = directory.appending(path: name)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw ColmapModelError.missingFile(name)
            }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        return ColmapModel(
            cameras: try readCameras(data("cameras.bin")),
            images: try readImages(data("images.bin")),
            points: try readPoints(data("points3D.bin")))
    }

    static func readCameras(_ data: Data) throws -> [Camera] {
        var reader = BinaryReader(data: data, file: "cameras.bin")
        return try (0..<reader.count()).map { _ in
            let id: UInt32 = try reader.read()
            let modelID: Int32 = try reader.read()
            guard let model = CameraModel(rawValue: modelID) else {
                throw ColmapModelError.unsupportedCameraModel(modelID)
            }
            let width = Int(try reader.read() as UInt64)
            let height = Int(try reader.read() as UInt64)
            let parameters: [Double] = try (0..<model.parameterCount).map { _ in try reader.read() }
            return Camera(id: id, model: model, width: width, height: height, parameters: parameters)
        }
    }

    static func readImages(_ data: Data) throws -> [Image] {
        var reader = BinaryReader(data: data, file: "images.bin")
        return try (0..<reader.count()).map { _ in
            let id: UInt32 = try reader.read()
            let rotation = SIMD4<Double>(try reader.read(), try reader.read(), try reader.read(), try reader.read())
            let translation = SIMD3<Double>(try reader.read(), try reader.read(), try reader.read())
            let cameraID: UInt32 = try reader.read()
            let name = try reader.string()
            // Each keypoint: x, y (Float64) and the id of its 3D point (UInt64, all ones if none).
            let keypointCount = try reader.count()
            var observations = 0
            for _ in 0..<keypointCount {
                try reader.skip(16)
                if try reader.read() as UInt64 != .max { observations += 1 }
            }
            return Image(
                id: id, rotation: rotation, translation: translation, cameraID: cameraID, name: name,
                keypointCount: keypointCount, observationCount: observations)
        }
    }

    static func readPoints(_ data: Data) throws -> [Point] {
        var reader = BinaryReader(data: data, file: "points3D.bin")
        return try (0..<reader.count()).map { _ in
            try reader.skip(8)  // point id
            let position = SIMD3<Double>(try reader.read(), try reader.read(), try reader.read())
            let color = SIMD3<UInt8>(try reader.read(), try reader.read(), try reader.read())
            let error: Double = try reader.read()
            let trackLength = try reader.count()
            try reader.skip(trackLength * 8)  // image id and keypoint index, UInt32 each
            return Point(position: position, color: color, error: error, trackLength: trackLength)
        }
    }
}

/// Little-endian reader with bounds checks: a truncated or corrupt file throws instead of trapping.
private struct BinaryReader {
    let data: Data
    let file: String
    private var offset: Int

    init(data: Data, file: String) {
        self.data = data
        self.file = file
        offset = data.startIndex
    }

    mutating func read<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard data.endIndex - offset >= size else { throw ColmapModelError.truncated(file) }
        defer { offset += size }
        return T(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset - data.startIndex, as: T.self) })
    }

    mutating func read() throws -> Double {
        Double(bitPattern: try read() as UInt64)
    }

    /// A UInt64 element count, bounded by the bytes left so a corrupt count cannot allocate wildly.
    mutating func count() throws -> Int {
        let value: UInt64 = try read()
        guard value <= UInt64(data.endIndex - offset) else { throw ColmapModelError.truncated(file) }
        return Int(value)
    }

    mutating func skip(_ bytes: Int) throws {
        guard bytes >= 0, data.endIndex - offset >= bytes else { throw ColmapModelError.truncated(file) }
        offset += bytes
    }

    /// A NUL-terminated UTF-8 string.
    mutating func string() throws -> String {
        guard let end = data[offset...].firstIndex(of: 0) else { throw ColmapModelError.truncated(file) }
        defer { offset = end + 1 }
        guard let value = String(data: data[offset..<end], encoding: .utf8) else {
            throw ColmapModelError.invalidName(file)
        }
        return value
    }
}
