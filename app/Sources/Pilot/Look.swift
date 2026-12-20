// G-Pilot: the "Czarny i cichy" look from design/SPEC.md. Tokens, text written straight on the screen with a halo
// (no plates), hand-drawn marks, Jurek's ink and the voice bars. Shared by the board, the pointer and the panel.
import AppKit
import Combine
import CoreText
import SwiftUI

enum Look {
    static let raised = Color(red: 0x2A / 255, green: 0x2A / 255, blue: 0x2C / 255)
    static let ring = Color.white.opacity(0.2)
    static let inkLight = Color(red: 0x11 / 255, green: 0x11 / 255, blue: 0x11 / 255)
    static let dim = Color(red: 0x8D / 255, green: 0x8D / 255, blue: 0x93 / 255)
    static let user = Color(red: 1, green: 0x37 / 255, blue: 0x5F / 255)
    static let userCG = CGColor(red: 1, green: 0x37 / 255, blue: 0x5F / 255, alpha: 1)
    /// Mean luminance above this counts as a light background (dark ink, white halo).
    static let lightLuma: CGFloat = 0.55
    /// 38 characters per second.
    static let letter: UInt64 = 26_000_000

    /// A hand drawing a line.
    static func draw(_ d: Double) -> Animation { .timingCurve(0.65, 0, 0.35, 1, duration: d) }
    /// Things arriving.
    static func out(_ d: Double) -> Animation { .timingCurve(0.165, 0.84, 0.44, 1, duration: d) }

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// SF Pro Rounded, semibold by default: everything G-Pilot writes.
    static func nsFont(_ size: CGFloat, weight: NSFont.Weight = .semibold) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        guard let d = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: d, size: size) else { return base }
        return f
    }

    static func font(_ size: CGFloat, weight: NSFont.Weight = .semibold) -> Font { Font(nsFont(size, weight: weight)) }

    static func width(_ s: String, size: CGFloat) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: nsFont(size)]).width)
    }

    struct Line: Equatable {
        let text: String
        let width: CGFloat
    }

    private static var lineCache: [String: [Line]] = [:]

    /// Breaks `text` into lines exactly as Core Text lays it out at `width`, so each line can be written and
    /// crossed out on its own.
    static func lines(_ text: String, size: CGFloat, width: CGFloat) -> [Line] {
        let key = "\(size)|\(width)|\(text)"
        if let hit = lineCache[key] { return hit }
        let attr = NSAttributedString(string: text, attributes: [.font: nsFont(size)])
        let setter = CTFramesetterCreateWithAttributedString(attr)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let ctLines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        let ns = text as NSString
        var out = ctLines.map { line -> Line in
            let r = CTLineGetStringRange(line)
            let s = ns.substring(with: NSRange(location: r.location, length: r.length)).trimmingCharacters(in: .whitespacesAndNewlines)
            let w = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            return Line(text: s, width: ceil(CGFloat(w)))
        }
        if out.isEmpty { out = [Line(text: text, width: Self.width(text, size: size))] }
        if lineCache.count > 400 { lineCache.removeAll() }
        lineCache[key] = out
        return out
    }

    /// Line box height for a text size (titles 1.2, body 1.34).
    static func lineHeight(_ size: CGFloat) -> CGFloat { (size >= 26 ? 1.2 : 1.34) * size }
}

/// State shared by the board's pill and the panel, so only one capsule shows at the bottom of the screen.
@MainActor
final class LookState: ObservableObject {
    static let shared = LookState()
    /// The panel window is on screen (it then plays the pill's part).
    @Published var panelVisible = false
    /// The microphone is on (the panel shows live bars instead of dots while the pilot works).
    @Published var listening = false
    /// Microphone RMS 0...1, about 10 updates a second.
    var level: Float = 0
}

// MARK: halo

/// Ink colour and the halo around it, picked once from the background under the element.
struct Halo: ViewModifier {
    let light: Bool

    func body(content: Content) -> some View {
        if light {
            content
                .foregroundStyle(Look.inkLight)
                .compositingGroup()
                .shadow(color: .white, radius: 0.8)
                .shadow(color: .white.opacity(0.85), radius: 3.5)
        } else {
            content
                .foregroundStyle(.white)
                .compositingGroup()
                .shadow(color: .black.opacity(0.95), radius: 0.8)
                .shadow(color: .black.opacity(0.7), radius: 3)
                .shadow(color: .black.opacity(0.45), radius: 7, y: 2)
        }
    }
}

extension View {
    func halo(_ light: Bool) -> some View { modifier(Halo(light: light)) }
}

// MARK: written text

/// One paragraph of a written block: a title, a list item (optionally numbered, optionally done) or plain text.
struct Paragraph: Equatable {
    var text: String
    var size: CGFloat
    var number: Int? = nil
    var done = false
    var gapAfter: CGFloat = 0
}

/// A block written straight on the screen. Letters appear one by one with a pen dot after the last one; a done
/// item gets a hand-drawn strike line and drops to half opacity.
struct Written: View {
    let paragraphs: [Paragraph]
    let width: CGFloat
    let light: Bool
    @State private var shown = 0
    @State private var penGone = false
    @State private var started = false

    private static let numberColumn: CGFloat = 28

    private struct Laid {
        let index: Int
        let p: Paragraph
        let lines: [Look.Line]
        let offset: Int   // characters before this paragraph
    }

    private var laid: [Laid] {
        var off = 0
        return paragraphs.enumerated().map { i, p in
            let w = width - (p.number == nil ? 0 : Self.numberColumn)
            let ls = Look.lines(p.text, size: p.size, width: w)
            defer { off += ls.reduce(0) { $0 + $1.text.count } }
            return Laid(index: i, p: p, lines: ls, offset: off)
        }
    }

    private var total: Int { laid.reduce(0) { $0 + $1.lines.reduce(0) { $0 + $1.text.count } } }

    var body: some View {
        let blocks = laid
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks, id: \.index) { b in
                paragraph(b)
                    .padding(.bottom, b.p.gapAfter)
            }
        }
        .halo(light)
        .task(id: total) { await write() }
    }

    private func paragraph(_ b: Laid) -> some View {
        let lh = Look.lineHeight(b.p.size)
        var lineStart = b.offset
        let starts: [Int] = b.lines.map { l in defer { lineStart += l.text.count }; return lineStart }
        return HStack(alignment: .top, spacing: 0) {
            if let n = b.p.number {
                Text("\(n).")
                    .font(Look.font(b.p.size))
                    .opacity(shown > b.offset || Look.reduceMotion ? 0.45 : 0)
                    .frame(width: Self.numberColumn, height: lh, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(b.lines.enumerated()), id: \.offset) { i, l in
                    line(l, size: b.p.size, from: starts[i])
                        .frame(height: lh, alignment: .leading)
                }
            }
            .overlay(alignment: .topLeading) {
                Strike(widths: b.lines.map(\.width), size: b.p.size, done: b.p.done)
            }
            .opacity(b.p.done ? 0.5 : 1)
            .animation(.easeOut(duration: 0.2).delay(Look.reduceMotion ? 0 : 0.24), value: b.p.done)
        }
    }

    private func line(_ l: Look.Line, size: CGFloat, from start: Int) -> some View {
        let n = max(0, min(l.text.count, shown - start))
        let writing = !penGone && n > 0 && (n < l.text.count || (shown == start + n && shown < total) || (shown >= total && start + n == total))
        let prefix = String(l.text.prefix(n))
        return ZStack(alignment: .leading) {
            Text(prefix).font(Look.font(size)).fixedSize()
            if writing && n == l.text.count ? isLastLineWritten(start + n) : writing {
                Circle()
                    .frame(width: size * 0.4, height: size * 0.4)
                    .offset(x: Look.width(prefix, size: size) + size * 0.12, y: size * 0.12)
            }
        }
    }

    /// The pen stays after the very last letter until the block is done, and on a full line only while the next
    /// line has not started.
    private func isLastLineWritten(_ end: Int) -> Bool { shown == end }

    private func write() async {
        let all = total
        if Look.reduceMotion || shown >= all {
            shown = all
            penGone = true
            return
        }
        penGone = false
        while shown < all {
            shown += 1
            try? await Task.sleep(nanoseconds: Look.letter)
            if Task.isCancelled { return }
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        penGone = true
    }
}

/// Strike lines over each line of an item, drawn left to right one line after another.
private struct Strike: View {
    let widths: [CGFloat]
    let size: CGFloat
    let done: Bool
    @State private var drawn: [CGFloat] = []

    var body: some View {
        let font = Look.nsFont(size)
        let lh = Look.lineHeight(size)
        let textH = font.ascender - font.descender
        let baseline = (lh - textH) / 2 + font.ascender
        let y = baseline - font.xHeight / 2
        ZStack(alignment: .topLeading) {
            ForEach(Array(widths.enumerated()), id: \.offset) { i, w in
                Path { p in
                    p.move(to: CGPoint(x: -1, y: y + CGFloat(i) * lh))
                    p.addLine(to: CGPoint(x: w + 1, y: y + CGFloat(i) * lh + 0.5))
                }
                .trim(from: 0, to: i < drawn.count ? drawn[i] : 0)
                .stroke(style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
        .onAppear { drawn = widths.map { _ in done ? 1 : 0 } }
        .onChange(of: done) { _, now in
            if drawn.count != widths.count { drawn = widths.map { _ in 0 } }
            for i in widths.indices {
                let step = widths.count > 1 ? 0.22 : 0.32
                withAnimation(Look.reduceMotion ? .easeOut(duration: 0.15) : Look.draw(step).delay(Double(i) * 0.26)) {
                    drawn[i] = now ? 1 : 0
                }
            }
        }
    }
}

// MARK: marks

/// Ink colour for strokes on a background.
func inkColor(_ light: Bool) -> Color { light ? Look.inkLight : .white }
func haloColor(_ light: Bool) -> Color { light ? Color.white.opacity(0.9) : Color.black.opacity(0.7) }

/// A stroke with its halo under it, drawn on with `progress`.
struct InkedShape<S: Shape>: View {
    let shape: S
    let light: Bool
    var width: CGFloat = 3
    var progress: CGFloat = 1

    var body: some View {
        ZStack {
            shape.trim(from: 0, to: progress)
                .stroke(haloColor(light), style: StrokeStyle(lineWidth: width + 4, lineCap: .round, lineJoin: .round))
            shape.trim(from: 0, to: progress)
                .stroke(inkColor(light), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }
}

/// A hand-like loop: an ellipse that starts at -126° and runs 1.08 turns with the radius growing 7 %, so the ends overlap.
struct HandRing: Shape {
    let center: CGPoint
    let rx: CGFloat
    let ry: CGFloat

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let n = 64
        for i in 0...n {
            let t = CGFloat(i) / CGFloat(n)
            let a = -2.2 + t * 1.08 * 2 * .pi
            let k = 1 + t * 0.07
            let q = CGPoint(x: center.x + rx * k * cos(a), y: center.y + ry * k * sin(a))
            if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
        }
        return p
    }
}

/// A quadratic arrow body that bends to one side and stops 12 pt short of the target.
struct ArrowBody: Shape {
    let from: CGPoint
    let to: CGPoint

    var tip: CGPoint {
        let dx = to.x - from.x, dy = to.y - from.y, len = max(1, hypot(dx, dy))
        return CGPoint(x: to.x - dx / len * 12, y: to.y - dy / len * 12)
    }

    var control: CGPoint {
        let dx = to.x - from.x, dy = to.y - from.y, len = max(1, hypot(dx, dy))
        let bend = min(70, len * 0.28)
        return CGPoint(x: (from.x + tip.x) / 2 + dy / len * bend, y: (from.y + tip.y) / 2 - dx / len * bend)
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: from)
        p.addQuadCurve(to: tip, control: control)
        return p
    }
}

/// The two 13 pt strokes of an arrow head at ±29°.
struct ArrowHead: Shape {
    let body: ArrowBody

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let tip = body.tip, c = body.control
        let ang = atan2(tip.y - c.y, tip.x - c.x)
        p.move(to: CGPoint(x: tip.x - 13 * cos(ang - 0.5), y: tip.y - 13 * sin(ang - 0.5)))
        p.addLine(to: tip)
        p.addLine(to: CGPoint(x: tip.x - 13 * cos(ang + 0.5), y: tip.y - 13 * sin(ang + 0.5)))
        return p
    }
}

/// An arrow that draws itself: body in 300 ms, then the head in 120 ms.
struct DrawnArrow: View {
    let from: CGPoint
    let to: CGPoint
    let light: Bool
    @State private var body1: CGFloat = 0
    @State private var head: CGFloat = 0

    var body: some View {
        let b = ArrowBody(from: from, to: to)
        ZStack {
            InkedShape(shape: b, light: light, progress: body1)
            InkedShape(shape: ArrowHead(body: b), light: light, progress: head)
        }
        .onAppear {
            if Look.reduceMotion { body1 = 1; head = 1; return }
            withAnimation(Look.draw(0.3)) { body1 = 1 }
            withAnimation(Look.draw(0.12).delay(0.3)) { head = 1 }
        }
    }
}

/// A ring that draws itself in 420 ms.
struct DrawnRing: View {
    let center: CGPoint
    let rx: CGFloat
    let ry: CGFloat
    let light: Bool
    @State private var progress: CGFloat = 0

    var body: some View {
        InkedShape(shape: HandRing(center: center, rx: rx, ry: ry), light: light, progress: progress)
            .onAppear {
                if Look.reduceMotion { progress = 1 } else { withAnimation(Look.draw(0.42)) { progress = 1 } }
            }
    }
}

// MARK: Jurek's ink

/// Jurek's own strokes: pink, 4.5 pt, over a soft dark under-stroke so they read on any background.
struct UserInk: View {
    let points: [CGPoint]

    var body: some View {
        let path = Self.smooth(points)
        ZStack {
            path.stroke(Color.black.opacity(0.35), style: StrokeStyle(lineWidth: 9, lineCap: .round, lineJoin: .round))
            path.stroke(Look.user, style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
        }
        .allowsHitTesting(false)
    }

    static func smooth(_ pts: [CGPoint]) -> Path {
        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: first)
        guard pts.count > 2 else {
            if let last = pts.last { p.addLine(to: last == first ? CGPoint(x: first.x + 0.01, y: first.y) : last) }
            return p
        }
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            p.addQuadCurve(to: mid, control: pts[i])
        }
        p.addLine(to: pts[pts.count - 1])
        return p
    }
}

// MARK: voice bars

/// The pill's content while the microphone is on: 7 white bars driven by the level (attack 60 ms, release 140 ms),
/// or 7 still dots when quiet. Redraws at 30 fps only while the microphone is live.
struct VoiceBars: View {
    let live: Bool
    @State private var smooth = Smoother()

    final class Smoother {
        var levels = [CGFloat](repeating: 3, count: 7)
        var last = Date()
    }

    private static let shape: [CGFloat] = [0.35, 0.65, 1, 0.55, 0.85, 0.45, 0.3]

    var body: some View {
        // Quiet dots do not animate, so the timeline pauses and nothing redraws.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !live)) { ctx in
            let h = heights(at: ctx.date)
            HStack(spacing: 3) {
                ForEach(0..<7, id: \.self) { i in
                    Capsule().fill(.white).frame(width: 3, height: h[i])
                }
            }
            .frame(height: 18)
        }
    }

    private func heights(at now: Date) -> [CGFloat] {
        let dt = CGFloat(min(0.1, now.timeIntervalSince(smooth.last)))
        smooth.last = now
        if !live {
            smooth.levels = [CGFloat](repeating: 3, count: 7)
            return smooth.levels
        }
        let level = CGFloat(min(1, LookState.shared.level * 1.6))
        let t = now.timeIntervalSinceReferenceDate
        for i in 0..<7 {
            let wobble = 0.65 + 0.35 * CGFloat(sin(t * (9 + Double(i) * 2.3) + Double(i)))
            let target = 3 + 15 * level * Self.shape[i] * wobble
            let cur = smooth.levels[i]
            let tau: CGFloat = target > cur ? 0.06 : 0.14
            smooth.levels[i] = cur + (target - cur) * (1 - exp(-dt / tau))
        }
        return smooth.levels
    }
}

/// The black capsule every bottom-of-screen state lives in.
struct Capsule30<Content: View>: View {
    var height: CGFloat = 30
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.horizontal, 13)
            .frame(height: height)
            .background(Capsule().fill(Color.black))
            .overlay(Capsule().strokeBorder(Look.ring, lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 12, y: 8)
    }
}

/// Reports whether the hosting window is on screen (used by the panel so the board's pill can step aside).
struct WindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(changed: changed) }
    func updateNSView(_ v: Watcher, context: Context) {}

    final class Watcher: NSView {
        let changed: (Bool) -> Void
        private var token: NSObjectProtocol?

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            guard let w = window else { return }
            token = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed(w.isVisible && w.occlusionState.contains(.visible)) }
            }
        }
    }
}
