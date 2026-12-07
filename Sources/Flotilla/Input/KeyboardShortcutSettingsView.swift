import AppKit
import Carbon.HIToolbox
import SwiftUI

/// User-facing preferences for Flotilla's native global commands.
struct KeyboardShortcutSettingsView: View {
    @ObservedObject var settings: HotKeySettings
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                ForEach(FleetCommand.allCases) { command in
                    HStack(alignment: .center, spacing: 20) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(command.title)
                            Text(command.help)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 24)
                        ShortcutRecorder(
                            shortcut: settings.shortcut(for: command),
                            onChange: { update($0, for: command) }
                        )
                        .frame(width: 130, height: 28)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Global Keyboard Shortcuts")
            } footer: {
                Text("Click a shortcut, then press a new key combination. Press Escape to cancel.")
            }

            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 245)
    }

    private func update(_ shortcut: HotKeyShortcut, for command: FleetCommand) {
        switch settings.set(shortcut, for: command) {
        case .success:
            message = nil
        case let .conflictsWith(conflict):
            message = "That shortcut is already assigned to \(conflict.title)."
        case .registrationFailed:
            message = "macOS or another application is already using that shortcut."
        }
    }
}

/// A compact native shortcut recorder. It becomes first responder when clicked,
/// captures the next modified key press, and leaves global registration to the store.
private struct ShortcutRecorder: NSViewRepresentable {
    let shortcut: HotKeyShortcut
    let onChange: (HotKeyShortcut) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton()
        button.onChange = onChange
        button.shortcut = shortcut
        return button
    }

    func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.onChange = onChange
        button.shortcut = shortcut
    }
}

private final class ShortcutRecorderButton: NSButton {
    var shortcut: HotKeyShortcut = FleetCommand.showFleet.defaultShortcut {
        didSet { if !isRecording { title = shortcut.displayName } }
    }
    var onChange: ((HotKeyShortcut) -> Void)?

    private var isRecording = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = shortcut.displayName
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(beginRecording)
        toolTip = "Click, then press a global keyboard shortcut"
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override var acceptsFirstResponder: Bool { true }

    @objc private func beginRecording() {
        isRecording = true
        title = "Type shortcut…"
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        if event.keyCode == UInt16(kVK_Escape) {
            finishRecording()
            return
        }

        guard let captured = HotKeyShortcut.from(event) else {
            NSSound.beep()
            title = "Add a modifier"
            return
        }

        finishRecording()
        onChange?(captured)
    }

    override func resignFirstResponder() -> Bool {
        finishRecording()
        return super.resignFirstResponder()
    }

    private func finishRecording() {
        isRecording = false
        title = shortcut.displayName
    }
}
