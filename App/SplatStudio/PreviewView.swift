import MetalKit
import StudioPreview
import SwiftUI

/// The preview with its controls: the snapshot on screen, overlay toggles, SfM viewpoints.
struct PreviewPanel: View {
    let model: PreviewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer()
                Toggle("Points", isOn: Binding(get: { model.showsPoints }, set: { model.showsPoints = $0 }))
                Toggle("Cameras", isOn: Binding(get: { model.showsCameras }, set: { model.showsCameras = $0 }))
                ControlGroup {
                    Button("Previous Camera", systemImage: "chevron.left") { model.stepImage(by: -1) }
                    Button("Next Camera", systemImage: "chevron.right") { model.stepImage(by: 1) }
                }
                .disabled(model.images.isEmpty)
                .help("Look from the previous or next SfM image.")
                Button("Reset View", systemImage: "scope") { model.resetView() }
                    .help("Back to the first SfM image.")
            }
            .toggleStyle(.checkbox)
            .labelStyle(.iconOnly)
            .padding(.horizontal)
            .padding(.vertical, 6)
            Divider()
            ZStack(alignment: .bottomLeading) {
                if model.renderer != nil {
                    PreviewView(model: model)
                        .help("Drag to orbit, ⌥-drag or right-drag to pan, scroll or pinch to zoom.")
                } else {
                    Color.black
                }
                if let message = model.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .padding(6)
                        .background(.regularMaterial, in: .rect(cornerRadius: 6))
                        .padding(8)
                }
            }
        }
    }

    /// "Step 12,000 · 1,204,331 splats · IMG_0042.jpg"
    private var caption: String {
        var parts: [String] = []
        if let snapshot = model.snapshot {
            parts.append("Step \(snapshot.step.formatted())")
            parts.append("\(snapshot.splats.formatted()) splats")
        } else {
            parts.append("No snapshot")
        }
        if let index = model.imageIndex { parts.append(model.images[index].name) }
        return parts.joined(separator: " · ")
    }
}

/// A Metal view that draws on demand: when the model changes, and twice more after the splats
/// are sorted for the new viewpoint (the first sort to finish may have started before the change).
struct PreviewView: NSViewRepresentable {
    let model: PreviewModel

    func makeNSView(context: Context) -> InteractiveMTKView {
        let view = InteractiveMTKView(frame: .zero, device: model.renderer?.device)
        view.colorPixelFormat = PreviewRenderer.colorFormat
        view.depthStencilPixelFormat = .invalid
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        view.model = model
        let coordinator = context.coordinator
        coordinator.view = view
        model.draw = { coordinator.drawSettling() }
        model.renderer?.onSortComplete = { Task { @MainActor in coordinator.sortCompleted() } }
        return view
    }

    func updateNSView(_ view: InteractiveMTKView, context: Context) {}

    static func dismantleNSView(_ view: InteractiveMTKView, coordinator: Coordinator) {
        view.model?.draw = {}
        view.model?.renderer?.onSortComplete = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    final class Coordinator: NSObject, MTKViewDelegate {
        let model: PreviewModel
        weak var view: MTKView?
        private let queue: MTLCommandQueue?
        private var settlingFrames = 0

        init(model: PreviewModel) {
            self.model = model
            queue = model.renderer?.device.makeCommandQueue()
        }

        func drawSettling() {
            settlingFrames = 2
            view?.needsDisplay = true
        }

        func sortCompleted() {
            guard settlingFrames > 0 else { return }
            settlingFrames -= 1
            view?.needsDisplay = true
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            drawSettling()
        }

        func draw(in view: MTKView) {
            guard let renderer = model.renderer, let buffer = queue?.makeCommandBuffer(),
                  let drawable = view.currentDrawable
            else { return }
            renderer.pointSize = 2 * Float(view.drawableSize.width / max(view.bounds.width, 1))
            do {
                if try renderer.encode(camera: model.camera, to: drawable.texture, commandBuffer: buffer) {
                    buffer.present(drawable)
                } else {
                    // Splats skipped: keep the last frame and try again.
                    view.needsDisplay = true
                }
            } catch {
                model.errorMessage = "The preview cannot draw: \(error.localizedDescription)"
            }
            buffer.commit()
        }
    }
}

/// Orbit, pan and zoom with the mouse and the trackpad.
final class InteractiveMTKView: MTKView {
    weak var model: PreviewModel?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDragged(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            pan(event)
        } else {
            // A drag across the view turns the scene about 1.5 turns.
            let radiansPerPoint = Float(3 * Double.pi / max(bounds.width, 1))
            model?.camera.orbit(yaw: -Float(event.deltaX) * radiansPerPoint,
                                pitch: -Float(event.deltaY) * radiansPerPoint, up: model?.up ?? [0, 1, 0])
        }
    }

    override func rightMouseDragged(with event: NSEvent) { pan(event) }

    override func scrollWheel(with event: NSEvent) {
        // Trackpads report points, mouse wheels lines.
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        model?.camera.zoom(by: exp(-Float(delta) * 0.005))
    }

    override func magnify(with event: NSEvent) {
        model?.camera.zoom(by: 1 / max(1 + Float(event.magnification), 0.1))
    }

    /// Moves the scene with the cursor at the pivot's depth.
    private func pan(_ event: NSEvent) {
        guard let model else { return }
        let fractionPerPoint = 2 * tan(model.camera.fovY / 2) / Float(max(bounds.height, 1))
        model.camera.pan(right: -Float(event.deltaX) * fractionPerPoint, up: Float(event.deltaY) * fractionPerPoint)
    }
}
