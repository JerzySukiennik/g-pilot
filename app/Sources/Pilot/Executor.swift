// G-Pilot: turns actions into real mouse and keyboard events, with a gliding cursor and every event tagged as Pilot's own.
import AppKit
import CoreGraphics

@MainActor
final class Executor {
    static let tag: Int64 = 0x4750_4C54

    var speed: Double = 2400
    var maxGlide: Double = 0.32
    var shouldAbort: () -> Bool = { false }
    var onMove: (CGPoint) -> Void = { _ in }
    var onClick: (CGPoint) -> Void = { _ in }
    private(set) var lastPosted = CGPoint.zero
    private(set) var lastPostedAt = Date.distantPast

    private let source: CGEventSource? = {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.userData = Executor.tag
        return s
    }()

    static var allowed: Bool { AXIsProcessTrusted() }

    var screen: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    func point(_ x: Int, _ y: Int) -> CGPoint {
        let r = screen
        let px = r.minX + CGFloat(x) / 1000 * r.width
        let py = r.minY + CGFloat(y) / 1000 * r.height
        return CGPoint(x: min(max(px, r.minX + 1), r.maxX - 2), y: min(max(py, r.minY + 1), r.maxY - 2))
    }

    func current() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func post(_ e: CGEvent?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        e.post(tap: .cghidEventTap)
        if e.type == .mouseMoved || e.type == .leftMouseDragged {
            lastPosted = e.location
            lastPostedAt = Date()
        }
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        if shouldAbort() { throw PilotError.aborted }
    }

    func glide(to p: CGPoint, dragging: Bool = false) async throws {
        let a = current()
        let dx = p.x - a.x, dy = p.y - a.y
        let d = hypot(dx, dy)
        if d < 1 { onMove(p); return }
        let duration = min(maxGlide, max(0.08, d / speed))
        let bend = min(60, d * 0.08)
        let c = CGPoint(x: (a.x + p.x) / 2 - dy / d * bend, y: (a.y + p.y) / 2 + dx / d * bend)
        // Driven by the clock, not by a step count: Task.sleep overshoots, so fixed steps made a 0.32 s glide last 0.6 s.
        let start = Date()
        while true {
            let t = min(1, Date().timeIntervalSince(start) / duration)
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            let u = 1 - e
            let q = CGPoint(x: u * u * a.x + 2 * u * e * c.x + e * e * p.x,
                            y: u * u * a.y + 2 * u * e * c.y + e * e * p.y)
            post(CGEvent(mouseEventSource: source, mouseType: dragging ? .leftMouseDragged : .mouseMoved,
                         mouseCursorPosition: q, mouseButton: .left))
            onMove(q)
            if t >= 1 { break }
            try await pause(0.008)
        }
    }

    // MARK: separate pointer

    /// The pilot clicks without taking Jurek's mouse: only its own pointer glides; the element is pressed through
    /// Accessibility, and where that is not possible a real click happens with the cursor put straight back.
    /// (Posting mouse events to the app's pid was tried first: Calculator ignored them.)
    var ownCursor = true
    /// Where the pilot's pointer is drawn now (the Marker); its glides start there.
    var pilotPointer: () -> CGPoint? = { nil }

    /// Only the pilot's pointer moves; nothing is posted, the real cursor stays where the user left it.
    private func glidePointer(to p: CGPoint) async throws {
        let a = pilotPointer() ?? current()
        let dx = p.x - a.x, dy = p.y - a.y
        let d = hypot(dx, dy)
        if d < 1 { onMove(p); return }
        let duration = min(maxGlide, max(0.08, d / speed))
        let bend = min(60, d * 0.08)
        let c = CGPoint(x: (a.x + p.x) / 2 - dy / d * bend, y: (a.y + p.y) / 2 + dx / d * bend)
        let start = Date()
        while true {
            let t = min(1, Date().timeIntervalSince(start) / duration)
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            let u = 1 - e
            onMove(CGPoint(x: u * u * a.x + 2 * u * e * c.x + e * e * p.x, y: u * u * a.y + 2 * u * e * c.y + e * e * p.y))
            if t >= 1 { break }
            try await pause(0.008)
        }
    }

    /// Presses the element under a point through Accessibility (buttons, links, menu items, checkboxes, tabs), or
    /// focuses it when it is a text field. No mouse at all. Walks up a few parents from the deepest element.
    private func press(at p: CGPoint, right: Bool) -> Bool {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success,
              var cur = el else { return false }
        var pid: pid_t = 0
        AXUIElementGetPid(cur, &pid)
        if pid == getpid() { return false }
        for _ in 0..<4 {
            var names: CFArray?
            let actions = (AXUIElementCopyActionNames(cur, &names) == .success ? names as? [String] : nil) ?? []
            if right {
                if actions.contains(kAXShowMenuAction as String) { return AXUIElementPerformAction(cur, kAXShowMenuAction as CFString) == .success }
            } else {
                if actions.contains(kAXPressAction as String) { return AXUIElementPerformAction(cur, kAXPressAction as CFString) == .success }
                var role: CFTypeRef?
                AXUIElementCopyAttributeValue(cur, kAXRoleAttribute as CFString, &role)
                if let r = role as? String, ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(r) {
                    return AXUIElementSetAttributeValue(cur, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                }
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &parent) == .success, let parent,
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            var prole: CFTypeRef?
            AXUIElementCopyAttributeValue(parent as! AXUIElement, kAXRoleAttribute as CFString, &prole)
            if let r = prole as? String, ["AXWindow", "AXApplication", "AXScrollArea", "AXWebArea"].contains(r) { break }
            cur = parent as! AXUIElement
        }
        return false
    }

    /// A real click at the point with the cursor put straight back where the user had it (it only blinks there).
    private func clickAndReturn(_ p: CGPoint, count: Int, right: Bool) async throws {
        let home = current()
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = right
            ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for n in 1...count {
            let d = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            post(d)
            try await Task.sleep(nanoseconds: 35_000_000)
            let u = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            post(u)
            if n < count { try await Task.sleep(nanoseconds: 60_000_000) }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        CGWarpMouseCursorPosition(home)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func click(_ p: CGPoint, count: Int = 1, right: Bool = false) async throws {
        if ownCursor {
            try await glidePointer(to: p)
            try await pause(0.04)
            onClick(p)
            if count == 1, press(at: p, right: right) { return }
            try await clickAndReturn(p, count: count, right: right)
            return
        }
        try await glide(to: p)
        try await pause(0.04)
        onClick(p)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = right
            ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for n in 1...count {
            let d = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            post(d)
            try await Task.sleep(nanoseconds: 35_000_000)
            let u = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            post(u)
            if n < count { try await Task.sleep(nanoseconds: 60_000_000) }
        }
    }

    func drag(from a: CGPoint, to b: CGPoint) async throws {
        try await glide(to: a)
        onClick(a)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left))
        try await pause(0.08)
        try await glide(to: b, dragging: true)
        try await pause(0.05)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left))
    }

    /// Draws strokes with the real mouse (paint apps, canvases), then puts the cursor back where the user had it.
    func draw(_ strokes: [[CGPoint]]) async throws {
        let home = current()
        for s in strokes where s.count >= 2 {
            post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: s[0], mouseButton: .left))
            onMove(s[0])
            try await pause(0.03)
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: s[0], mouseButton: .left))
            for i in 1..<s.count {
                // Fill in between the given points so the app sees a smooth drag.
                let a = s[i - 1], b = s[i]
                let n = max(1, Int(hypot(b.x - a.x, b.y - a.y) / 6))
                for k in 1...n {
                    let t = CGFloat(k) / CGFloat(n)
                    let q = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                    post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: q, mouseButton: .left))
                    onMove(q)
                    try await pause(0.006)
                }
            }
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: s[s.count - 1], mouseButton: .left))
            try await pause(0.05)
        }
        CGWarpMouseCursorPosition(home)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func scroll(at p: CGPoint, direction: String, amount: Int) async throws {
        let home = current()
        if ownCursor {
            try await glidePointer(to: p)
            CGWarpMouseCursorPosition(p)
        } else {
            try await glide(to: p)
        }
        let lines = amount * 3
        let (v, h): (Int32, Int32) = {
            switch direction {
            case "up": return (1, 0)
            case "left": return (0, 1)
            case "right": return (0, -1)
            default: return (-1, 0)
            }
        }()
        // Up to 8 lines per wheel event: the same distance in a tenth of the events.
        var left = lines
        while left > 0 {
            let n = Int32(min(8, left))
            post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: v * n, wheel2: h * n, wheel3: 0))
            left -= Int(n)
            try await pause(0.012)
        }
        if ownCursor {
            try await Task.sleep(nanoseconds: 20_000_000)
            CGWarpMouseCursorPosition(home)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    func type(_ text: String) async throws {
        for ch in text {
            if ch == "\n" { try await press(36, []); continue }
            var units = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.flags = []
                e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                post(e)
            }
            try await pause(0.012)
        }
    }

    func key(_ combo: String) async throws {
        var flags: CGEventFlags = []
        var code: CGKeyCode?
        for part in combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+") {
            switch part {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "fn": flags.insert(.maskSecondaryFn)
            default: code = Self.keyCodes[String(part)]
            }
        }
        guard let code else { throw PilotError.message("Nieznany klawisz: \(combo)") }
        try await press(code, flags)
    }

    private func press(_ code: CGKeyCode, _ flags: CGEventFlags) async throws {
        let d = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        d?.flags = flags
        post(d)
        try await Task.sleep(nanoseconds: 30_000_000)
        let u = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        u?.flags = flags
        post(u)
        try await pause(0.03)
    }

    nonisolated static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
            "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
            ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "forwarddelete": 117, "del": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "arrowleft": 123, "arrowright": 124, "arrowdown": 125, "arrowup": 126
        ]
        let f: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, c) in f.enumerated() { m["f\(i + 1)"] = c }
        return m
    }()
}
