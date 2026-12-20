// G-Pilot: the pilot's own pointer (design/SPEC.md, "Czarny i cichy"): a rounded white arrow about 1.3 times the
// system pointer, a short tapered trail while it moves fast, a press and a ring when it clicks, breathing rings while it
// thinks, 40 % while paused and a shake when it cannot find the target.
// Coordinates are global screen points with the origin at the top-left of the main display (the same as Executor).
import AppKit
import QuartzCore

@MainActor
final class Marker {
    /// True when the screen around a point is light; the trail and the rings turn dark there.
    var isLight: (CGRect) -> Bool = { _ in false }

    private static let scale: CGFloat = 1.3
    private static let trailSeconds: CFTimeInterval = 0.14

    private lazy var window: NSPanel = {
        let frame = NSScreen.screens.first?.frame ?? .zero
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        // AppKit owns the view's own layer (and its flipping), so everything lives in a sublayer with a top-left origin.
        root.frame = view.bounds
        view.layer?.addSublayer(root)
        p.contentView = view
        return p
    }()

    private lazy var root: CALayer = {
        let l = CALayer()
        l.isGeometryFlipped = true
        l.frame = NSScreen.screens.first?.frame.size.rect ?? .zero
        l.addSublayer(trailGradient)
        l.addSublayer(rings)
        l.addSublayer(pointer)
        return l
    }()

    /// The arrow, anchored at its tip.
    private lazy var pointer: CALayer = {
        let l = CALayer()
        l.bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
        l.anchorPoint = .zero
        l.opacity = 0
        var t = CGAffineTransform(scaleX: Self.scale, y: Self.scale)
        guard let arrow = Self.arrowPath.copy(using: &t) else { return l }
        for (fill, width) in [(NSColor(white: 0, alpha: 0.7), 5.5), (NSColor.white, 2.6)] {
            let s = CAShapeLayer()
            s.path = arrow
            s.fillColor = fill.cgColor
            s.strokeColor = fill.cgColor
            s.lineWidth = width * Self.scale
            s.lineJoin = .round
            l.addSublayer(s)
        }
        l.shadowPath = arrow
        l.shadowColor = NSColor.black.cgColor
        l.shadowOpacity = 0.35
        l.shadowRadius = 1.5
        l.shadowOffset = CGSize(width: 0, height: 1.5)
        return l
    }()

    private static let arrowPath: CGPath = {
        let p = CGMutablePath()
        p.move(to: .zero)
        p.addLine(to: CGPoint(x: 19.5, y: 7.4))
        p.addLine(to: CGPoint(x: 11, y: 10.8))
        p.addLine(to: CGPoint(x: 7.6, y: 19.4))
        p.closeSubpath()
        return p
    }()

    private lazy var trailShape = CAShapeLayer()
    private lazy var trailGradient: CAGradientLayer = {
        let g = CAGradientLayer()
        g.frame = NSScreen.screens.first?.frame.size.rect ?? .zero
        g.type = .axial
        g.mask = trailShape
        trailShape.frame = g.bounds
        return g
    }()

    private lazy var rings: CALayer = {
        let l = CALayer()
        l.opacity = 0
        for (r, w, a) in [(CGFloat(20), CGFloat(6), Float(0.18)), (13, 2, 0.3)] {
            let c = CAShapeLayer()
            c.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
            c.fillColor = nil
            c.lineWidth = w
            c.opacity = a
            l.addSublayer(c)
        }
        return l
    }()

    private var position = CGPoint.zero
    private var history: [(p: CGPoint, t: CFTimeInterval)] = []
    private var tick: Timer?
    private var shown = false
    private var paused = false
    private var lightAt = (p: CGPoint(x: -999, y: -999), light: false)

    // MARK: API used by Pilot

    func show(at p: CGPoint) {
        window.orderFrontRegardless()
        history.removeAll()
        place(p, track: false)
        shown = true
        fade(pointer, to: paused ? 0.4 : 1, duration: 0.15)
    }

    /// Follows the real pointer while Executor glides it.
    func move(to p: CGPoint) {
        if !shown { show(at: p) }
        place(p, track: true)
    }

    /// Flies on its own (the "only show" mode): critically damped springs on x and y, response from the distance.
    func glide(from a: CGPoint, to b: CGPoint, speed: Double) async {
        if !shown { show(at: a) }
        let d = hypot(b.x - a.x, b.y - a.y)
        if Look.reduceMotion {
            fade(pointer, to: 0, duration: 0.06)
            place(b, track: false)
            fade(pointer, to: 1, duration: 0.12)
            return
        }
        let response = min(0.55, max(0.22, 0.18 + d / 2400))
        let k = pow(2 * .pi / response, 2), c = 4 * .pi / response
        var p = a, v = CGPoint.zero
        var last = CACurrentMediaTime()
        while hypot(b.x - p.x, b.y - p.y) > 0.5 || hypot(v.x, v.y) > 8 {
            try? await Task.sleep(nanoseconds: 8_000_000)
            let now = CACurrentMediaTime(), dt = min(0.032, now - last)
            last = now
            v.x += (-k * (p.x - b.x) - c * v.x) * dt
            v.y += (-k * (p.y - b.y) - c * v.y) * dt
            p.x += v.x * dt
            p.y += v.y * dt
            place(p, track: true)
            if Task.isCancelled { return }
        }
        place(b, track: true)
        capture()
    }

    /// The click: a press to 0.88 and a spring back, and a ring that grows and fades at the tip.
    func capture(from scale: CGFloat = 1.55) {
        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1, 0.88]
        press.keyTimes = [0, 1]
        press.duration = 0.06
        press.timingFunction = CAMediaTimingFunction(name: .easeOut)
        let back = CASpringAnimation(keyPath: "transform.scale")
        back.fromValue = 0.88
        back.toValue = 1
        back.mass = 1
        back.stiffness = pow(2 * .pi / 0.2, 2)
        back.damping = 2 * 0.8 * sqrt(back.stiffness)
        back.beginTime = 0.06
        back.duration = back.settlingDuration
        let group = CAAnimationGroup()
        group.animations = [press, back]
        group.duration = 0.06 + back.duration
        pointer.add(group, forKey: "press")

        let light = isLight(around: position)
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -22, y: -22, width: 44, height: 44), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = (light ? NSColor(white: 0.07, alpha: 1) : NSColor.white).cgColor
        ring.lineWidth = 2
        ring.position = position
        ring.opacity = 0
        root.insertSublayer(ring, below: pointer)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 12.0 / 22
        grow.toValue = 1
        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = 0.35
        fadeOut.toValue = 0
        let pulse = CAAnimationGroup()
        pulse.animations = [grow, fadeOut]
        pulse.duration = 0.26
        pulse.timingFunction = CAMediaTimingFunction(controlPoints: 0.165, 0.84, 0.44, 1)
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(pulse, forKey: "pulse")
        CATransaction.commit()
    }

    func hide() {
        shown = false
        think(false)
        trailShape.path = nil
        fade(pointer, to: 0, duration: 0.15) { [weak self] in
            guard let self, !self.shown else { return }
            self.window.orderOut(nil)
        }
    }

    /// Waiting for the model: two rings around the tip breathe between 60 % and 100 % (1.6 s).
    func think(_ on: Bool) {
        rings.removeAnimation(forKey: "breathe")
        if on {
            let light = isLight(around: position)
            for case let c as CAShapeLayer in rings.sublayers ?? [] {
                c.strokeColor = (light ? NSColor(white: 0.07, alpha: 1) : NSColor.white).cgColor
            }
            if !Look.reduceMotion {
                let b = CABasicAnimation(keyPath: "opacity")
                b.fromValue = 0.6
                b.toValue = 1
                b.duration = 0.8
                b.autoreverses = true
                b.repeatCount = .infinity
                b.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                rings.add(b, forKey: "breathe")
            }
        }
        fade(rings, to: on && shown ? 1 : 0, duration: 0.2)
    }

    /// Jurek took the mouse: the pointer stays where it stopped at 40 %.
    func pause(_ on: Bool) {
        paused = on
        trailShape.path = nil
        if shown { fade(pointer, to: on ? 0.4 : 1, duration: 0.2) }
    }

    /// The target is not on the screen: three small shakes in 300 ms.
    func shake() {
        let s = CAKeyframeAnimation(keyPath: "transform.translation.x")
        s.values = [0, 4, -4, 3, -3, 1.5, 0]
        s.duration = 0.3
        s.isAdditive = true
        pointer.add(s, forKey: "shake")
    }

    var current: CGPoint { position }

    // MARK: drawing

    private func place(_ p: CGPoint, track: Bool) {
        position = p
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pointer.position = p
        rings.position = p
        CATransaction.commit()
        guard track, !paused, !Look.reduceMotion else { return }
        history.append((p, CACurrentMediaTime()))
        drawTrail()
        if tick == nil {
            tick = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.drawTrail() }
            }
        }
    }

    /// The tip positions of the last 140 ms as one tapered polygon, 0.6 pt at the tail and 5 pt at the head, filled
    /// with a gradient from 0 % to 32 %. It shrinks into the tip on its own once the pointer stops.
    private func drawTrail() {
        let now = CACurrentMediaTime()
        history.removeAll { now - $0.t > Self.trailSeconds }
        let pts = history.map(\.p)
        let length = zip(pts, pts.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard pts.count > 2, length > 300 * Self.trailSeconds * 0.5 else {
            trailShape.path = nil
            if history.isEmpty { tick?.invalidate(); tick = nil }
            return
        }
        var left: [CGPoint] = [], right: [CGPoint] = []
        for i in pts.indices {
            let a = pts[max(0, i - 1)], b = pts[min(pts.count - 1, i + 1)]
            let dx = b.x - a.x, dy = b.y - a.y, len = max(0.001, hypot(dx, dy))
            let w = 0.3 + 2.2 * CGFloat(i) / CGFloat(pts.count - 1)
            left.append(CGPoint(x: pts[i].x - dy / len * w, y: pts[i].y + dx / len * w))
            right.append(CGPoint(x: pts[i].x + dy / len * w, y: pts[i].y - dx / len * w))
        }
        let path = CGMutablePath()
        path.addLines(between: left + right.reversed())
        path.closeSubpath()
        trailShape.path = path
        let size = trailGradient.bounds.size
        let tail = pts.first!, head = pts.last!
        let light = isLight(around: head)
        let ink = light ? NSColor(white: 0.07, alpha: 1) : NSColor.white
        trailGradient.colors = [ink.withAlphaComponent(0).cgColor, ink.withAlphaComponent(0.32).cgColor]
        // The gradient lives in a flipped root, so unit coordinates follow the same top-left origin.
        trailGradient.startPoint = CGPoint(x: tail.x / size.width, y: tail.y / size.height)
        trailGradient.endPoint = CGPoint(x: head.x / size.width, y: head.y / size.height)
    }

    private func isLight(around p: CGPoint) -> Bool {
        if hypot(p.x - lightAt.p.x, p.y - lightAt.p.y) < 60 { return lightAt.light }
        let light = isLight(CGRect(x: p.x - 30, y: p.y - 30, width: 60, height: 60))
        lightAt = (p, light)
        return light
    }

    private func fade(_ layer: CALayer, to value: Float, duration: CFTimeInterval, done: (() -> Void)? = nil) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = layer.presentation()?.opacity ?? layer.opacity
        a.toValue = value
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: value > (layer.presentation()?.opacity ?? 0) ? .easeOut : .easeIn)
        CATransaction.begin()
        CATransaction.setCompletionBlock { done?() }
        layer.opacity = value
        layer.add(a, forKey: "fade")
        CATransaction.commit()
    }
}

private extension CGSize {
    var rect: CGRect { CGRect(origin: .zero, size: self) }
}
