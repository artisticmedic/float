import SwiftUI

/// One lane's card: an identity header — the slot's key, the lane name, its status, port and
/// markers — over the window's thumbnail.
///
/// The whole card raises the lane on click and starts a reorder on a drag of 8pt or more. The
/// name is the exception: clicking it renames the lane in place, in the header, so opening the
/// editor never moves the thumbnail.
struct GridCellView: View {
    let window: ChromeWindow
    /// 1-based slot number. Slots 1–9 map to the digit keys; later slots are click-only.
    let number: Int
    let thumbnail: ThumbnailState
    let width: CGFloat
    let height: CGFloat
    let onRaise: (ChromeWindow) -> Void

    @ObservedObject var metaStore: MetadataStore
    @ObservedObject var labelStore: StatusLabelStore
    @ObservedObject var editState: OverlayEditState
    let onEdit: (ChromeWindow) -> Void
    let onNewStatus: (ChromeWindow) -> Void
    let onMove: (ChromeWindow, Int) -> Void
    let slotCount: Int
    let isMostRecent: Bool

    /// Drag state belongs to `GridOverlayView`, which owns the slot geometry and draws the
    /// insertion bar; the card only reports the gesture.
    var isDragSource: Bool = false
    var onDragChanged: (CGSize) -> Void = { _ in }
    var onDragEnded: () -> Void = {}

    @State private var isHovering = false
    @GestureState private var isPressed = false
    @State private var isHoveringName = false
    @FocusState private var nameFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Keyed by slot, not lane: a lane's windows share an `identityKey`, so a lane-keyed check
    /// would open the editor on every card of the lane at once.
    private var isEditingThisCard: Bool {
        editState.editing?.slotKey == window.editorKey
    }

    private var meta: LaneMetadata { metaStore.metadata(for: window.identityKey) }
    private var displayTitle: String { meta.displayTitle(fallbackLabel: window.label) }
    private var cardText: ChromeWindow.CardText { window.cardText(fallbackLabel: displayTitle) }
    private var assignedStatus: StatusLabel? { labelStore.label(for: meta.statusLabelID) }

    /// A window with no slot-map entry can't address itself, so it can't be renamed or moved.
    private var canReorder: Bool { window.isSlotOwner && slotCount > 1 && !isEditingThisCard }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Palette.cardRadius, style: .continuous)
    }

    private var tileShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
    }

    /// Hover and drag lift the card: a lighter fill and a brighter edge together, since either
    /// alone is too small a step on a dark card to see.
    private var isRaised: Bool {
        isDragSource || (isHovering && !isEditingThisCard)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tile
                .padding([.horizontal, .bottom], Palette.inset)
        }
        .frame(width: width, height: height)
        .background(cardShape.fill(isRaised ? Palette.surfaceRaised : Palette.surface))
        .overlay(cardShape.strokeBorder(isRaised ? Palette.edgeStrong : Palette.edge, lineWidth: 1))
        .contentShape(cardShape)
        // Press acknowledges the click before the raise lands. Under Reduce Motion it dims
        // instead of shrinking.
        .scaleEffect(isPressed && !isDragSource && !reduceMotion ? 0.985 : 1)
        .brightness(isPressed && !isDragSource && reduceMotion ? -0.04 : 0)
        .animation(Motion.hover, value: isRaised)
        .animation(Motion.press, value: isPressed)
        .onHover { isHovering = $0 }
        .gesture(cardGesture)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0).updating($isPressed) { _, pressed, _ in
                pressed = !isEditingThisCard
            }
        )
        .contextMenu { contextMenu }
        // While renaming, the header field has to stay reachable, so the card stops being one
        // opaque element.
        .accessibilityElement(children: isEditingThisCard ? .contain : .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            guard !isEditingThisCard else { return }
            onRaise(window)
        }
        .accessibilityAction(named: "Rename") { onEdit(window) }
        .onChange(of: isEditingThisCard) { _, editing in nameFocused = editing }
        // A reload can rebuild this card while its editor is open; there is no transition then,
        // so focus has to be restored on appear or typing goes nowhere.
        .onAppear { if isEditingThisCard { nameFocused = true } }
    }

    /// Drag first, then tap: a press that moves 8pt is a reorder, anything less is a click.
    private var cardGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { value in
                guard canReorder else { return }
                onDragChanged(value.translation)
            }
            .onEnded { _ in
                guard canReorder else { return }
                onDragEnded()
            }
            .exclusively(before: TapGesture().onEnded {
                // While the editor is open the field owns clicks; raising would close it.
                guard !isEditingThisCard else { return }
                onRaise(window)
            })
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            keycap
            if isEditingThisCard {
                nameField
            } else {
                name
            }
            Spacer(minLength: 8)
            markers
        }
        .padding(.horizontal, Palette.inset)
        .frame(height: Palette.headerHeight)
    }

    /// Slots 1–9 are drawn as keys because the digit raises them. From 10 on there is no key to
    /// press, so the number loses its outline rather than promising one.
    private var keycap: some View {
        Text(verbatim: "\(number)")
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(number <= 9 ? Palette.ink : Palette.inkDim)
            .frame(minWidth: Palette.keycapSize, minHeight: Palette.keycapSize)
            .overlay {
                if number <= 9 {
                    RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
                        .strokeBorder(Palette.edgeStrong, lineWidth: 1)
                }
            }
    }

    @ViewBuilder
    private var name: some View {
        if window.isSlotOwner {
            HStack(spacing: 4) {
                titleText
                Image(systemName: "pencil")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.inkDim)
                    .opacity(isHoveringName ? 1 : 0)
            }
            // A bare HStack only hit-tests its children, so the gap before the pencil would fall
            // through to the card and raise the lane instead of renaming it.
            .contentShape(Rectangle())
            .onHover { isHoveringName = $0 }
            .onTapGesture { onEdit(window) }
            .help(nameTooltip)
            // Same height as the rename field, so the header doesn't shift when editing starts.
            .frame(height: Palette.keycapSize)
            .layoutPriority(1)
        } else {
            titleText
                .frame(height: Palette.keycapSize)
                .layoutPriority(1)
        }
    }

    /// A leading ticket id ("APP-123 · Fix login") is set in mono, dimmed, like the port.
    private var titleText: some View {
        let parts = displayTitle.components(separatedBy: " · ")
        let ticket = parts.count >= 2 && parts[0].wholeMatch(of: #/[A-Z][A-Z0-9]+-\d+/#) != nil
            ? parts[0] : nil
        let rest = ticket == nil ? displayTitle : parts.dropFirst().joined(separator: " · ")
        return Group {
            if let ticket {
                Text("\(Text(ticket).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(Palette.inkDim)) \(rest)")
            } else {
                Text(verbatim: rest)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Palette.ink)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    /// Inline rename, in the header so the card doesn't change shape. Return saves (an empty
    /// name reverts to the default, shown as the placeholder); Esc cancels through the overlay's
    /// key monitor.
    private var nameField: some View {
        TextField(
            "Name",
            text: $editState.draftLabel,
            prompt: Text(verbatim: window.label).foregroundStyle(Palette.inkDim)
        )
            .textFieldStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Palette.ink)
            .lineLimit(1)
            .focused($nameFocused)
            .onSubmit {
                metaStore.setCustomLabel(editState.draftLabel, for: window.identityKey)
                editState.cancel()
            }
            // The field's box grows outward so the text stays exactly where the name was.
            .padding(.horizontal, 6)
            .frame(height: Palette.keycapSize)
            .background(
                RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
                    .fill(Palette.surfaceRaised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
                    .strokeBorder(Palette.edgeFocus, lineWidth: 1)
            )
            .padding(.horizontal, -6)
    }

    private var markers: some View {
        // The port goes last so ports line up down a column of cards whatever else a card shows.
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let status = assignedStatus { statusTag(status) }
            if isMostRecent {
                Image(systemName: "clock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.ink)
                    .help("Most recently visited")
            }
            if window.isMinimized {
                Image(systemName: "minus.rectangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.inkDim)
                    .help("Minimized")
            }
            if let port = window.lane?.primaryPort {
                // `verbatim`, or the Int goes through number formatting and shows ":3,200".
                Text(verbatim: ":\(port)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.ink)
                    .help(portTooltip)
            }
        }
        .fixedSize()
    }

    /// The dot carries the color; the word carries the meaning, so status never depends on hue.
    private func statusTag(_ status: StatusLabel) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(StatusLabelStore.color(for: status.colorIndex))
                .frame(width: 6, height: 6)
            Text(verbatim: status.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.inkDim)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 96, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Thumbnail

    private var tile: some View {
        Group {
            switch thumbnail {
            case let .image(nsImage):
                // `Color.clear.overlay` sizes to the tile, so the filled image can't grow the layout.
                // Anchored top-leading: a crop should lose page content, not the tabs and address bar.
                Color.clear.overlay(alignment: .topLeading) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: .fill)
                }
                .opacity(window.isMinimized ? 0.55 : 1)
            case .loading:
                Color.clear
            case .placeholder:
                textTile
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(tileShape)
    }

    private var textTile: some View {
        let content = cardText
        let fontSize = min(max((width * 0.038).rounded(), 16), 22)
        let pad = min(max((width * 0.048).rounded(), 18), 28)
        // Matches the header title's left edge (`keycapSize` + 8pt spacing) inside `Palette.inset`.
        let leadingPad = Palette.keycapSize + 8
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: content.primary)
                .font(.system(size: fontSize, weight: content.isFallback ? .regular : .medium))
                .foregroundStyle(content.isFallback ? Palette.inkDim : Palette.ink)
                .lineSpacing(4)
                .lineLimit(3)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)

            if let secondary = content.secondary {
                Text(verbatim: secondary)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Palette.inkDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .opacity(window.isMinimized ? 0.65 : 1)
        .padding(.top, pad)
        .padding(.leading, leadingPad)
        .padding(.trailing, max(pad, leadingPad - 6))
        .padding(.bottom, pad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.scrim.opacity(0.45))
    }

    // MARK: - Context menu

    @ViewBuilder
    private var contextMenu: some View {
        if window.isSlotOwner {
            Button("Rename") { onEdit(window) }
        }

        Menu("Status") {
            // An inline picker gets the menu's own checkmark column.
            Picker("Status", selection: Binding(
                get: { assignedStatus?.id },
                set: { metaStore.setStatus($0, for: window.identityKey) }
            )) {
                Text("None").tag(String?.none)
                ForEach(labelStore.labels) { label in
                    Text(verbatim: label.name).tag(Optional(label.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()
            Button("New Status…") { onNewStatus(window) }
            if !labelStore.labels.isEmpty {
                Menu("Delete") {
                    ForEach(labelStore.labels) { label in
                        Button(label.name) { labelStore.delete(id: label.id) }
                    }
                }
            }
        }

        if canReorder {
            Menu("Move to") {
                ForEach(0..<slotCount, id: \.self) { index in
                    if index != window.slotIndex {
                        Button("Slot \(index + 1)") { onMove(window, index) }
                    }
                }
            }
        }
    }

    // MARK: - Descriptions

    private var accessibilityDescription: String {
        var parts = ["\(number): \(displayTitle)"]
        if case .placeholder = thumbnail {
            let content = cardText
            if !displayTitle.localizedCaseInsensitiveContains(content.primary) {
                parts.append(content.primary)
            }
            if let secondary = content.secondary,
               !displayTitle.localizedCaseInsensitiveContains(secondary) {
                parts.append(secondary)
            }
        }
        if let workspace = window.lane?.workspace.trimmedNonEmpty { parts.append(workspace) }
        if let port = window.lane?.primaryPort { parts.append("port \(port)") }
        if let status = assignedStatus { parts.append(status.name) }
        if isMostRecent { parts.append("most recently visited") }
        if window.isMinimized { parts.append("minimized") }
        return parts.joined(separator: ", ")
    }

    /// The workspace, then every port the lane serves with the live one called out — the header
    /// only has room for one.
    private var portTooltip: String {
        guard let lane = window.lane else { return "" }
        var parts: [String] = []
        if !lane.workspace.isEmpty { parts.append(lane.workspace) }
        if let connected = lane.connectedPort {
            parts.append(":\(connected) — open now")
        } else if let last = lane.lastConnectedPort {
            parts.append(":\(last) — last opened")
        }
        let shown = Set([lane.connectedPort, lane.lastConnectedPort].compactMap { $0 })
        parts.append(contentsOf: lane.ports.filter { !shown.contains($0) }.map { ":\($0)" })
        return parts.joined(separator: " · ")
    }

    /// Two lanes from different workspaces can share a name, so the tooltip says where this one is.
    private var nameTooltip: String {
        guard let lane = window.lane, !lane.workspace.isEmpty else { return "Rename" }
        let surface = lane.surface.isEmpty ? "" : " · \(lane.surface)"
        return "Rename — \(lane.workspace)\(surface)"
    }
}
