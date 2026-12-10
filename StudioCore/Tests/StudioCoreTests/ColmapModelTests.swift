import Foundation
import Testing
@testable import StudioCore

/// Writes the three binary files in COLMAP's layout (`reconstruction_io_binary.cc`, 4.2.1).
struct ColmapModelWriter {
    var bytes = Data()

    mutating func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func put(_ value: Double) { put(value.bitPattern) }

    static func cameras(_ cameras: [ColmapModel.Camera]) -> Data {
        var writer = ColmapModelWriter()
        writer.put(UInt64(cameras.count))
        for camera in cameras {
            writer.put(camera.id)
            writer.put(camera.model.rawValue)
            writer.put(UInt64(camera.width))
            writer.put(UInt64(camera.height))
            camera.parameters.forEach { writer.put($0) }
        }
        return writer.bytes
    }

    /// `keypoints`: per image, the 3D point id of each keypoint (nil if it observes none).
    static func images(_ images: [ColmapModel.Image], keypoints: [[UInt64?]]) -> Data {
        var writer = ColmapModelWriter()
        writer.put(UInt64(images.count))
        for (image, points) in zip(images, keypoints) {
            writer.put(image.id)
            for i in 0..<4 { writer.put(image.rotation[i]) }
            for i in 0..<3 { writer.put(image.translation[i]) }
            writer.put(image.cameraID)
            writer.bytes.append(contentsOf: Array(image.name.utf8) + [0])
            writer.put(UInt64(points.count))
            for (index, point) in points.enumerated() {
                writer.put(Double(index))
                writer.put(Double(index) / 2)
                writer.put(point ?? .max)
            }
        }
        return writer.bytes
    }

    static func points(_ points: [ColmapModel.Point]) -> Data {
        var writer = ColmapModelWriter()
        writer.put(UInt64(points.count))
        for (index, point) in points.enumerated() {
            writer.put(UInt64(index + 1))
            for i in 0..<3 { writer.put(point.position[i]) }
            for i in 0..<3 { writer.put(point.color[i]) }
            writer.put(point.error)
            writer.put(UInt64(point.trackLength))
            for element in 0..<point.trackLength {
                writer.put(UInt32(element + 1))
                writer.put(UInt32(element))
            }
        }
        return writer.bytes
    }
}

struct ColmapModelTests {
    let cameras = [
        ColmapModel.Camera(id: 1, model: .simpleRadial, width: 1080, height: 1920, parameters: [1599, 540, 960, 0.03]),
        ColmapModel.Camera(id: 2, model: .openCV, width: 4000, height: 3000, parameters: [1, 2, 3, 4, 5, 6, 7, 8]),
    ]
    let images = [
        ColmapModel.Image(
            id: 7, rotation: [1, 0, 0, 0], translation: [0.5, -1, 2], cameraID: 1, name: "IMG_2006/IMG_2006_00001.jpg",
            keypointCount: 3, observationCount: 2),
        ColmapModel.Image(
            id: 9, rotation: [0, 1, 0, 0], translation: [0, 0, 0], cameraID: 2, name: "café.jpg",
            keypointCount: 0, observationCount: 0),
    ]
    let points = [
        ColmapModel.Point(position: [1, 2, 3], color: [255, 128, 0], error: 0.5, trackLength: 3),
        ColmapModel.Point(position: [-1, 0, 4], color: [1, 2, 3], error: 1.5, trackLength: 2),
        ColmapModel.Point(position: [0, 0, 0], color: [0, 0, 0], error: -1, trackLength: 0),
    ]

    func writeModel(in directory: URL) throws {
        try ColmapModelWriter.cameras(cameras).write(to: directory.appending(path: "cameras.bin"))
        try ColmapModelWriter.images(images, keypoints: [[5, nil, 6], []])
            .write(to: directory.appending(path: "images.bin"))
        try ColmapModelWriter.points(points).write(to: directory.appending(path: "points3D.bin"))
    }

    @Test func readsWhatCOLMAPWrites() throws {
        let sandbox = try Sandbox()
        try writeModel(in: sandbox.folder)

        let model = try ColmapModel.read(from: sandbox.folder)
        #expect(model.cameras == cameras)
        #expect(model.images == images)
        #expect(model.points == points)
        // Points without an error (-1) do not count, as in COLMAP's model_analyzer.
        #expect(model.meanReprojectionError == 1.0)
    }

    @Test func parameterCountsMatchCOLMAP() {
        // From the CAMERA_MODEL_DEFINITIONS in COLMAP 4.2.1 models.h: focal + principal point + extra.
        let expected: [ColmapModel.CameraModel: Int] = [
            .simplePinhole: 3, .pinhole: 4, .simpleRadial: 4, .radial: 5, .openCV: 8, .openCVFisheye: 8,
            .fullOpenCV: 12, .fov: 5, .simpleRadialFisheye: 4, .radialFisheye: 5, .thinPrismFisheye: 12,
            .radTanThinPrismFisheye: 16, .simpleDivision: 4, .division: 5, .simpleFisheye: 3, .fisheye: 4, .eucm: 6,
        ]
        for model in ColmapModel.CameraModel.allCases {
            #expect(model.parameterCount == expected[model], "\(model)")
        }
    }

    @Test func truncatedFilesThrow() throws {
        let sandbox = try Sandbox()
        try writeModel(in: sandbox.folder)
        let url = sandbox.folder.appending(path: "images.bin")
        let full = try Data(contentsOf: url)
        for length in [0, 7, 20, full.count - 1] {
            try full.prefix(length).write(to: url)
            #expect(throws: ColmapModelError.truncated("images.bin")) { try ColmapModel.read(from: sandbox.folder) }
        }
    }

    @Test func absurdCountsThrowInsteadOfAllocating() throws {
        var writer = ColmapModelWriter()
        writer.put(UInt64.max)
        #expect(throws: ColmapModelError.truncated("points3D.bin")) { try ColmapModel.readPoints(writer.bytes) }
    }

    @Test func missingFileAndUnknownModelThrow() throws {
        let sandbox = try Sandbox()
        #expect(throws: ColmapModelError.missingFile("cameras.bin")) { try ColmapModel.read(from: sandbox.folder) }

        var writer = ColmapModelWriter()
        writer.put(UInt64(1))
        writer.put(UInt32(1))
        writer.put(Int32(17))  // EQUIRECTANGULAR
        #expect(throws: ColmapModelError.unsupportedCameraModel(17)) { try ColmapModel.readCameras(writer.bytes) }
    }
}
