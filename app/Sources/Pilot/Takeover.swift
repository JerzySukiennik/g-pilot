// G-Pilot: notices the user's own mouse and keyboard while Pilot is flying, so the user can always take control back.
import AppKit

@MainActor
final class Takeover {
    var onMouse: () -> Void = {}
    var onKey: (UInt16) -> Void = { _ in }
    var isOurs: (NSEvent) -> Bool = { _ in false }
    private var monitors: [Any] = []
    private var travel: CGFloat = 0
    private var travelStart = Date.distantPast

    func start() {
        guard monitors.isEmpty else { return }
        let mouse: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mouse, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.mouse(e) }
        }) { monitors.append(m) }
        if let k = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown], handler: { [weak self] e in
            MainActor.assumeIsolated { self?.key(e) }
        }) { monitors.append(k) }
    }

    func stop() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        travel = 0
    }

    private func mouse(_ e: NSEvent) {
        if isOurs(e) { return }
        if e.type == .mouseMoved {
            if Date().timeIntervalSince(travelStart) > 0.4 {
                travel = 0
                travelStart = Date()
            }
            travel += abs(e.deltaX) + abs(e.deltaY)
            if travel < 8 { return }
        }
        travel = 0
        onMouse()
    }

    private func key(_ e: NSEvent) {
        if isOurs(e) { return }
        onKey(e.keyCode)
    }
}
