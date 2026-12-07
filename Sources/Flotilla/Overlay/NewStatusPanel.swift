import SwiftUI

/// Creates a status from a card's right-click Status ▸ New Status… and assigns it to that lane.
/// Return adds; Esc or a click outside cancels. The draft lives in `OverlayEditState`, so it
/// survives the overlay closing when another app takes focus.
struct NewStatusPanel: View {
    @Binding var name: String
    @Binding var colorIndex: Int
    let onCreate: (String, Int) -> Void
    let onCancel: () -> Void

    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Status")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.ink)

            TextField(
                "Name",
                text: $name,
                prompt: Text("Review, Blocked, Shipped…").foregroundStyle(Palette.inkDim)
            )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Palette.ink)
                .focused($nameFocused)
                .onSubmit(create)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
                        .fill(Palette.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
                        .strokeBorder(nameFocused ? Palette.edgeFocus : Palette.edgeStrong, lineWidth: 1)
                )

            ColorSwatches(selected: $colorIndex)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(PanelButtonStyle(prominent: false))
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: create)
                    .buttonStyle(PanelButtonStyle(prominent: true))
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(name.trimmedNonEmpty == nil)
            }
        }
        .padding(20)
        .frame(width: 340)
        .background(
            RoundedRectangle(cornerRadius: Palette.panelRadius, style: .continuous)
                .fill(Palette.surfaceRaised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Palette.panelRadius, style: .continuous)
                .strokeBorder(Palette.edgeStrong, lineWidth: 1)
        )
        .onAppear { nameFocused = true }
    }

    private func create() {
        guard let trimmed = name.trimmedNonEmpty else { return }
        onCreate(trimmed, colorIndex)
    }
}

/// The six status colors as a radio group. The selected swatch gets an ink ring outside it, so
/// the ring never sits on its own hue.
struct ColorSwatches: View {
    @Binding var selected: Int

    private static let names = ["Blue", "Red", "Amber", "Green", "Purple", "Cyan"]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(StatusLabelStore.palette.indices, id: \.self) { index in
                Button {
                    selected = index
                } label: {
                    Circle()
                        .fill(StatusLabelStore.palette[index])
                        .frame(width: 18, height: 18)
                        .padding(3)
                        .overlay(Circle().strokeBorder(Palette.ink, lineWidth: selected == index ? 1.5 : 0))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.names.indices.contains(index) ? Self.names[index] : "Color \(index + 1)")
                .accessibilityAddTraits(selected == index ? .isSelected : [])
            }
        }
    }
}

/// The panel's two buttons: an ink-filled primary and a quiet secondary. Pressed and disabled
/// states come from the style, since `.plain` provides neither.
private struct PanelButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: prominent ? .semibold : .medium))
            .foregroundStyle(prominent ? Palette.surface : Palette.inkDim)
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: Palette.innerRadius, style: .continuous)
                    .fill(prominent ? Palette.ink : Color.clear)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}
