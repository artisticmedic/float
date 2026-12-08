import AppKit
import Carbon.HIToolbox
import SwiftUI

struct FirstRunActions {
    let openAccessibility: () -> Void
    let requestScreenRecording: () -> Void
    let openScreenRecordingSettings: () -> Void
    let relaunch: () -> Void
    let close: () -> Void
}

/// Two pages: the permission checklist, then a page to try the show-fleet shortcut on.
struct FirstRunView: View {
    @ObservedObject var model: FirstRunModel
    @ObservedObject var permission: PermissionModel
    @ObservedObject var hotKeys: HotKeySettings
    let actions: FirstRunActions

    /// The try-it page takes the checklist's height so the window doesn't jump between pages.
    @State private var checklistHeight: CGFloat?

    var body: some View {
        ZStack(alignment: .top) {
            switch model.page {
            case .checklist:
                ChecklistPage(
                    permission: permission,
                    actions: actions,
                    next: { model.page = .tryIt }
                )
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { checklistHeight = $0 }
                .transition(.opacity)
            case .tryIt:
                TryItPage(
                    shortcut: hotKeys.shortcut(for: .showFleet),
                    worked: model.shortcutWorked,
                    back: { model.page = .checklist },
                    done: actions.close
                )
                .frame(height: checklistHeight)
                .transition(.opacity)
            }
        }
        .frame(width: 500)
        .animation(Motion.enter(), value: model.page)
    }
}

// MARK: - Checklist

private enum PermissionKind {
    case accessibility, screenRecording

    var title: String { self == .accessibility ? PrivacyPaneName.accessibility : "Screen Recording" }
    var badge: String { self == .accessibility ? "Required" : "Optional" }
    var symbol: String { self == .accessibility ? "accessibility" : "rectangle.dashed.badge.record" }
    var tint: Color { self == .accessibility ? .blue : .indigo }
    var why: String {
        self == .accessibility
            ? "Lets Flotilla list your Chrome windows and bring the one you pick to the front."
            : "Shows a picture of each window in the grid. Without it, the cards are text only."
    }
}

private enum RowState { case off, asking, on, asked }

private struct ChecklistPage: View {
    @ObservedObject var permission: PermissionModel
    let actions: FirstRunActions
    let next: () -> Void

    private var screenRecordingState: RowState {
        if permission.screenRecordingGranted { return .on }
        switch permission.screenRecordingRequest {
        case .notAsked: return .off
        case .asking: return .asking
        case .asked: return .asked
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 60, height: 60)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Set up Flotilla")
                        .font(.system(size: 20, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Turn on two switches in System Settings and every Chrome window is one keystroke away.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 0) {
                PermissionRow(
                    kind: .accessibility,
                    state: permission.isTrusted ? .on : .off,
                    open: actions.openAccessibility
                )
                Divider().padding(.leading, 54)
                PermissionRow(
                    kind: .screenRecording,
                    state: screenRecordingState,
                    open: actions.requestScreenRecording,
                    openSettings: actions.openScreenRecordingSettings,
                    relaunch: actions.relaunch
                )
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )

            HStack(spacing: 10) {
                Image(nsImage: FleetMark.image())
                    .renderingMode(.template)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Flotilla lives in your menu bar.")
                    .foregroundStyle(.secondary)
                Spacer()
                if permission.isTrusted {
                    Button("Continue", action: next)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Later", action: actions.close)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .controlSize(.large)
        }
        .padding(24)
    }
}

private struct PermissionRow: View {
    let kind: PermissionKind
    let state: RowState
    let open: () -> Void
    var openSettings: () -> Void = {}
    var relaunch: () -> Void = {}

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(kind.tint.gradient))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(kind.title).font(.system(size: 13, weight: .semibold))
                    Text(kind.badge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Text(state == .asked ? "Switch Flotilla on there (add it with + if it’s missing), then relaunch." : kind.why)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            trailing.frame(minWidth: 112, alignment: .trailing)
        }
        .padding(12)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var trailing: some View {
        switch state {
        case .off:
            if kind == .accessibility {
                Button("Open Settings", action: open)
                    .accessibilityLabel("Open \(kind.title) Settings")
            } else {
                Button("Turn On", action: open)
                    .accessibilityLabel("Turn On \(kind.title)")
            }
        case .asking:
            Button("Open Settings", action: openSettings)
                .accessibilityLabel("Open \(PrivacyPaneName.screenRecording) Settings")
        case .on:
            Label {
                Text("On")
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            .font(.system(size: 13, weight: .medium))
            .accessibilityLabel("\(kind.title) is on")
        case .asked:
            VStack(alignment: .trailing, spacing: 6) {
                Button("Open Settings", action: openSettings)
                    .accessibilityLabel("Open \(PrivacyPaneName.screenRecording) Settings")
                Button("Relaunch", action: relaunch)
                    .accessibilityLabel("Relaunch Flotilla")
            }
        }
    }
}

// MARK: - Try it

private struct TryItPage: View {
    let shortcut: HotKeyShortcut
    let worked: Bool
    let back: () -> Void
    let done: () -> Void

    @State private var held: NSEvent.ModifierFlags = []
    @State private var monitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                ShortcutKeycaps(shortcut: shortcut, held: worked ? .deviceIndependentFlagsMask : held, keyLit: worked)
                HStack(spacing: 6) {
                    if worked {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                    }
                    Text(worked ? "That’s it. The grid opens from any app." : hint)
                        .foregroundStyle(worked ? .primary : .secondary)
                }
                .font(.system(size: 12))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.primary.opacity(0.035))
            .overlay(alignment: .bottom) { Divider() }

            VStack(alignment: .leading, spacing: 8) {
                Text("Try it now")
                    .font(.system(size: 20, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Press the shortcut from any app to open the grid. To change it, choose Keyboard Shortcuts in Flotilla’s menu.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 20)

            HStack {
                Button("Back", action: back)
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .padding(24)
        }
        .onAppear(perform: startWatchingModifiers)
        .onDisappear(perform: stopWatchingModifiers)
        .onChange(of: worked) { _, worked in
            if worked { AccessibilityNotification.Announcement("That’s it. The grid opens from any app.").post() }
        }
    }

    private var hint: String {
        shortcut.modifiers == HotKeyShortcut.hyperModifiers
            ? "Hold them together, or press your Hyper key with \(shortcut.keyLabel)."
            : "Hold them together."
    }

    /// Lights each modifier while it is held. The key itself never arrives here: the global
    /// hot key takes the whole chord, opens the grid, and `worked` lights the rest.
    private func startWatchingModifiers() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            held = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            return event
        }
    }

    private func stopWatchingModifiers() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

private struct ShortcutKeycaps: View {
    let shortcut: HotKeyShortcut
    let held: NSEvent.ModifierFlags
    let keyLit: Bool

    /// Apple's order for modifier glyphs.
    private static let modifiers: [(carbon: Int, flag: NSEvent.ModifierFlags, glyph: String, name: String)] = [
        (controlKey, .control, "⌃", "Control"),
        (optionKey, .option, "⌥", "Option"),
        (shiftKey, .shift, "⇧", "Shift"),
        (cmdKey, .command, "⌘", "Command"),
    ]

    private var present: [(flag: NSEvent.ModifierFlags, glyph: String, name: String)] {
        Self.modifiers
            .filter { shortcut.modifiers & UInt32($0.carbon) != 0 }
            .map { ($0.flag, $0.glyph, $0.name) }
    }

    var body: some View {
        HStack(spacing: 7) {
            ForEach(present, id: \.glyph) { modifier in
                Keycap(label: modifier.glyph, lit: held.contains(modifier.flag))
            }
            Keycap(label: shortcut.keyLabel, lit: keyLit)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((present.map(\.name) + [shortcut.keyLabel]).joined(separator: " "))
    }
}

private struct Keycap: View {
    let label: String
    let lit: Bool

    var body: some View {
        Text(label)
            .font(.system(size: 24, weight: .medium))
            .frame(minWidth: 48, minHeight: 48)
            .padding(.horizontal, label.count > 1 ? 10 : 0)
            .foregroundStyle(lit ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(lit ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(lit ? 0 : 0.14), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(lit ? 0 : 0.10), radius: 0, y: 1)
    }
}
