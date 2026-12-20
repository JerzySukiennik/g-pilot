// G-Pilot: a scripted run of the whole on-screen look on the real screen, for judging the design without the model.
// Start with `Pilot --look-demo`. It puts a black desktop and a sample web page up, then plays: listening, thinking,
// a list written on the screen, items crossed out, a ring, an arrow, a question, Jurek's ink, pause, consent, done and
// "Nie widzę". It prints `SHOT <name>` at moments worth a screenshot and quits at the end. Nothing is clicked for real,
// its windows let clicks through and it never takes the keyboard, so it can run next to a live G-Pilot.
import AppKit
import SwiftUI

@MainActor
final class LookDemo {
    private let pilot: Pilot
    private let panel: PanelController
    private let board: Board
    private var backdrop: NSWindow?
    private var page: NSWindow?
    private var talking: Timer?

    init(pilot: Pilot, panel: PanelController, board: Board) {
        self.pilot = pilot
        self.panel = panel
        self.board = board
    }

    private var screen: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    /// Page geometry in its own top-left coordinates.
    private let pageSize = CGSize(width: 980, height: 690)
    private var pageOrigin: CGPoint { CGPoint(x: 48, y: 64) }
    private func global(_ p: CGPoint) -> CGPoint { CGPoint(x: pageOrigin.x + p.x, y: pageOrigin.y + p.y) }
    private var pageRect: CGRect { CGRect(origin: pageOrigin, size: pageSize) }

    func run() {
        setUpWindows()
        board.isLight = { [weak self] r in self?.pageRect.contains(CGPoint(x: r.midX, y: r.midY)) ?? false }
        pilot.marker.isLight = board.isLight
        Task { await story() }
    }

    private func setUpWindows() {
        let s = NSScreen.screens.first!.frame
        let back = NSWindow(contentRect: s, styleMask: [.borderless], backing: .buffered, defer: false)
        back.backgroundColor = .black
        back.isOpaque = true
        back.level = .floating
        back.collectionBehavior = [.canJoinAllSpaces]
        back.ignoresMouseEvents = true
        back.orderFrontRegardless()
        backdrop = back

        let frame = NSRect(x: pageOrigin.x, y: s.height - pageOrigin.y - pageSize.height, width: pageSize.width, height: pageSize.height)
        let w = NSWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isOpaque = true
        w.backgroundColor = NSColor(red: 0.969, green: 0.965, blue: 0.953, alpha: 1)
        w.contentView = NSHostingView(rootView: DemoPage().frame(width: pageSize.width, height: pageSize.height))
        w.setFrame(frame, display: true)
        w.ignoresMouseEvents = true
        w.level = .floating
        w.orderFrontRegardless()
        page = w
    }

    private func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
    private func shot(_ name: String) { print("SHOT \(name)"); fflush(stdout) }

    private func speak(_ seconds: Double) async {
        board.listening = true
        let t0 = Date()
        talking = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                let t = Date().timeIntervalSince(t0)
                let env = max(0, sin(t * 7.3) * 0.5 + sin(t * 3.1 + 1) * 0.5)
                self?.board.level = Float(0.15 + 0.5 * env)
            }
        }
        await wait(seconds * 0.6)
        shot("01-slucham")
        await wait(seconds * 0.4)
        talking?.invalidate()
        board.level = 0
        board.listening = false
    }

    private func story() async {
        let m = pilot.marker
        let ok = global(DemoPage.ok), draft = global(DemoPage.draft), order = global(DemoPage.order), info = global(DemoPage.info)
        await wait(1.2)

        // 1. Jurek speaks: only bars.
        await speak(2.6)

        // 2. The pilot thinks: dots in the pill, breathing rings at the pointer.
        board.busy = "…"
        m.show(at: CGPoint(x: pageOrigin.x + 640, y: pageOrigin.y + 300))
        m.think(true)
        await wait(0.9)
        shot("02-mysli")
        await wait(0.3)
        m.think(false)

        // 3. The list he asked for, written on the black part of the screen.
        let list = board.list("Zasady dobrego przycisku", items: [
            "Czasownik, który mówi, co się stanie", "Co najmniej 44 px wysokości", "Kontrast tekstu 4,5 : 1",
            "Jeden główny przycisk na ekranie", "Widać, że się wcisnął",
        ], place: .right)
        await wait(1.6)
        shot("03-pisze")
        await wait(3.0)

        // 4. Checks the tiny OK button: flies there, rings it, crosses out rule 1.
        await m.glide(from: m.current, to: CGPoint(x: ok.x + 8, y: ok.y + 4), speed: 1400)
        board.circle(at: ok, radius: 16)
        await wait(0.6)
        _ = board.check(list, index: 1)
        await wait(0.9)

        // 5. The low-contrast draft button: an arrow to it, rules 2 and 3 crossed out.
        let flight = Task { await m.glide(from: m.current, to: CGPoint(x: draft.x + 50, y: draft.y + 6), speed: 1400) }
        try? await Task.sleep(nanoseconds: 120_000_000)
        shot("04-lot")
        await flight.value
        board.arrow(to: CGPoint(x: draft.x + 40, y: draft.y - 26))
        _ = board.check(list, index: 2)
        await wait(0.7)
        _ = board.check(list, index: 3)
        await wait(0.6)
        shot("05-skreslone")

        // 6. A question next to the two look-alike buttons.
        let q = board.question("Który ma być główny?", near: CGPoint(x: draft.x + 20, y: draft.y + 30))
        await wait(1.8)
        shot("06-pytanie")
        await wait(1.2)
        _ = board.erase(q)
        _ = board.check(list, index: 4)
        await wait(0.5)
        _ = board.check(list, index: 5)

        // 7. Jurek draws around the info icon to point at it.
        let loop: [CGPoint] = (0...36).map { i in
            let a = -0.6 + Double(i) / 30 * 2 * .pi
            return CGPoint(x: info.x + 4 + 22 * cos(a) * (1 + Double(i) * 0.004), y: info.y + 18 * sin(a))
        } + [CGPoint(x: info.x + 30, y: info.y - 26), CGPoint(x: info.x + 52, y: info.y - 44)]
        for (i, p) in loop.enumerated() {
            board.stroke(p, start: i == 0)
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        await wait(0.8)
        shot("07-tusz")

        // 8. Jurek moves the mouse: pause.
        pilot.phase = .paused("Sterujesz Ty.")
        m.pause(true)
        panel.handBack()
        await wait(1.0)
        shot("08-pauza")
        await wait(1.2)
        m.pause(false)
        pilot.phase = .acting

        // 9. Consent before ordering.
        await m.glide(from: m.current, to: CGPoint(x: order.x + 30, y: order.y + 8), speed: 1400)
        pilot.phase = .confirming("Kliknąć „Zamów wydruk”? To złoży zamówienie za 149 zł.")
        panel.handBack()
        await wait(1.2)
        shot("09-zgoda")
        await wait(1.3)
        pilot.phase = .acting
        m.capture()
        await wait(0.4)
        pilot.phase = .done("Gotowe.")
        await wait(0.8)
        shot("10-gotowe")
        await wait(1.0)

        // 10. Cannot find something.
        pilot.phase = .acting
        await m.glide(from: m.current, to: CGPoint(x: pageOrigin.x + 760, y: pageOrigin.y + 210), speed: 1400)
        m.shake()
        board.note("Nie widzę „Eksportuj”", near: CGPoint(x: pageOrigin.x + 700, y: pageOrigin.y + 200))
        await wait(1.2)
        shot("11-nie-widze")
        await wait(2.0)

        // 11. A long flight the way the real app drives it (Executor glides the mouse, the pointer follows): the trail.
        let a = m.current, b = CGPoint(x: pageOrigin.x + 150, y: pageOrigin.y + 170)
        let t0 = Date()
        var took = false
        while true {
            let t = min(1, Date().timeIntervalSince(t0) / 1.6)
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            m.move(to: CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e))
            if t > 0.3 && !took { shot("12-slad"); took = true }
            if t >= 1 { break }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        m.capture()

        // 12. Nothing moves for 6 s (list, pointer and quiet pill on screen): GPU check.
        await wait(0.6)
        print("HOLD-START"); fflush(stdout)
        await wait(6)
        print("HOLD-END"); fflush(stdout)

        // Done: everything goes away.
        m.hide()
        board.busy = ""
        board.clear()
        pilot.phase = .idle
        await wait(0.8)
        print("END")
        fflush(stdout)
        NSApp.terminate(nil)
    }
}

/// A sample shop page (light), so marks are tested over light content as well as the black desktop.
private struct DemoPage: View {
    static let ok = CGPoint(x: 520, y: 576)
    static let draft = CGPoint(x: 640, y: 576)
    static let order = CGPoint(x: 806, y: 576)
    static let info = CGPoint(x: 668, y: 500)

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.969, green: 0.965, blue: 0.953)
            HStack(spacing: 30) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 6).fill(Color(red: 1, green: 0.416, blue: 0.102)).frame(width: 22, height: 22)
                    Text("GSP").font(.system(size: 20, weight: .heavy))
                }
                Text("Modele"); Text("Materiały"); Text("Zamów wydruk").fontWeight(.semibold); Text("Pomoc")
            }
            .font(.system(size: 14))
            .foregroundStyle(Color(white: 0.2))
            .position(x: 330, y: 60)
            Rectangle().fill(Color(white: 0.9)).frame(width: 980, height: 1).position(x: 490, y: 90)
            Text("Zamów wydruk").font(.system(size: 34, weight: .bold)).foregroundStyle(Color(white: 0.1)).position(x: 160, y: 138)
            RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.9)).frame(width: 380, height: 380).position(x: 234, y: 380)
            Rocket().frame(width: 200, height: 280).position(x: 234, y: 370)
            VStack(alignment: .leading, spacing: 18) {
                field("Materiał", "PETG")
                field("Kolor", "Czarny")
                field("Wypełnienie", "20 %")
                field("Ilość", "2")
            }
            .position(x: 600, y: 320)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Razem").font(.system(size: 14)).foregroundStyle(Color(white: 0.42))
                Text("149 zł").font(.system(size: 28, weight: .bold)).foregroundStyle(Color(white: 0.1))
            }
            .position(x: 560, y: 500)
            Circle().strokeBorder(Color(white: 0.55), lineWidth: 1.5).frame(width: 18, height: 18)
                .overlay(Text("i").font(.system(size: 11, weight: .bold)).foregroundStyle(Color(white: 0.55)))
                .position(Self.info)
            Text("OK").font(.system(size: 11)).foregroundStyle(Color(white: 0.65))
                .frame(width: 34, height: 22).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(white: 0.85)))
                .position(Self.ok)
            Text("Zapisz szkic").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(white: 0.7))
                .frame(width: 140, height: 44).background(RoundedRectangle(cornerRadius: 11).fill(Color(white: 0.9)))
                .position(Self.draft)
            Text("Zamów wydruk").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 160, height: 44).background(RoundedRectangle(cornerRadius: 11).fill(Color(red: 1, green: 0.416, blue: 0.102)))
                .position(Self.order)
        }
        .ignoresSafeArea()
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 13)).foregroundStyle(Color(white: 0.42))
            Text(value).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(white: 0.1))
                .padding(.horizontal, 14).frame(width: 300, height: 34, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.92)))
        }
    }
}

private struct Rocket: View {
    var body: some View {
        Canvas { ctx, size in
            let orange = Color(red: 1, green: 0.416, blue: 0.102)
            var body = Path()
            body.move(to: CGPoint(x: 70, y: 70))
            body.addQuadCurve(to: CGPoint(x: 130, y: 70), control: CGPoint(x: 100, y: 0))
            body.addLine(to: CGPoint(x: 130, y: 240)); body.addLine(to: CGPoint(x: 70, y: 240)); body.closeSubpath()
            ctx.fill(body, with: .color(orange))
            var fins = Path()
            fins.move(to: CGPoint(x: 70, y: 180)); fins.addLine(to: CGPoint(x: 22, y: 250)); fins.addLine(to: CGPoint(x: 70, y: 240))
            fins.move(to: CGPoint(x: 130, y: 180)); fins.addLine(to: CGPoint(x: 178, y: 250)); fins.addLine(to: CGPoint(x: 130, y: 240))
            ctx.fill(fins, with: .color(Color(red: 0.8, green: 0.3, blue: 0.05)))
            ctx.fill(Path(ellipseIn: CGRect(x: 91, y: 86, width: 18, height: 18)), with: .color(Color(white: 0.17)))
        }
    }
}
