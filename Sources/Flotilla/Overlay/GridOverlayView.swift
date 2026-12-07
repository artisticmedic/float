import AppKit
import os.log
import SwiftUI

/// The full-screen overlay: a dimmed backdrop (click to dismiss) under a grid of lane cards.
/// Grid geometry and drag-to-reorder live here; each card's contents live in `GridCellView`.
///
/// `onRaise` is only ever called with a specific window, from a card; `onDismiss` comes from the
/// backdrop. Esc and the digit keys are handled by `OverlayController`'s key monitor.
struct GridOverlayView: View {
    /// Slot order, dense 0…n-1.
    let slots: [ChromeWindow]
    let onRaise: (ChromeWindow) -> Void
    let onDismiss: () -> Void
    @ObservedObject var store: ThumbnailStore
    @ObservedObject var metaStore: MetadataStore
    @ObservedObject var labelStore: StatusLabelStore
    @ObservedObject var editState: OverlayEditState
    var onMove: (ChromeWindow, Int) -> Void = { _, _ in }
    var mostRecentID: ChromeWindow.ID?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let log = Logger(subsystem: "com.timgailey.flotilla", category: "drag")

    /// The card being dragged, its live translation, and the slot under its centre. View state,
    /// not coordinator state: an abandoned drag leaves nothing behind, and the reorder itself is
    /// one `onMove` at release. Keyed by window id so a reorder can't strand it on the wrong card.
    @State private var draggingID: ChromeWindow.ID?
    /// The last card dropped stays on top while it settles; zIndex can't animate, so clearing
    /// it on release would sink the card under neighbours it glides past. Cards don't overlap
    /// at rest, so it is only replaced at the next pickup.
    @State private var liftedID: ChromeWindow.ID?
    @State private var dragOffset: CGSize = .zero
    @State private var dropIndex: Int?

    var body: some View {
        ZStack {
            Palette.scrim.opacity(Palette.scrimOpacity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { onDismiss() }

            Group {
                if slots.isEmpty {
                    emptyState
                } else {
                    grid
                }
            }
            // The panel covers the whole screen but the menu bar stays visible above it, so
            // lay out below the menu bar or the grid's top margin disappears under it.
            .padding(.top, Self.menuBarHeight)

            if let key = editState.newStatusForKey {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { editState.cancelNewStatus() }
                    .transition(.opacity)
                NewStatusPanel(
                    name: $editState.newStatusName,
                    colorIndex: $editState.newStatusColorIndex,
                    onCreate: { name, colorIndex in createStatus(name: name, colorIndex: colorIndex, for: key) },
                    onCancel: { editState.cancelNewStatus() }
                )
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .scale(scale: 0.97).combined(with: .opacity).animation(Motion.enter()),
                    removal: .opacity.animation(Motion.exit())
                ))
            }
        }
        .animation(Motion.enter(), value: editState.newStatusForKey)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func beginEdit(_ window: ChromeWindow) {
        let meta = metaStore.metadata(for: window.identityKey)
        editState.begin(
            .init(slotKey: window.editorKey),
            label: meta.customLabel ?? ""
        )
    }

    /// Create a status from the New Status panel and assign it to the lane that opened the panel.
    private func createStatus(name: String, colorIndex: Int, for key: String) {
        let label = labelStore.create(name: name, colorIndex: colorIndex)
        metaStore.setStatus(label.id, for: key)
        editState.cancelNewStatus()
    }

    // MARK: - Grid

    /// Cards are placed at absolute slot centres and identified by window id, so a reorder moves
    /// the same views to new positions and the move animates.
    private var grid: some View {
        GeometryReader { geo in
            let layout = Self.layout(count: slots.count, in: geo.size)
            ZStack(alignment: .topLeading) {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, window in
                    let isDragging = draggingID == window.id
                    cell(index, window, layout: layout)
                        .scaleEffect(isDragging && !reduceMotion ? 1.03 : 1)
                        .shadow(color: isDragging ? Palette.liftShadow : .clear, radius: 16, y: 8)
                        .animation(reduceMotion ? nil : Motion.lift, value: isDragging)
                        .position(Self.slotCenter(index, count: slots.count, layout: layout))
                        .offset(isDragging ? dragOffset : .zero)
                        .zIndex(isDragging ? 2 : liftedID == window.id ? 1 : 0)
                }
            }
            .overlay(alignment: .topLeading) { insertionBar(layout: layout) }
            .frame(width: layout.contentWidth, height: layout.contentHeight)
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func cell(_ index: Int, _ window: ChromeWindow, layout: GridMetrics) -> some View {
        GridCellView(
            window: window,
            number: index + 1,
            thumbnail: store.states[window.id] ?? .loading,
            width: layout.cellWidth,
            height: layout.cellHeight,
            onRaise: onRaise,
            metaStore: metaStore,
            labelStore: labelStore,
            editState: editState,
            onEdit: beginEdit,
            onNewStatus: { editState.beginNewStatus(for: $0.identityKey) },
            onMove: onMove,
            slotCount: slots.count,
            isMostRecent: window.id == mostRecentID,
            isDragSource: draggingID == window.id,
            onDragChanged: { translation in
                if draggingID == nil {
                    liftedID = window.id
                    Self.log.info("drag began — slot=\(index, privacy: .public) key=\(window.slotKey, privacy: .public)")
                }
                draggingID = window.id
                dragOffset = translation
                let base = Self.slotCenter(index, count: slots.count, layout: layout)
                dropIndex = Self.slotIndex(
                    at: CGPoint(x: base.x + translation.width, y: base.y + translation.height),
                    count: slots.count, layout: layout
                )
            },
            onDragEnded: {
                // A window with no slot-map entry can't receive a move: `SlotStore.move` would
                // treat its slot as free. Anything else glides back.
                let target = dropIndex.flatMap { $0 != index && slots[$0].isSlotOwner ? $0 : nil }
                Self.log.info("drag ended — slot=\(index, privacy: .public) target=\(target.map(String.init) ?? "none", privacy: .public)")
                withAnimation(reduceMotion ? nil : Motion.settle) {
                    if let target { onMove(window, target) }
                    draggingID = nil
                    dragOffset = .zero
                    dropIndex = nil
                }
            }
        )
    }

    /// Where the dragged card will land, drawn in the gutter so the card in hand never covers it.
    /// A move inserts: going forward the card lands after the target, going back it lands before,
    /// so the bar sits on the side of the target the card will occupy. Shown only for a slot the
    /// drop can actually reach; promising a move that won't happen is worse than no feedback.
    @ViewBuilder
    private func insertionBar(layout: GridMetrics) -> some View {
        if let draggingID,
           let source = slots.firstIndex(where: { $0.id == draggingID }),
           let target = dropIndex, target != source, slots[target].isSlotOwner {
            let center = Self.slotCenter(target, count: slots.count, layout: layout)
            let edge = layout.cellWidth / 2 + layout.spacing / 2
            Capsule()
                .fill(Palette.ink)
                .frame(width: 3, height: layout.cellHeight - Palette.cardRadius * 2)
                .position(x: center.x + (target > source ? edge : -edge), y: center.y)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "macwindow")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Palette.inkDim)
            Text("No windows")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.ink)
        }
    }

    // MARK: - Layout

    struct GridMetrics {
        let columns: Int
        let rows: Int
        let spacing: CGFloat
        let cellWidth: CGFloat
        let cellHeight: CGFloat

        var contentWidth: CGFloat { CGFloat(columns) * cellWidth + CGFloat(columns - 1) * spacing }
        var contentHeight: CGFloat { CGFloat(rows) * cellHeight + CGFloat(rows - 1) * spacing }

        var thumbnailSize: CGSize {
            let width = max(1, cellWidth - Palette.inset * 2)
            return CGSize(width: width, height: width / GridOverlayView.tileAspect)
        }
    }

    static var menuBarHeight: CGFloat {
        guard let screen = NSScreen.main else { return 0 }
        return screen.frame.maxY - screen.visibleFrame.maxY
    }

    /// Thumbnails are shown at a browser window's shape, about 16:10, so `.fill` crops little.
    /// A cell is that tile plus the header above it and the inset around it.
    private static let tileAspect: CGFloat = 1.6
    /// Stops one or two lanes from ballooning to fill the screen.
    private static let maxCellWidth: CGFloat = 760

    /// Columns from a roughly square grid (at most 5), then the largest cell whose tile keeps
    /// `tileAspect` and whose rows and columns fit inside the margins. Width and height are
    /// solved together, so a cell can never be taller or wider than its slot.
    static func layout(count: Int, in size: CGSize) -> GridMetrics {
        let n = max(count, 1)
        let columns = min(Int(ceil(Double(n).squareRoot())), 5)
        let rows = Int(ceil(Double(n) / Double(columns)))
        let spacing = Palette.gutter
        let chrome = Palette.headerHeight + Palette.inset
        let sides = Palette.inset * 2

        let slotWidth = (size.width - Palette.margin * 2 - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let slotHeight = (size.height - Palette.margin * 2 - spacing * CGFloat(rows - 1)) / CGFloat(rows)
        let widthForHeight = (slotHeight - chrome) * tileAspect + sides
        let cellWidth = max(min(slotWidth, widthForHeight, maxCellWidth).rounded(.down), sides + 1)
        let cellHeight = ((cellWidth - sides) / tileAspect + chrome).rounded(.down)

        return GridMetrics(columns: columns, rows: rows, spacing: spacing, cellWidth: cellWidth, cellHeight: cellHeight)
    }

    /// Cells in row `row` when `count` cells are laid out `columns` wide.
    private static func cellsInRow(_ row: Int, count: Int, columns: Int) -> Int {
        min(columns, max(0, count - row * columns))
    }

    /// A short last row is centred, so each row has its own left edge.
    private static func rowOriginX(_ row: Int, count: Int, layout: GridMetrics) -> CGFloat {
        let inRow = cellsInRow(row, count: count, columns: layout.columns)
        let rowWidth = CGFloat(inRow) * layout.cellWidth + CGFloat(max(0, inRow - 1)) * layout.spacing
        return (layout.contentWidth - rowWidth) / 2
    }

    /// The centre of slot `index`, in the grid's own coordinate space.
    static func slotCenter(_ index: Int, count: Int, layout: GridMetrics) -> CGPoint {
        let row = index / layout.columns
        let column = index % layout.columns
        return CGPoint(
            x: rowOriginX(row, count: count, layout: layout)
                + CGFloat(column) * (layout.cellWidth + layout.spacing) + layout.cellWidth / 2,
            y: CGFloat(row) * (layout.cellHeight + layout.spacing) + layout.cellHeight / 2
        )
    }

    /// The slot whose cell contains `point`, or nil in a gutter or outside the grid — a drop
    /// there goes home rather than guessing the nearest slot.
    static func slotIndex(at point: CGPoint, count: Int, layout: GridMetrics) -> Int? {
        let rowPitch = layout.cellHeight + layout.spacing
        let row = Int(floor(point.y / rowPitch))
        guard row >= 0, row < layout.rows else { return nil }
        guard point.y - CGFloat(row) * rowPitch <= layout.cellHeight else { return nil }

        let columnPitch = layout.cellWidth + layout.spacing
        let x = point.x - rowOriginX(row, count: count, layout: layout)
        let column = Int(floor(x / columnPitch))
        guard column >= 0, column < cellsInRow(row, count: count, columns: layout.columns) else { return nil }
        guard x - CGFloat(column) * columnPitch <= layout.cellWidth else { return nil }

        return row * layout.columns + column
    }
}
