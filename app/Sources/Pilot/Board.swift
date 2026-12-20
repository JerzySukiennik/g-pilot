// G-Pilot: the on-screen board. Notes and lists the agent writes when asked, items it crosses out as it finishes them,
// circles, arrows and question bubbles at places on the screen, the listening pill, and the user's own ink.
// Coordinates are global screen points with the origin at the top-left of the main display (the same as Executor).
import AppKit
import SwiftUI

@MainActor
final class Board: ObservableObject {
    enum Place: String, CaseIterable { case right, left, top, bottom, center }

    struct Block: Identifiable {
        enum Kind {
            case note(String)
            case list(title: String, items: [String], done: Set<Int>)
            case question(String)
        }
        let id: String
        var kind: Kind
        var origin: CGPoint
        var width: CGFloat
        var place: Place?
    }

    struct Mark: Identifiable {
        enum Kind { case circle(radius: CGFloat), arrow(from: CGPoint) }
        let id: String
        let kind: Kind
        let at: CGPoint
        let label: String
    }

    struct Stroke: Identifiable {
        let id = UUID()
        var points: [CGPoint]
        let born = Date()
    }

    @Published private(set) var blocks: [Block] = []
    @Published private(set) var marks: [Mark] = []
    @Published private(set) var strokes: [Stroke] = []
    @Published var listening = false { didSet { refresh() } }
    @Published var heard = ""
    @Published var busy = ""
    @Published private(set) var drawing = false
    private var counter = 0
    private lazy var window = BoardWindow(board: self)

    static let accent = Color(red: 1, green: 0xB5 / 255, blue: 0x47 / 255)
    static let ink = Color(red: 1, green: 0x4F / 255, blue: 0xA3 / 255)

    var screen: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    private func newID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)\(counter)"
    }

    // MARK: layout

    private func height(of b: Block) -> CGFloat {
        let perLine: CGFloat = 25
        let chars = max(18, Int((b.width - 40) / 9.2))
        func lines(_ s: String) -> CGFloat { CGFloat(max(1, Int(ceil(Double(s.count) / Double(chars))))) }
        switch b.kind {
        case .note(let t), .question(let t): return 30 + lines(t) * perLine
        case .list(let title, let items, _):
            return 46 + (title.isEmpty ? 0 : 30) + items.reduce(0) { $0 + lines($1) * perLine + 8 }
        }
    }

    private func origin(width: CGFloat, height h: CGFloat, place: Place, near: CGPoint?) -> CGPoint {
        let s = screen
        if let p = near {
            let x = p.x + 48 + width < s.maxX - 16 ? p.x + 48 : max(16, p.x - 48 - width)
            return CGPoint(x: x, y: min(max(40, p.y - 24), s.maxY - h - 120))
        }
        let column = blocks.filter { $0.place == place }
        let below = column.map { $0.origin.y + height(of: $0) }.max() ?? 0
        switch place {
        case .right: return CGPoint(x: s.maxX - width - 28, y: max(52, below + 14))
        case .left: return CGPoint(x: 28, y: max(52, below + 14))
        case .top: return CGPoint(x: s.midX - width / 2, y: max(52, below + 14))
        case .center: return CGPoint(x: s.midX - width / 2, y: max(s.midY - h / 2, below + 14))
        case .bottom:
            let above = column.map(\.origin.y).min() ?? (s.maxY - 150)
            return CGPoint(x: s.midX - width / 2, y: above - h - 14)
        }
    }

    // MARK: agent tools

    @discardableResult
    func note(_ text: String, place: Place = .right, near: CGPoint? = nil, id: String? = nil) -> String {
        if let id, let i = blocks.firstIndex(where: { $0.id == id }) {
            blocks[i].kind = .note(text)
            refresh()
            return id
        }
        var b = Block(id: id ?? newID("note"), kind: .note(text), origin: .zero, width: text.count > 120 ? 440 : 360, place: near == nil ? place : nil)
        b.origin = origin(width: b.width, height: height(of: b), place: place, near: near)
        blocks.append(b)
        refresh()
        return b.id
    }

    @discardableResult
    func list(_ title: String, items: [String], place: Place = .right, near: CGPoint? = nil, id: String? = nil) -> String {
        if let id, let i = blocks.firstIndex(where: { $0.id == id }) {
            var done: Set<Int> = []
            if case .list(_, _, let d) = blocks[i].kind { done = d }
            blocks[i].kind = .list(title: title, items: items, done: done)
            refresh()
            return id
        }
        var b = Block(id: id ?? newID("list"), kind: .list(title: title, items: items, done: []), origin: .zero, width: 380, place: near == nil ? place : nil)
        b.origin = origin(width: b.width, height: height(of: b), place: place, near: near)
        blocks.append(b)
        refresh()
        return b.id
    }

    /// Crosses out item `index` (1-based) of a list; `done = false` brings it back.
    func check(_ id: String, index: Int, done: Bool = true) -> Bool {
        guard let i = blocks.firstIndex(where: { $0.id == id }), case .list(let t, let items, var d) = blocks[i].kind,
              index >= 1, index <= items.count else { return false }
        if done { d.insert(index - 1) } else { d.remove(index - 1) }
        withAnimation(.easeInOut(duration: 0.45)) { blocks[i].kind = .list(title: t, items: items, done: d) }
        return true
    }

    func addItems(_ id: String, _ more: [String]) -> Bool {
        guard let i = blocks.firstIndex(where: { $0.id == id }), case .list(let t, let items, let d) = blocks[i].kind else { return false }
        blocks[i].kind = .list(title: t, items: items + more, done: d)
        return true
    }

    @discardableResult
    func question(_ text: String, near: CGPoint?) -> String {
        clearQuestions()  // one question at a time
        var b = Block(id: newID("ask"), kind: .question(text), origin: .zero, width: 320, place: near == nil ? .center : nil)
        b.origin = origin(width: b.width, height: height(of: b), place: .center, near: near)
        blocks.append(b)
        refresh()
        return b.id
    }

    @discardableResult
    func circle(at p: CGPoint, label: String = "", radius: CGFloat = 34) -> String {
        let m = Mark(id: newID("circle"), kind: .circle(radius: radius), at: p, label: label)
        marks.append(m)
        refresh()
        return m.id
    }

    @discardableResult
    func arrow(to p: CGPoint, label: String = "") -> String {
        let s = screen
        // Come in from the side with more room, slightly from above, so the label sits in free space.
        let dx: CGFloat = p.x > s.midX ? -170 : 170
        let dy: CGFloat = p.y > s.midY ? -110 : 110
        let m = Mark(id: newID("arrow"), kind: .arrow(from: CGPoint(x: p.x + dx, y: p.y + dy)), at: p, label: label)
        marks.append(m)
        refresh()
        return m.id
    }

    func clearQuestions() {
        guard blocks.contains(where: { if case .question = $0.kind { return true } else { return false } }) else { return }
        withAnimation(.easeOut(duration: 0.2)) { blocks.removeAll { if case .question = $0.kind { return true } else { return false } } }
        refresh()
    }

    func erase(_ id: String) -> Bool {
        let n = blocks.count + marks.count
        withAnimation(.easeOut(duration: 0.2)) {
            blocks.removeAll { $0.id == id }
            marks.removeAll { $0.id == id }
        }
        refresh()
        return blocks.count + marks.count < n
    }

    func clear(ink: Bool = true) {
        withAnimation(.easeOut(duration: 0.25)) {
            blocks = []
            marks = []
            if ink { strokes = [] }
        }
        refresh()
    }

    /// Short text the agent gets back so it knows what is on the board and the ids to use.
    var summary: String {
        blocks.map { b -> String in
            switch b.kind {
            case .note(let t): return "\(b.id): note \"\(t.prefix(60))\""
            case .question(let t): return "\(b.id): question \"\(t.prefix(60))\""
            case .list(let t, let items, let d):
                return "\(b.id): list \"\(t)\" " + items.enumerated().map { "\($0.offset + 1)\(d.contains($0.offset) ? "✓" : "")" }.joined(separator: " ")
            }
        }.joined(separator: "; ") + (marks.isEmpty ? "" : "; marks: " + marks.map(\.id).joined(separator: ", "))
    }

    // MARK: user ink

    func toggleDrawing() {
        drawing.toggle()
        window.ignoresMouseEvents = !drawing
        refresh()
    }

    func setDrawing(_ on: Bool) {
        if on != drawing { toggleDrawing() }
    }

    func stopDrawing() {
        guard drawing else { return }
        toggleDrawing()
    }

    func stroke(_ p: CGPoint, start: Bool) {
        if start || strokes.isEmpty { strokes.append(Stroke(points: [p])) } else { strokes[strokes.count - 1].points.append(p) }
    }

    func fadeInk(after seconds: Double = 60) {
        let cutoff = Date().addingTimeInterval(-seconds)
        if strokes.contains(where: { $0.born < cutoff }) && !drawing {
            withAnimation(.easeOut(duration: 0.4)) { strokes.removeAll { $0.born < cutoff } }
            refresh()
        }
    }

    /// Draws the user's ink onto a captured frame (CG context with a top-left origin, `scale` = frame px per screen pt),
    /// so the agent sees what the user drew. The board itself stays out of the frames.
    nonisolated static func paintInk(_ strokes: [[CGPoint]], in ctx: CGContext, scale: CGFloat) {
        ctx.setStrokeColor(CGColor(red: 1, green: 0.31, blue: 0.64, alpha: 1))
        ctx.setLineWidth(max(3, 4 * scale))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for s in strokes where s.count > 1 {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s[0].x * scale, y: s[0].y * scale))
            for p in s.dropFirst() { ctx.addLine(to: CGPoint(x: p.x * scale, y: p.y * scale)) }
            ctx.strokePath()
        }
    }

    // MARK: window

    private func refresh() {
        let visible = listening || drawing || !blocks.isEmpty || !marks.isEmpty || !strokes.isEmpty || !busy.isEmpty
        window.setVisible(visible)
    }
}

final class BoardWindow: NSPanel {
    init(board: Board) {
        let frame = NSScreen.screens.first?.frame ?? .zero
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: BoardView(board: board).frame(width: frame.width, height: frame.height))
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        let catcher = InkCatcher(frame: container.bounds)
        catcher.autoresizingMask = [.width, .height]
        catcher.board = board
        container.addSubview(catcher)
        contentView = container
    }

    override var canBecomeKey: Bool { false }

    @MainActor func setVisible(_ on: Bool) {
        if on, !isVisible {
            setFrame(NSScreen.screens.first?.frame ?? frame, display: false)
            orderFrontRegardless()
        } else if !on, isVisible {
            orderOut(nil)
        }
    }
}

// MARK: views

struct BoardView: View {
    @ObservedObject var board: Board
    @State private var inStroke = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(board.strokes) { s in
                InkPath(points: s.points)
                    .stroke(Board.ink, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                    .shadow(color: .black.opacity(0.5), radius: 2)
            }
            ForEach(board.marks) { m in MarkView(mark: m) }
            ForEach(board.blocks) { b in
                BlockView(block: b)
                    .frame(width: b.width, alignment: .leading)
                    .offset(x: b.origin.x, y: b.origin.y)
                    .transition(.opacity.combined(with: .offset(y: 8)))
            }
            if board.drawing {
                RoundedRectangle(cornerRadius: 0).strokeBorder(Board.ink.opacity(0.55), lineWidth: 3).allowsHitTesting(false)
            }
            Pill(board: board)
        }
        .contentShape(Rectangle())
        .gesture(board.drawing ? DragGesture(minimumDistance: 0)
            .onChanged { v in
                board.stroke(v.location, start: !inStroke)
                inStroke = true
            }
            .onEnded { _ in inStroke = false } : nil)
        .animation(.easeOut(duration: 0.22), value: board.blocks.count)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                board.fadeInk()
            }
        }
    }
}

private struct Pill: View {
    @ObservedObject var board: Board
    @State private var pulse = false

    var body: some View {
        let text = board.drawing ? "Rysujesz · ⌃⌥D kończy" : !board.busy.isEmpty ? board.busy : board.listening ? "Słucham" : ""
        if !text.isEmpty {
            HStack(spacing: 10) {
                Circle()
                    .fill(board.drawing ? Board.ink : Board.accent)
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulse ? 1.25 : 0.85)
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
                Text(text).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                if board.listening && !board.heard.isEmpty && !board.drawing {
                    Text(board.heard.suffix(70))
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color.black.opacity(0.82)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08)))
            .frame(maxWidth: 620)
            .position(x: board.screen.midX, y: 52)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

private struct InkPath: Shape {
    let points: [CGPoint]
    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard let first = points.first else { return p }
        p.move(to: first)
        for q in points.dropFirst() { p.addLine(to: q) }
        return p
    }
}

private struct Typed: View {
    let text: String
    var delay: Double = 0
    var font: Font = .system(size: 17, weight: .medium, design: .rounded)
    var color: Color = .white
    @State private var shown = 0

    var body: some View {
        // The full text lays out the size from the start; the visible part grows over it, so nothing jumps.
        ZStack(alignment: .topLeading) {
            Text(text).font(font).opacity(0)
            Text(String(text.prefix(shown))).font(font).foregroundStyle(color)
        }
        .fixedSize(horizontal: false, vertical: true)
        .task(id: text) {
            if shown >= text.count { return }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            let step = max(1, text.count / 60)
            while shown < text.count {
                shown = min(text.count, shown + step)
                try? await Task.sleep(nanoseconds: 14_000_000)
            }
        }
    }
}

private struct BlockView: View {
    let block: Board.Block

    var body: some View {
        Group {
            switch block.kind {
            case .note(let t):
                Typed(text: t)
            case .question(let t):
                HStack(alignment: .top, spacing: 10) {
                    Text("?").font(.system(size: 20, weight: .heavy, design: .rounded)).foregroundStyle(Board.accent)
                    Typed(text: t)
                }
            case .list(let title, let items, let done):
                VStack(alignment: .leading, spacing: 8) {
                    if !title.isEmpty {
                        Typed(text: title, font: .system(size: 13, weight: .bold, design: .rounded), color: Board.accent)
                            .textCase(.uppercase)
                    }
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        Row(index: i + 1, text: item, done: done.contains(i), delay: Double(i) * 0.18)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.8)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.09)))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .allowsHitTesting(false)
    }
}

private struct Row: View {
    let index: Int
    let text: String
    let done: Bool
    let delay: Double

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(done ? "✓" : "\(index).")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(done ? Board.accent : .white.opacity(0.5))
                .frame(width: 22, alignment: .trailing)
            Typed(text: text, delay: delay)
                .opacity(done ? 0.45 : 1)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Board.accent)
                        .frame(height: 2.5)
                        .scaleEffect(x: done ? 1 : 0, anchor: .leading)
                        .padding(.top, 2)
                }
        }
        .animation(.easeInOut(duration: 0.45), value: done)
    }
}

private struct MarkView: View {
    let mark: Board.Mark
    @State private var drawn: CGFloat = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch mark.kind {
            case .circle(let r):
                Circle()
                    .trim(from: 0, to: drawn)
                    .stroke(Board.accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-100))
                    .frame(width: r * 2, height: r * 2)
                    .shadow(color: .black.opacity(0.6), radius: 3)
                    .position(mark.at)
                if !mark.label.isEmpty { label.position(x: mark.at.x, y: mark.at.y + r + 22) }
            case .arrow(let from):
                ArrowShape(from: from, to: mark.at)
                    .trim(from: 0, to: drawn)
                    .stroke(Board.accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: .black.opacity(0.6), radius: 3)
                if !mark.label.isEmpty { label.position(x: from.x, y: from.y + (from.y < mark.at.y ? -22 : 22)) }
            }
        }
        .allowsHitTesting(false)
        .onAppear { withAnimation(.easeOut(duration: 0.5)) { drawn = 1 } }
    }

    private var label: some View {
        Text(mark.label)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.8)))
            .fixedSize()
    }
}

private struct ArrowShape: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let dx = to.x - from.x, dy = to.y - from.y
        let len = max(1, hypot(dx, dy))
        // Stop short of the target so the tip does not cover it, with a gentle bend.
        let tip = CGPoint(x: to.x - dx / len * 14, y: to.y - dy / len * 14)
        let ctrl = CGPoint(x: (from.x + tip.x) / 2 + dy / len * 30, y: (from.y + tip.y) / 2 - dx / len * 30)
        p.move(to: from)
        p.addQuadCurve(to: tip, control: ctrl)
        let ang = atan2(tip.y - ctrl.y, tip.x - ctrl.x)
        for side in [-1.0, 1.0] {
            p.move(to: tip)
            p.addLine(to: CGPoint(x: tip.x - 16 * cos(ang + side * 0.5), y: tip.y - 16 * sin(ang + side * 0.5)))
        }
        return p
    }
}
