// G-Pilot: Pilot's own pointer, a HUD flight path marker that rides on the cursor while the autopilot is engaged.
import AppKit
import QuartzCore

@MainActor
final class Marker {
    private let size: CGFloat = 56
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.contentView = symbolView
        p.alphaValue = 0
        return p
    }()

    private lazy var symbol: CALayer = {
        let l = CALayer()
        l.frame = CGRect(x: 0, y: 0, width: size, height: size)
        let path = CGMutablePath()
        let c = CGPoint(x: size / 2, y: size / 2)
        path.addEllipse(in: CGRect(x: c.x - 7, y: c.y - 7, width: 14, height: 14))
        path.move(to: CGPoint(x: c.x - 18, y: c.y)); path.addLine(to: CGPoint(x: c.x - 7, y: c.y))
        path.move(to: CGPoint(x: c.x + 7, y: c.y)); path.addLine(to: CGPoint(x: c.x + 18, y: c.y))
        path.move(to: CGPoint(x: c.x, y: c.y + 7)); path.addLine(to: CGPoint(x: c.x, y: c.y + 14))
        for (width, color) in [(4.5, NSColor(white: 0.08, alpha: 0.85)), (2.0, Palette.amberNS)] {
            let s = CAShapeLayer()
            s.frame = l.bounds
            s.path = path
            s.fillColor = nil
            s.strokeColor = color.cgColor
            s.lineWidth = width
            s.lineCap = .round
            l.addSublayer(s)
        }
        return l
    }()

    private lazy var symbolView: NSView = {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        v.wantsLayer = true
        v.layer?.addSublayer(symbol)
        return v
    }()

    private func origin(for p: CGPoint) -> NSPoint {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return NSPoint(x: p.x - size / 2, y: h - p.y - size / 2)
    }

    func show(at p: CGPoint) {
        panel.setFrameOrigin(origin(for: p))
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
        capture(from: 1.8)
    }

    func move(to p: CGPoint) {
        panel.setFrameOrigin(origin(for: p))
    }

    func glide(from a: CGPoint, to b: CGPoint, speed: Double) async {
        let d = hypot(b.x - a.x, b.y - a.y)
        let duration = min(0.75, max(0.14, d / speed))
        let steps = max(3, Int(duration * 90))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            move(to: CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e))
            try? await Task.sleep(nanoseconds: UInt64(duration / Double(steps) * 1_000_000_000))
        }
        capture()
    }

    func capture(from scale: CGFloat = 1.55) {
        let a = CASpringAnimation(keyPath: "transform.scale")
        a.fromValue = scale
        a.toValue = 1
        a.mass = 1
        a.stiffness = 420
        a.damping = 2 * sqrt(420)
        a.duration = a.settlingDuration
        symbol.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        symbol.position = CGPoint(x: size / 2, y: size / 2)
        symbol.add(a, forKey: "capture")
    }

    func hide() {
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; panel.animator().alphaValue = 0 }) {
            MainActor.assumeIsolated { if self.panel.alphaValue == 0 { self.panel.orderOut(nil) } }
        }
    }
}
