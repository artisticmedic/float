import Foundation

/// What System Settings calls the two Privacy & Security lists Flotilla needs, so the copy
/// matches what people see there. macOS 27 renamed the Accessibility list.
enum PrivacyPaneName {
    static var accessibility: String {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
            ? "Device Control and Data Access"
            : "Accessibility"
    }

    static let screenRecording = "Screen & System Audio Recording"
}
