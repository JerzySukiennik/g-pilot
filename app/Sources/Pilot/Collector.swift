// G-Pilot: lessons for the student, collected in the background while Jurek uses the Mac (M3). Every few seconds,
// when the screen changed and he was active, a 1280 px screenshot plus every named element of the front app from the
// Accessibility tree (role, label, frame). Each element is a ready answer to "where is X"; elements from other
// screens become "not here" examples. Private: chats, mail, passwords and payment apps are never captured, nothing is
// captured while a password field is focused, and the files stay on this Mac until they go to a private Kaggle dataset.
import AppKit
import ScreenCaptureKit

@MainActor
final class Collector {
    static let skipApps: Set<String> = [
        "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "com.apple.mail", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "ru.keepcoder.Telegram", "com.facebook.archon", "com.microsoft.teams2", "us.zoom.xos", "com.apple.FaceTime",
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7",
        "com.apple.systempreferences", "com.apple.Wallet", "com.parsecgaming.parsec", "com.apple.ScreenSharing"
    ]
    private static let actionable: Set<String> = [
        "AXButton", "AXMenuBarItem", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXLink", "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox", "AXTab", "AXDisclosureTriangle", "AXSlider",
        "AXImage", "AXStaticText", "AXCell", "AXRow", "AXToolbarButton", "AXDockItem", "AXSegmentedControl", "AXIncrementor"
    ]

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "collect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "collect"); newValue ? start() : stop() }
    }
    /// The pilot is acting: its own clicks would teach nothing new, so skip those moments.
    var paused: () -> Bool = { false }

    private var loop: Task<Void, Never>?
    private var lastHash: UInt64 = 0
    private(set) var saved = 0

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("G-Pilot/lessons")
    }

    func start() {
        guard enabled, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                await self?.tick()
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private func tick() async {
        guard enabled, !paused(), AXIsProcessTrusted() else { return }
        // Only while Jurek is at the Mac (some input in the last 2 minutes).
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle < 120, let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier, !Self.skipApps.contains(bundle),
              bundle != Bundle.main.bundleIdentifier, !Safety.focusedIsSecure() else { return }
        guard let image = await Self.capture() else { return }
        let hash = Self.thumbHash(image)
        guard hash != lastHash else { return }
        lastHash = hash
        let pid = app.processIdentifier
        let elements = await Task.detached(priority: .utility) { Self.elements(pid: pid) }.value
        guard elements.count >= 5 else { return }
        save(image: image, elements: elements, app: app.localizedName ?? bundle, bundle: bundle)
    }

    private func save(image: CGImage, elements: [[String: Any]], app: String, bundle: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        let day = Self.folder.appendingPathComponent(f.string(from: Date()))
        try? FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        f.dateFormat = "HHmmss"
        let name = f.string(from: Date())
        let rep = NSBitmapImageRep(cgImage: image)
        guard let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return }
        try? jpg.write(to: day.appendingPathComponent(name + ".jpg"))
        let screen = CGDisplayBounds(CGMainDisplayID())
        let meta: [String: Any] = [
            "app": app, "bundle": bundle, "time": ISO8601DateFormatter().string(from: Date()),
            "screen": [screen.width, screen.height], "image": [image.width, image.height], "elements": elements
        ]
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]) {
            try? data.write(to: day.appendingPathComponent(name + ".json"))
        }
        saved += 1
    }

    /// The main display at 1280 px wide without G-Pilot's own windows.
    private static func capture() async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
        let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let cfg = SCStreamConfiguration()
        cfg.width = 1280
        cfg.height = Int((1280.0 * Double(display.height) / Double(display.width)).rounded())
        cfg.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingApplications: me, exceptingWindows: []),
                                                           configuration: cfg)
    }

    /// 16×10 grey thumbnail as 64 bits of "brighter than average": the same screen gives the same hash.
    private static func thumbHash(_ image: CGImage) -> UInt64 {
        let w = 16, h = 10
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return 0 }
        let px = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h))
        let mean = px.reduce(0) { $0 + Int($1) } / px.count
        var hash: UInt64 = 0
        for (i, v) in px.prefix(64).enumerated() where Int(v) > mean { hash |= 1 << UInt64(i) }
        return hash
    }

    private nonisolated static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private nonisolated static func text(_ el: AXUIElement, _ name: String) -> String {
        ((attr(el, name) as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Named, visible elements of the front app's focused window and its menu bar (at most 600 nodes or 1.5 s).
    nonisolated static func elements(pid: pid_t) -> [[String: Any]] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var roots: [AXUIElement] = []
        if let w = attr(app, kAXFocusedWindowAttribute as String), CFGetTypeID(w) == AXUIElementGetTypeID() { roots.append(w as! AXUIElement) }
        if let m = attr(app, kAXMenuBarAttribute as String), CFGetTypeID(m) == AXUIElementGetTypeID() { roots.append(m as! AXUIElement) }
        let screen = CGDisplayBounds(CGMainDisplayID())
        let deadline = Date().addingTimeInterval(1.5)
        var queue: [(AXUIElement, Int)] = roots.map { ($0, 0) }
        var out: [[String: Any]] = []
        var visited = 0
        while !queue.isEmpty, visited < 600, Date() < deadline {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role = text(el, kAXRoleAttribute as String)
            if role == "AXSecureTextField" { continue }
            if actionable.contains(role), let pos = attr(el, kAXPositionAttribute as String), let size = attr(el, kAXSizeAttribute as String) {
                var p = CGPoint.zero, s = CGSize.zero
                AXValueGetValue(pos as! AXValue, .cgPoint, &p)
                AXValueGetValue(size as! AXValue, .cgSize, &s)
                let frame = CGRect(origin: p, size: s)
                var label = text(el, kAXTitleAttribute as String)
                if label.isEmpty { label = text(el, kAXDescriptionAttribute as String) }
                if label.isEmpty, role == "AXStaticText" || role == "AXLink" || role == "AXCell" {
                    label = String(((attr(el, kAXValueAttribute as String) as? String) ?? "").prefix(80))
                }
                if label.isEmpty { label = text(el, kAXHelpAttribute as String) }
                if !label.isEmpty, label.count <= 80, s.width >= 4, s.height >= 4, s.width < screen.width * 0.9, screen.contains(frame) {
                    out.append(["role": role, "subrole": text(el, kAXSubroleAttribute as String), "label": label,
                                "frame": [Int(p.x), Int(p.y), Int(s.width), Int(s.height)]])
                }
            }
            // Closed menus hang under menu bar items with stale frames: keep the bar items, skip what is inside.
            if role == "AXMenuBarItem" || role == "AXMenu" { continue }
            if depth < 30, let kids = attr(el, kAXChildrenAttribute as String) as? [AXUIElement] {
                queue.append(contentsOf: kids.prefix(80).map { ($0, depth + 1) })
            }
        }
        return out
    }
}
