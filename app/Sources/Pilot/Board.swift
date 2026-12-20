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
        /// Written in dark ink because the background under it is light (decided once, when it appears).
        var light = false
        /// The thing a question is about; an arrow points from the text to it.
        var anchor: CGPoint?
    }

    struct Mark: Identifiable {
        enum Kind { case circle(radius: CGFloat), arrow(from: CGPoint) }
        let id: String
        let kind: Kind
        let at: CGPoint
        let label: String
        var light = false
    }

    struct Stroke: Identifiable {
        let id = UUID()
        var points: [CGPoint]
        let born = Date()
    }

    @Published private(set) var blocks: [Block] = []
    @Published private(set) var marks: [Mark] = []
    @Published private(set) var strokes: [Stroke] = []
    @Published var listening = false { didSet { LookState.shared.listening = listening; refresh() } }
    @Published var heard = ""
    @Published var busy = ""
    /// The agent is still acting on what it heard (after ⌃⌥ was released): the pill stays, with dots instead of bars.
    @Published var working = false { didSet { refresh() } }
    @Published private(set) var drawing = false
    private var counter = 0
    private lazy var window = BoardWindow(board: self)

    static let ink = Look.user
    /// True when the screen under a rect (global points) is light; wired to the live frames in App.
    var isLight: (CGRect) -> Bool = { _ in false }
    /// Microphone level 0...1 for the pill's bars (kept out of @Published so the board does not redraw with it).
    var level: Float {
        get { LookState.shared.level }
        set { LookState.shared.level = newValue }
    }

    var screen: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    private func newID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)\(counter)"
    }

    // MARK: layout

    private func height(of b: Block) -> CGFloat {
        func h(_ text: String, _ size: CGFloat, _ width: CGFloat) -> CGFloat {
            CGFloat(Look.lines(text, size: size, width: width).count) * Look.lineHeight(size)
        }
        switch b.kind {
        case .note(let t): return h(t, 20, b.width)
        case .question(let t): return h(t, 21, b.width)
        case .list(let title, let items, _):
            return (title.isEmpty ? 0 : h(title, 27, b.width) + 6) + items.reduce(0) { $0 + h($1, 20, b.width - 28) }
        }
    }

    private func decideInk(_ b: inout Block) {
        b.light = isLight(CGRect(x: b.origin.x, y: b.origin.y, width: b.width, height: height(of: b)))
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
        decideInk(&b)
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
        decideInk(&b)
        blocks.append(b)
        refresh()
        return b.id
    }

    /// Crosses out item `index` (1-based) of a list; `done = false` brings it back.
    func check(_ id: String, index: Int, done: Bool = true) -> Bool {
        guard let i = blocks.firstIndex(where: { $0.id == id }), case .list(let t, let items, var d) = blocks[i].kind,
              index >= 1, index <= items.count else { return false }
        if done { d.insert(index - 1) } else { d.remove(index - 1) }
        blocks[i].kind = .list(title: t, items: items, done: d)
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
        if let p = near {
            // Written under the thing it asks about (above when there is no room), with an arrow up to it.
            let s = screen, h = height(of: b)
            let x = min(max(16, p.x - 24), s.maxX - b.width - 16)
            b.origin = CGPoint(x: x, y: p.y + 40 + h < s.maxY - 110 ? p.y + 40 : p.y - 40 - h)
        }
        b.anchor = near
        decideInk(&b)
        blocks.append(b)
        refresh()
        return b.id
    }

    @discardableResult
    func circle(at p: CGPoint, label: String = "", radius: CGFloat = 34) -> String {
        var m = Mark(id: newID("circle"), kind: .circle(radius: radius), at: p, label: label)
        m.light = isLight(CGRect(x: p.x - radius * 1.3, y: p.y - radius, width: radius * 2.6, height: radius * 2))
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
        var m = Mark(id: newID("arrow"), kind: .arrow(from: CGPoint(x: p.x + dx, y: p.y + dy)), at: p, label: label)
        m.light = isLight(CGRect(x: min(p.x, p.x + dx), y: min(p.y, p.y + dy), width: abs(dx), height: abs(dy)))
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
        ctx.setStrokeColor(Look.userCG)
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
        let visible = listening || drawing || working || !blocks.isEmpty || !marks.isEmpty || !strokes.isEmpty || !busy.isEmpty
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

// MARK: views ("Czarny i cichy", design/SPEC.md: written straight on the screen, no plates, no status text)

struct BoardView: View {
    @ObservedObject var board: Board
    @ObservedObject private var look = LookState.shared
    @State private var inStroke = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(board.strokes) { s in UserInk(points: s.points) }
            ForEach(board.marks) { m in MarkView(mark: m) }
            ForEach(board.blocks) { b in
                if case .question = b.kind, let a = b.anchor {
                    DrawnArrow(from: questionTail(b, to: a), to: a, light: b.light)
                }
            }
            ForEach(board.blocks) { b in
                BlockView(block: b)
                    .frame(width: b.width, alignment: .leading)
                    .offset(x: b.origin.x, y: b.origin.y)
                    .transition(.opacity)
            }
            if board.drawing {
                Rectangle().strokeBorder(Look.user.opacity(0.45), lineWidth: 2).allowsHitTesting(false)
            }
            Pill(board: board, hidden: look.panelVisible)
        }
        .contentShape(Rectangle())
        .gesture(board.drawing ? DragGesture(minimumDistance: 0)
            .onChanged { v in
                board.stroke(v.location, start: !inStroke)
                inStroke = true
            }
            .onEnded { _ in inStroke = false } : nil)
        .animation(.easeOut(duration: 0.3), value: board.blocks.count)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                board.fadeInk()
            }
        }
    }

    /// Where a question's arrow starts: the edge of the text nearest to the thing it asks about.
    private func questionTail(_ b: Board.Block, to a: CGPoint) -> CGPoint {
        let x = min(max(a.x + 18, b.origin.x + 12), b.origin.x + 140)
        return a.y < b.origin.y ? CGPoint(x: x, y: b.origin.y - 6) : CGPoint(x: x, y: b.origin.y + 34)
    }
}

/// The one capsule at the bottom of the screen: bars while Jurek speaks, dots while the pilot works quietly,
/// a pink dot while he draws. No words about what the pilot is doing.
private struct Pill: View {
    @ObservedObject var board: Board
    let hidden: Bool

    var body: some View {
        let visible = !hidden && (board.listening || board.drawing || board.working || !board.busy.isEmpty)
        let screen = NSScreen.screens.first
        let dock = (screen?.visibleFrame.minY ?? 0) - (screen?.frame.minY ?? 0)
        ZStack {
            if visible {
                Capsule30 {
                    // While ⌃⌥ is held Jurek talks and can draw at the same time: the bars show he is heard,
                    // a pink dot beside them that drawing is on. Drawing alone (menu) keeps the word.
                    if board.listening {
                        HStack(spacing: 6) {
                            VoiceBars(live: true)
                            if board.drawing { Circle().fill(Look.user).frame(width: 7, height: 7) }
                        }
                    } else if board.drawing {
                        HStack(spacing: 7) {
                            Circle().fill(Look.user).frame(width: 8, height: 8)
                            Text("Rysujesz").font(Look.font(13)).foregroundStyle(.white)
                        }
                    } else {
                        VoiceBars(live: false)
                    }
                }
                .transition(.opacity.combined(with: .offset(y: 8)))
            }
        }
        .animation(Look.out(0.35), value: visible)
        .position(x: board.screen.midX, y: board.screen.height - dock - 24 - 15)
        .allowsHitTesting(false)
    }
}

private struct BlockView: View {
    let block: Board.Block

    var body: some View {
        Group {
            switch block.kind {
            case .note(let t):
                Written(paragraphs: [Paragraph(text: t, size: 20)], width: block.width, light: block.light)
            case .question(let t):
                Written(paragraphs: [Paragraph(text: t, size: 21)], width: block.width, light: block.light)
            case .list(let title, let items, let done):
                Written(paragraphs: (title.isEmpty ? [] : [Paragraph(text: title, size: 27, gapAfter: 6)])
                            + items.enumerated().map { Paragraph(text: $0.element, size: 20, number: $0.offset + 1, done: done.contains($0.offset)) },
                        width: block.width, light: block.light)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct MarkView: View {
    let mark: Board.Mark

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch mark.kind {
            case .circle(let r):
                DrawnRing(center: mark.at, rx: r * 1.18 + 6, ry: r * 0.86 + 4, light: mark.light)
                if !mark.label.isEmpty { label(at: CGPoint(x: mark.at.x, y: mark.at.y + r + 30)) }
            case .arrow(let from):
                DrawnArrow(from: from, to: mark.at, light: mark.light)
                if !mark.label.isEmpty { label(at: CGPoint(x: from.x, y: from.y + (from.y < mark.at.y ? -18 : 18))) }
            }
        }
        .allowsHitTesting(false)
    }

    private func label(at p: CGPoint) -> some View {
        let w = min(320, Look.width(mark.label, size: 18) + 2)
        return Written(paragraphs: [Paragraph(text: mark.label, size: 18)], width: w, light: mark.light)
            .frame(width: w, alignment: .leading)
            .position(p)
    }
}
