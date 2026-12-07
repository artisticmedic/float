import Foundation

enum OverlayFocusEvent: String {
    case appResigned
    case workspaceActivated
    case panelResignedKey
}

/// Keeps asynchronous work from one opening from presenting or dismissing a later one.
struct OverlaySession {
    private(set) var id: UUID?
    private(set) var presentedID: UUID?
    private(set) var isOpening = false
    private var raisingTargets: [UUID: pid_t] = [:]

    var isPresented: Bool { id != nil && id == presentedID && !isOpening }

    mutating func begin() -> UUID {
        let request = UUID()
        id = request
        isOpening = true
        return request
    }

    mutating func present(_ request: UUID) -> Bool {
        guard id == request, isOpening else { return false }
        isOpening = false
        presentedID = request
        return true
    }

    mutating func dismiss() {
        id = nil
        presentedID = nil
        isOpening = false
    }

    /// Called after focus has settled, rather than during a first-responder transition. Another
    /// app's activation dismisses even while the panel still reports key: that notice arrives a
    /// few milliseconds before Flotilla resigns, so a key check would always veto it.
    mutating func dismissIfFocusLost(_ request: UUID, event: OverlayFocusEvent, isKey: Bool,
                                    applicationHasKeyWindow: Bool, activatedPid: pid_t?) -> Bool {
        guard event != .panelResignedKey, id == request, isPresented,
              raisingTargets[request] == nil else { return false }
        if event == .appResigned, isKey || applicationHasKeyWindow { return false }
        if let activatedPid {
            guard !raisingTargets.contains(where: { $0.key != request && $0.value == activatedPid })
            else { return false }
        } else {
            guard !raisingTargets.keys.contains(where: { $0 != request }) else { return false }
        }
        dismiss()
        return true
    }

    mutating func beginRaise(targetPid: pid_t) -> UUID? {
        guard let id, isPresented, raisingTargets[id] == nil else { return nil }
        raisingTargets[id] = targetPid
        return id
    }

    /// Only the current opening's raise can clear its guard or dismiss it.
    mutating func completeRaise(_ request: UUID) -> Bool {
        guard raisingTargets.removeValue(forKey: request) != nil else { return false }
        return id == request && isPresented
    }
}
