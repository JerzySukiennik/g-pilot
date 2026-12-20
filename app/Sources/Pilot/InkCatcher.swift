// G-Pilot: catches the user's drawing at the AppKit level. While ⌃⌥ is held, macOS turns a click into a secondary
// (control) click, which SwiftUI's drag gesture never sees, so the board window gets this view on top: it takes left,
// right and control drags alike while drawing and lets everything through otherwise.
import AppKit

final class InkCatcher: NSView {
    weak var board: Board?
    private var stroking = false

    override var isFlipped: Bool { true }

    @MainActor private var drawing: Bool { board?.drawing ?? false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        MainActor.assumeIsolated { drawing } ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    private func point(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: p.y)
    }

    private func begin(_ e: NSEvent) {
        stroking = true
        let p = point(e)
        MainActor.assumeIsolated { board?.stroke(p, start: true) }
    }

    private func move(_ e: NSEvent) {
        guard stroking else { return begin(e) }
        let p = point(e)
        MainActor.assumeIsolated { board?.stroke(p, start: false) }
    }

    override func mouseDown(with e: NSEvent) { begin(e) }
    override func rightMouseDown(with e: NSEvent) { begin(e) }
    override func otherMouseDown(with e: NSEvent) { begin(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseUp(with e: NSEvent) { stroking = false }
    override func rightMouseUp(with e: NSEvent) { stroking = false }
    override func otherMouseUp(with e: NSEvent) { stroking = false }
}
