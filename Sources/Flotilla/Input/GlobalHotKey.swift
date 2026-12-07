import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import os.log

/// A user-configurable Flotilla command that can own a native global shortcut.
enum FleetCommand: String, CaseIterable, Identifiable {
    case showFleet
    case jumpToRecentChrome

    var id: String { rawValue }

    var title: String {
        switch self {
        case .showFleet: "Show Fleet"
        case .jumpToRecentChrome: "Jump to Recent Chrome"
        }
    }

    var help: String {
        switch self {
        case .showFleet:
            "Toggle the Flotilla window picker."
        case .jumpToRecentChrome:
            "Raise the most recently visited Chrome window without opening Flotilla."
        }
    }

    /// Each Carbon registration needs a distinct command id under Flotilla's signature.
    var hotKeyID: UInt32 {
        switch self {
        case .showFleet: 1
        case .jumpToRecentChrome: 2
        }
    }

    var defaultShortcut: HotKeyShortcut {
        switch self {
        case .showFleet:
            HotKeyShortcut(
                keyCode: UInt32(kVK_ANSI_C),
                modifiers: HotKeyShortcut.hyperModifiers,
                keyLabel: "C"
            )
        case .jumpToRecentChrome:
            HotKeyShortcut(
                keyCode: UInt32(kVK_ANSI_R),
                modifiers: HotKeyShortcut.hyperModifiers,
                keyLabel: "R"
            )
        }
    }
}

/// The Carbon key code + modifiers persisted for one global shortcut.
struct HotKeyShortcut: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyLabel: String

    static let hyperModifiers = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    static func == (lhs: HotKeyShortcut, rhs: HotKeyShortcut) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
    }

    /// A readable macOS-style representation used by the menu and shortcut recorder.
    var displayName: String {
        var label = ""
        if modifiers & UInt32(controlKey) != 0 { label += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { label += "⌥" }
        if modifiers & UInt32(cmdKey) != 0 { label += "⌘" }
        if modifiers & UInt32(shiftKey) != 0 { label += "⇧" }
        return label + keyLabel
    }

    /// Translate an AppKit key event into the Carbon representation used by
    /// `RegisterEventHotKey`. A modifier is required so an ordinary typing key can
    /// never be captured globally.
    static func from(_ event: NSEvent) -> HotKeyShortcut? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        guard modifiers != 0 else { return nil }

        let keyCode = event.keyCode
        let label: String
        switch Int(keyCode) {
        case kVK_Return: label = "↩"
        case kVK_Tab: label = "⇥"
        case kVK_Space: label = "Space"
        case kVK_Delete: label = "⌫"
        case kVK_ForwardDelete: label = "⌦"
        case kVK_Home: label = "↖"
        case kVK_End: label = "↘"
        case kVK_PageUp: label = "⇞"
        case kVK_PageDown: label = "⇟"
        case kVK_LeftArrow: label = "←"
        case kVK_RightArrow: label = "→"
        case kVK_DownArrow: label = "↓"
        case kVK_UpArrow: label = "↑"
        case kVK_F1: label = "F1"
        case kVK_F2: label = "F2"
        case kVK_F3: label = "F3"
        case kVK_F4: label = "F4"
        case kVK_F5: label = "F5"
        case kVK_F6: label = "F6"
        case kVK_F7: label = "F7"
        case kVK_F8: label = "F8"
        case kVK_F9: label = "F9"
        case kVK_F10: label = "F10"
        case kVK_F11: label = "F11"
        case kVK_F12: label = "F12"
        case kVK_F13: label = "F13"
        case kVK_F14: label = "F14"
        case kVK_F15: label = "F15"
        case kVK_F16: label = "F16"
        case kVK_F17: label = "F17"
        case kVK_F18: label = "F18"
        case kVK_F19: label = "F19"
        case kVK_F20: label = "F20"
        default:
            guard let characters = event.charactersIgnoringModifiers,
                  !characters.isEmpty else { return nil }
            label = characters.uppercased()
        }

        return HotKeyShortcut(
            keyCode: UInt32(keyCode),
            modifiers: modifiers,
            keyLabel: label
        )
    }
}

enum HotKeyUpdateResult {
    case success
    case conflictsWith(FleetCommand)
    case registrationFailed
}

/// Persisted user configuration for Flotilla's global commands.
final class HotKeySettings: ObservableObject {
    @Published private(set) var showFleet: HotKeyShortcut
    @Published private(set) var jumpToRecentChrome: HotKeyShortcut

    /// Installed by `AppDelegate`. It attempts to update the live Carbon registration
    /// before a new value is persisted, allowing the settings UI to report an OS-level
    /// shortcut collision while keeping the previously-working shortcut active.
    var onShortcutChange: ((FleetCommand, HotKeyShortcut) -> Bool)?

    private let defaults: UserDefaults
    private static let keyPrefix = "globalShortcut.v1."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var fleet = Self.load(.showFleet, from: defaults)
        var recent = Self.load(.jumpToRecentChrome, from: defaults)
        // Heal a manually-edited/corrupt defaults domain that assigns one chord twice.
        if recent == fleet {
            if recent != FleetCommand.jumpToRecentChrome.defaultShortcut {
                recent = FleetCommand.jumpToRecentChrome.defaultShortcut
            } else {
                fleet = FleetCommand.showFleet.defaultShortcut
            }
        }
        self.showFleet = fleet
        self.jumpToRecentChrome = recent
    }

    func shortcut(for command: FleetCommand) -> HotKeyShortcut {
        switch command {
        case .showFleet: showFleet
        case .jumpToRecentChrome: jumpToRecentChrome
        }
    }

    @discardableResult
    func set(_ shortcut: HotKeyShortcut, for command: FleetCommand) -> HotKeyUpdateResult {
        if let conflict = FleetCommand.allCases.first(where: {
            $0 != command && self.shortcut(for: $0) == shortcut
        }) {
            return .conflictsWith(conflict)
        }

        guard onShortcutChange?(command, shortcut) != false else {
            return .registrationFailed
        }

        switch command {
        case .showFleet: showFleet = shortcut
        case .jumpToRecentChrome: jumpToRecentChrome = shortcut
        }
        Self.save(shortcut, for: command, to: defaults)
        return .success
    }

    private static func defaultsKey(for command: FleetCommand) -> String {
        keyPrefix + command.rawValue
    }

    private static func load(_ command: FleetCommand, from defaults: UserDefaults) -> HotKeyShortcut {
        guard let data = defaults.data(forKey: defaultsKey(for: command)),
              let shortcut = try? JSONDecoder().decode(HotKeyShortcut.self, from: data),
              shortcut.modifiers != 0,
              !shortcut.keyLabel.isEmpty else {
            return command.defaultShortcut
        }
        return shortcut
    }

    private static func save(
        _ shortcut: HotKeyShortcut,
        for command: FleetCommand,
        to defaults: UserDefaults
    ) {
        guard let data = try? JSONEncoder().encode(shortcut) else { return }
        defaults.set(data, forKey: defaultsKey(for: command))
    }
}

/// Native, system-wide hotkey backed by Carbon's `RegisterEventHotKey`.
///
/// One instance owns one `FleetCommand`. The command id and shortcut are injected,
/// so neither Hyper+C nor any other chord is special to the registration machinery.
/// Carbon fires regardless of the frontmost app and needs no additional entitlement.
final class GlobalHotKey {
    var onFire: (() -> Void)?

    let command: FleetCommand
    private(set) var shortcut: HotKeyShortcut

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?

    private static let signature: OSType = {
        Array("FLTV".utf8).reduce(0) { ($0 << 8) + OSType($1) }
    }()

    private var hotKeyID: EventHotKeyID {
        EventHotKeyID(signature: Self.signature, id: command.hotKeyID)
    }

    private let log = Logger(subsystem: "com.timgailey.flotilla", category: "hotkey")

    init(command: FleetCommand, shortcut: HotKeyShortcut) {
        self.command = command
        self.shortcut = shortcut
    }

    /// Install the event handler and register the configured chord. Idempotent.
    @discardableResult
    func register() -> Bool {
        guard hotKeyRef == nil else { return true }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            GlobalHotKey.hotKeyEventHandler,
            1,
            &eventType,
            selfPtr,
            &eventHandler
        )
        guard installStatus == noErr else {
            log.error("InstallEventHandler failed — command=\(self.command.rawValue, privacy: .public) status=\(installStatus, privacy: .public)")
            return false
        }

        var registeredRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredRef
        )
        guard registerStatus == noErr else {
            log.error("RegisterEventHotKey failed — command=\(self.command.rawValue, privacy: .public) shortcut=\(self.shortcut.displayName, privacy: .public) status=\(registerStatus, privacy: .public)")
            if let eventHandler { RemoveEventHandler(eventHandler) }
            eventHandler = nil
            return false
        }

        hotKeyRef = registeredRef
        log.info("registered — command=\(self.command.rawValue, privacy: .public) shortcut=\(self.shortcut.displayName, privacy: .public)")
        return true
    }

    /// Atomically replace the live chord. If the new chord is unavailable, restore
    /// the previous registration and report failure to the settings store.
    func updateShortcut(_ newShortcut: HotKeyShortcut) -> Bool {
        guard newShortcut != shortcut else { return true }
        let oldShortcut = shortcut
        unregister()
        shortcut = newShortcut
        if register() { return true }

        shortcut = oldShortcut
        _ = register()
        return false
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        if let eventHandler { RemoveEventHandler(eventHandler) }
        eventHandler = nil
    }

    deinit { unregister() }

    fileprivate func handleHotKeyPressed() {
        log.info("fired — command=\(self.command.rawValue, privacy: .public) shortcut=\(self.shortcut.displayName, privacy: .public)")
        onFire?()
    }

    private static let hotKeyEventHandler: EventHandlerUPP = { _, event, userData in
        guard let userData else { return OSStatus(eventNotHandledErr) }

        var firedID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &firedID
        )

        let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
        let expectedID = instance.hotKeyID
        guard status == noErr,
              firedID.id == expectedID.id,
              firedID.signature == expectedID.signature else {
            return OSStatus(eventNotHandledErr)
        }

        DispatchQueue.main.async { instance.handleHotKeyPressed() }
        return noErr
    }
}
