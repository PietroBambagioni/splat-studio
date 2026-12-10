import Foundation
import Metal
import simd
import StudioCore
import StudioPreview

/// What the preview shows: the newest snapshot of a run, the dataset's sparse model, and the
/// viewpoint. The view draws only when something here changes.
@Observable
final class PreviewModel {
    /// Nil when Metal is unavailable; `errorMessage` says why.
    let renderer: PreviewRenderer?
    var errorMessage: String?

    var camera = PreviewCamera(orientation: simd_quatf(angle: 0, axis: [0, 1, 0]), position: [0, 0, 3],
                               pivotDistance: 3, fovY: 0.8) {
        didSet { draw() }
    }
    /// The scene's up, the axis of horizontal orbits.
    private(set) var up: SIMD3<Float> = [0, 1, 0]
    /// SfM images by name, to look from their viewpoints.
    private(set) var images: [ColmapModel.Image] = []
    private(set) var imageIndex: Int?
    private var sparse: ColmapModel?
    /// Fingerprint of the dataset whose sparse model is loaded.
    @ObservationIgnored private var sparseFingerprint: String??

    /// The run, step and size of the snapshot on screen.
    private(set) var snapshot: (folder: URL, step: Int, splats: Int)?
    /// The last load asked for: each waits for the one before, so snapshots change in order.
    @ObservationIgnored private var loading: Task<Void, Never>?

    var showsPoints = true {
        didSet { renderer?.showsPoints = showsPoints; draw() }
    }
    var showsCameras = true {
        didSet { renderer?.showsCameras = showsCameras; draw() }
    }

    /// Set by the view to schedule a frame.
    @ObservationIgnored var draw: () -> Void = {}

    init() {
        do {
            guard let device = MTLCreateSystemDefaultDevice() else { throw PreviewError.noMetal }
            renderer = try PreviewRenderer(device: device)
        } catch {
            renderer = nil
            errorMessage = "The preview cannot start: \(error.localizedDescription)"
        }
    }

    /// Reads the sparse model of the dataset in `root`, shows its points and cameras, and frames
    /// the view from its first image; nothing if the model with `fingerprint` is loaded already.
    func loadSparseModel(root: URL, fingerprint: String?) async {
        guard sparseFingerprint != .some(fingerprint) else { return }
        sparseFingerprint = fingerprint
        let folder = root.appending(path: StepID.undistort.directoryName).appending(path: "sparse/0")
        let model = try? await Task.detached { try ColmapModel.read(from: folder) }.value
        sparse = model
        images = (model?.images ?? []).sorted { $0.name < $1.name }
        imageIndex = images.isEmpty ? nil : 0
        up = model.map(PreviewCamera.sceneUp) ?? [0, 1, 0]
        renderer?.showSparseModel(model)
        resetView()
    }

    /// Back to the first SfM image, orbiting around the scene in front of it.
    func resetView() {
        guard let sparse, let framing = PreviewCamera.framing(sparse) else { return draw() }
        imageIndex = images.isEmpty ? nil : 0
        camera = framing
    }

    /// Looks from the SfM image `offset` places after the current one.
    func stepImage(by offset: Int) {
        guard let sparse, !images.isEmpty else { return }
        let index = ((imageIndex ?? 0) + offset + images.count) % images.count
        let image = images[index]
        guard let intrinsics = sparse.cameras.first(where: { $0.id == image.cameraID }) else { return }
        imageIndex = index
        camera = PreviewCamera(image: image, camera: intrinsics, pivotDistance: camera.pivotDistance)
    }

    /// Shows the newest snapshot in the run `folder`, unless it is already on screen, or no splats
    /// if the run has none yet. While the run trains, a snapshot that fails to load (half written,
    /// or deleted by pruning) is tried again on the next call.
    func showNewestSnapshot(of folder: URL, isTraining: Bool) async {
        let previous = loading
        let task = Task {
            await previous?.value
            await loadNewestSnapshot(of: folder, isTraining: isTraining)
        }
        loading = task
        await task.value
    }

    private func loadNewestSnapshot(of folder: URL, isTraining: Bool) async {
        guard let renderer else { return }
        do {
            guard let newest = try TrainingRun.exports(in: folder).last else {
                if snapshot != nil {
                    snapshot = nil
                    await renderer.removeSnapshot()
                    draw()
                }
                return
            }
            if let snapshot, snapshot.folder == folder, snapshot.step == newest.step { return }
            let chunk = try await Snapshot.load(newest.url, device: renderer.device)
            await renderer.showSnapshot(chunk)
            snapshot = (folder, newest.step, chunk.splatCount)
            errorMessage = nil
            draw()
        } catch where isTraining {
            // Brush may still be writing the snapshot, or pruning may have deleted it: next time.
        } catch {
            errorMessage = "Cannot show the snapshot: \(error.localizedDescription)"
        }
    }

    private enum PreviewError: LocalizedError {
        case noMetal
        var errorDescription: String? { "this Mac has no Metal device." }
    }
}
