import QuickLook
import StudioCore
import SwiftUI

/// Every candidate frame, in time order, with the blur step's choice and the pending overrides.
/// "All" shows each group as one tile with its candidates side by side, since the choice is made
/// within a group; "Kept" and "Discarded" list single frames. Click inverts the automatic choice
/// (click again to restore it); "Apply" reruns blur.
struct FrameGridView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case kept = "Kept"
        case discarded = "Discarded"
        var id: Self { self }
    }

    /// Candidates of one video group, or a single photo.
    struct Group: Identifiable {
        let cells: [ProjectModel.Cell]
        var id: String { cells[0].id }
    }

    let model: ProjectModel
    @State private var filter = Filter.all
    @State private var previewURL: URL?

    var body: some View {
        let cells = model.cells
        VStack(spacing: 0) {
            HStack {
                Text(summary(cells)).foregroundStyle(.secondary).monospacedDigit()
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button("Revert") { model.revert() }
                    .disabled(!model.hasPendingChanges || model.isBusy)
                Button("Apply") { model.run(through: .blur) }
                    .disabled(!model.hasPendingChanges || model.isBusy || model.manifest.sources.isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            Divider()
            if cells.isEmpty {
                ContentUnavailableView(
                    "No Frames", systemImage: "square.grid.3x3",
                    description: Text("Run the pipeline to extract frames and score their sharpness."))
            } else {
                ScrollView {
                    switch filter {
                    case .all:
                        let groups = Self.groups(cells)
                        let widest = groups.map(\.cells.count).max() ?? 1
                        // Tile width: cells of 100 pt, 12 pt between them, 6 pt padding each side.
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: CGFloat(widest) * 112), spacing: 14)], spacing: 14) {
                            ForEach(groups) { group in
                                HStack(spacing: 12) {
                                    ForEach(group.cells) { frameCell($0) }
                                }
                                .padding(6)
                                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        .padding()
                    case .kept, .discarded:
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 170), spacing: 10)], spacing: 12) {
                            ForEach(cells.filter { $0.entry.selected == (filter == .kept) }) { frameCell($0) }
                        }
                        .padding()
                    }
                }
                // Arrow keys move through every frame in time order, so the candidates of a
                // group can be flipped at full resolution.
                .quickLookPreview($previewURL, in: cells.map { model.frameURL($0.id) })
            }
        }
    }

    private func frameCell(_ cell: ProjectModel.Cell) -> some View {
        FrameCell(cell: cell, model: model) { previewURL = model.frameURL(cell.id) }
            .onTapGesture { model.toggle(cell.id) }
            .contextMenu {
                Button("Show Full Size") { previewURL = model.frameURL(cell.id) }
                if cell.isOverridden {
                    Button("Use Automatic Choice") { model.toggle(cell.id) }
                }
            }
    }

    private static func groups(_ cells: [ProjectModel.Cell]) -> [Group] {
        var groups: [[ProjectModel.Cell]] = []
        for cell in cells {
            if let group = cell.frame.group, let last = groups.last?.last,
               last.frame.group == group, last.frame.source == cell.frame.source {
                groups[groups.count - 1].append(cell)
            } else {
                groups.append([cell])
            }
        }
        return groups.map(Group.init)
    }

    private func summary(_ cells: [ProjectModel.Cell]) -> String {
        let kept = cells.count { $0.entry.selected }
        let manual = cells.count { $0.isOverridden }
        return "\(cells.count) candidates · \(kept) kept · \(manual) manual"
    }
}

private struct FrameCell: View {
    let cell: ProjectModel.Cell
    let model: ProjectModel
    let showFullSize: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            ThumbnailView(url: model.frameURL(cell.id), key: model.thumbnailKey(cell.id), cache: model.thumbnails)
                .frame(width: 100, height: 160)
                .opacity(cell.entry.selected ? 1 : 0.55)
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(cell.entry.selected ? Color.accentColor : .clear, lineWidth: 2)
                }
                .overlay(alignment: .topTrailing) {
                    if cell.isOverridden {
                        Image(systemName: "hand.point.up.left.fill")
                            .padding(4)
                            .background(.thinMaterial, in: Circle())
                            .padding(4)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if hovering {
                        Button("Show Full Size", systemImage: "arrow.up.left.and.arrow.down.right", action: showFullSize)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .padding(5)
                            .background(.thinMaterial, in: Circle())
                            .padding(4)
                    }
                }
            HStack {
                Text(label)
                Spacer()
                if let relative = cell.relativeScore {
                    Text(relative, format: .percent.precision(.fractionLength(0)))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 100)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help("\(cell.id) · sharpness \(cell.entry.score.formatted(.number.precision(.fractionLength(1)))) · \(reason)")
    }

    private var label: String {
        cell.frame.time.map { $0.formatted(.number.precision(.fractionLength(1))) + " s" } ?? cell.frame.source
    }

    private var reason: String {
        switch cell.entry.reason {
        case .sharpest: "kept: sharpest of its group"
        case .sharperInGroup: "discarded: another candidate is sharper"
        case .photo: "kept: photos are always kept"
        case .keptByUser: "kept by you"
        case .droppedByUser: "discarded by you"
        }
    }
}
