import AppKit
import SwiftUI

// Renders the overlay grid offscreen to a PNG from fixture lanes, so the UI can be checked without
// summoning it over the owner's screen. The window is never ordered in. Run via Tools/snapshot.sh,
// which points CFFIXED_USER_HOME at a scratch directory so the thumbnail mirror never touches the
// real one. Preferences ignore that variable, so the stores get an in-memory `UserDefaults`.
//
//   snapshot <out.png> <scenario> [assets dir]
//   scenarios: four (four lanes), nine (3x3 layout check), rename (card 1 editing), empty (no windows)
// Lanes whose image is missing from the assets folder get a drawn stand-in page.

let arguments = CommandLine.arguments
guard arguments.count == 3 || arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: snapshot <out.png> <four|nine|rename|empty> [assets dir]\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1])
let scenario = arguments[2]
let assets = arguments.count == 4 ? URL(fileURLWithPath: arguments[3], isDirectory: true) : nil

let application = NSApplication.shared
application.setActivationPolicy(.prohibited)

/// A fixture screenshot from the assets folder, or a drawn stand-in page when there is none.
func thumbnail(_ name: String) -> CGImage {
    if let assets, let image = NSImage(contentsOf: assets.appendingPathComponent(name)),
       let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        return cgImage
    }
    return placeholderPage(seed: name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) })
}

/// A light page with a header bar and a few text lines, tinted per lane so tiles differ.
func placeholderPage(seed: Int) -> CGImage {
    let width = 1200, height = 750
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let hue = CGFloat((seed &* 47) % 360) / 360
    context.setFillColor(NSColor(white: 0.97, alpha: 1).cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(NSColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1).cgColor)
    context.fill(CGRect(x: 0, y: height - 90, width: width, height: 90))
    context.setFillColor(NSColor(white: 0.85, alpha: 1).cgColor)
    for line in 0..<7 {
        let lineWidth = 760 - (line * 97 + seed) % 320
        context.fill(CGRect(x: 80, y: height - 180 - line * 60, width: lineWidth, height: 22))
    }
    return context.makeImage()!
}

struct Lane {
    let name: String
    let port: Int?
    let image: String?
}

let fourLanes = [
    Lane(name: "a/b title testing", port: 3100, image: "lane1.jpg"),
    Lane(name: "pricing page copy", port: 3010, image: nil),
    Lane(name: "sidebar error notifications", port: 3020, image: "lane3.jpg"),
    Lane(name: "sign-in page redesign", port: nil, image: "lane4.jpg"),
]
let layoutLanes = fourLanes + [
    Lane(name: "sign-in, second window", port: nil, image: "lane5.jpg"),
    Lane(name: "docs search", port: nil, image: "lane6.jpg"),
    Lane(name: "agent browser", port: nil, image: "lane7.jpg"),
    Lane(name: "build setup", port: nil, image: "lane8.jpg"),
    Lane(name: "release checklist", port: nil, image: "lane9.jpg"),
]
let lanes = switch scenario {
case "nine": layoutLanes
case "empty": [Lane]()
default: fourLanes
}

let element = AXUIElementCreateApplication(getpid())
let windows: [ChromeWindow] = lanes.enumerated().map { index, lane in
    let pid = pid_t(90_000 + index)
    return ChromeWindow(
        pid: pid, appElement: element, axWindow: element,
        title: "\(lane.name) - Google Chrome for Testing", label: lane.name,
        frame: CGRect(x: 0, y: 0, width: 1728, height: 1084), isMinimized: false, slotIndex: index,
        identityKey: "pid:\(pid)", slotKey: "pid:\(pid)",
        lane: LaneInfo(surface: lane.name, workspace: "", ports: lane.port.map { [$0] } ?? [])
    )
}

/// Keeps the stores' reads and writes in memory; nothing reaches cfprefsd or disk.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func removeObject(forKey defaultName: String) { values[defaultName] = nil }
}

let defaults: UserDefaults = MemoryDefaults(suiteName: nil)!
let store = ThumbnailStore()
let metaStore = MetadataStore(defaults: defaults)
let labelStore = StatusLabelStore(defaults: defaults)
let editState = OverlayEditState()

for (window, lane) in zip(windows, lanes) {
    if let name = lane.image {
        store.setImage(window.id, key: WindowKey(pid: window.pid, windowID: 1), cgImage: thumbnail(name))
    } else {
        store.resolveUncapturable(window.id, pid: window.pid)
    }
}
if scenario == "nine" {
    let review = labelStore.create(name: "Review", colorIndex: 2)
    let blocked = labelStore.create(name: "Blocked", colorIndex: 1)
    metaStore.setStatus(review.id, for: windows[5].identityKey)
    metaStore.setStatus(blocked.id, for: windows[7].identityKey)
}
if scenario == "rename" {
    // Same seed as GridOverlayView.beginEdit for a lane that was never renamed: an empty draft.
    editState.begin(.init(slotKey: windows[0].editorKey), label: "")
}

let desktop = assets.flatMap { NSImage(contentsOf: $0.appendingPathComponent("desktop.png")) }
let size = NSScreen.main?.frame.size ?? CGSize(width: 1728, height: 1117)
let root = GridOverlayView(
    slots: windows, onRaise: { _ in }, onDismiss: {},
    store: store, metaStore: metaStore, labelStore: labelStore, editState: editState,
    mostRecentID: windows.first?.id
)
.frame(width: size.width, height: size.height)
.background { if let desktop { Image(nsImage: desktop).resizable() } }

let host = NSHostingView(rootView: root)
host.frame = CGRect(origin: .zero, size: size)
let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.contentView = host
host.layoutSubtreeIfNeeded()
RunLoop.main.run(until: Date().addingTimeInterval(0.5))

guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("no bitmap") }
host.cacheDisplay(in: host.bounds, to: bitmap)
guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("png encode failed") }
try png.write(to: output)
print("wrote \(output.path) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
