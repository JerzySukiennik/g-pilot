// G-Pilot: the autopilot loop (fresh frame → model on the HP → safety check → action → settle) and the state the panel shows.
import AppKit
import SwiftUI

@MainActor
final class Pilot: ObservableObject {
    enum Phase: Equatable {
        case idle, needsAccess, connecting(String), thinking, acting, confirming(String), paused(String), done(String), failed(String)
    }

    enum Speed: String, CaseIterable {
        case slow = "Wolno", normal = "Normalnie", fast = "Szybko"
        var pointsPerSecond: Double { self == .slow ? 900 : self == .normal ? 2400 : 4800 }
        /// Longest cursor glide in seconds; the glide is shown to the user, so it is the one deliberate delay per click.
        var maxGlide: Double { self == .slow ? 0.75 : self == .normal ? 0.32 : 0.16 }
    }

    @Published var phase: Phase = .idle
    @Published var task = ""
    @Published var mode = ""
    @Published var target = ""
    @Published var thought = ""
    @Published var stepNo = 0
    @Published var engaged = false
    @Published var disconnect = 0
    @Published var lastMs = 0
    @Published var speed: Speed = Speed(rawValue: UserDefaults.standard.string(forKey: "speed") ?? "") ?? .normal {
        didSet {
            UserDefaults.standard.set(speed.rawValue, forKey: "speed")
            exec.speed = speed.pointsPerSecond
            exec.maxGlide = speed.maxGlide
        }
    }

    let screen = ScreenStream()
    let brain = Brain()
    let exec = Executor()
    let marker = Marker()
    private let takeover = Takeover()
    private var loop: Task<Void, Never>?
    private var confirmation: CheckedContinuation<Bool, Never>?
    private var history: [String] = []
    private var log: RunLog?
    private var lastEsc = Date.distantPast
    private let maxSteps = 6
    var avoid: (CGPoint) -> Void = { _ in }

    var hasAccess: Bool { Executor.allowed && ScreenStream.allowed }
    var busy: Bool {
        switch phase {
        case .connecting, .thinking, .acting, .confirming: return true
        default: return false
        }
    }

    init() {
        exec.speed = speed.pointsPerSecond
        exec.maxGlide = speed.maxGlide
        exec.shouldAbort = { [weak self] in self?.engaged != true }
        exec.onMove = { [weak self] p in self?.marker.move(to: p) }
        exec.pilotPointer = { [weak self] in self?.marker.current }
        exec.onClick = { [weak self] _ in self?.marker.capture() }
        takeover.isOurs = { [weak self] e in
            if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == Executor.tag { return true }
            guard let self, e.type == .mouseMoved || e.type == .leftMouseDragged else { return false }
            let p = e.cgEvent?.location ?? .zero
            return Date().timeIntervalSince(self.exec.lastPosted == .zero ? .distantPast : self.exec.lastPostedAt) < 0.06
                && hypot(p.x - self.exec.lastPosted.x, p.y - self.exec.lastPosted.y) < 3
        }
        // With its own pointer the pilot never touches the mouse, so Jurek can keep using his; keys still take over.
        takeover.onMouse = { [weak self] in if self?.exec.ownCursor != true { self?.userTookOver() } }
        keepWarm()
        takeover.onKey = { [weak self] code in self?.userKey(code) }
    }

    func checkAccess() {
        if !hasAccess { phase = .needsAccess } else if phase == .needsAccess { phase = .idle }
        if !ScreenStream.allowed && Executor.allowed {
            Task {
                if await ScreenStream.probe(), self.phase == .needsAccess { self.phase = .idle; self.warmUp() }
            }
        }
    }

    func requestAccess() {
        if !Executor.allowed {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        if !ScreenStream.allowed { CGRequestScreenCaptureAccess() }
    }

    func openSettings(_ pane: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)") {
            NSWorkspace.shared.open(u)
        }
    }

    func warmUp() {
        guard hasAccess, !busy else { return }
        Task {
            if await !brain.health() { try? await brain.ensure { _ in } }
            await primeModel()
        }
    }

    /// The HP server stops after 10 idle minutes and a cold start costs 10-30 s, which feels like a hang. While the user is
    /// at the Mac (input in the last 20 minutes) a one-token request every 4 minutes keeps it loaded; it never starts it.
    private func keepWarm() {
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 240_000_000_000)
                guard let self else { return }
                let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
                if idle < 1200, !self.busy, await self.brain.health() { await self.brain.keepAlive() }
            }
        }
    }

    /// The first image after the server starts takes about twice as long (GPU kernels warm up), so spend it on a
    /// throwaway grounding call while the user is still typing.
    private func primeModel() async {
        guard !brain.primed, await brain.health() else { return }
        let owned = !screen.isRunning
        do {
            try await screen.start()
            if let frame = screen.jpeg() { _ = try await brain.ground(frame: frame, target: "the menu bar"); brain.primed = true }
        } catch {}
        if owned && !busy { screen.stop() }
    }

    /// A gpilot:// link activates G-Pilot itself; wait until the user's app is in front again and a fresh frame shows it.
    private func waitForUserApp() async {
        let me = Bundle.main.bundleIdentifier
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == me else { return }
        for _ in 0..<25 where NSWorkspace.shared.frontmostApplication?.bundleIdentifier == me {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        if screen.isRunning { _ = await screen.settle(since: Date(), expect: 0.5) }
    }

    func coolDown() {
        if !busy { screen.stop() }
    }

    /// While voice mode is on, what the user types in the panel belongs to that conversation (an answer to its question,
    /// a correction), not to a new task for the small model. Set by the app; returns true when voice took the text.
    var voiceTakes: (String) -> Bool = { _ in false }

    func start(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, hasAccess else { checkAccess(); return }
        if voiceTakes(t) { return }
        task = t
        history = []
        stepNo = 0
        thought = ""
        target = ""
        log = RunLog(task: t)
        if let cmd = Direct.match(t) {
            loop?.cancel()
            loop = Task { await direct(cmd) }
            return
        }
        fly()
    }

    /// Commands that need no model: done in a fraction of a second, the HP is not asked at all.
    private func direct(_ cmd: Direct.Command) async {
        let t0 = Date()
        engaged = true
        phase = .acting
        mode = "DIRECT"
        target = cmd.label
        stepNo = 1
        await waitForUserApp()
        do {
            if let a = cmd.action {
                let check = Safety.check(a, at: nil)
                if check.risk == .password { land(); phase = .paused(check.label); return }
                if check.risk != .none {
                    mode = "HOLD"
                    phase = .confirming(check.label)
                    let ok = await withCheckedContinuation { c in confirmation = c }
                    guard ok, !Task.isCancelled else { land(); phase = .done("Nie zrobiłem tego."); return }
                    phase = .acting
                }
            }
            switch cmd {
            case .web(let url, _):
                NSWorkspace.shared.open(url)
            case .open(let url, _):
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            case .quit(let app, _):
                app.terminate()
            case .key(let c):
                try await exec.key(c)
            case .write(let text):
                try await exec.type(text)
            case .scroll(let d, let n):
                let r = exec.screen
                try await exec.scroll(at: CGPoint(x: r.midX, y: r.midY), direction: d, amount: n)
            }
            lastMs = ms(t0, Date())
            log?.write(["step": 1, "path": "direct", "action": cmd.label, "step_ms": lastMs])
            land()
            phase = .done("\(cmd.label). \(String(format: "%.1f", Double(lastMs) / 1000)) s")
        } catch {
            land()
            phase = .failed((error as? PilotError)?.text ?? error.localizedDescription)
        }
    }

    func show(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, hasAccess else { checkAccess(); return }
        task = t
        stepNo = 0
        thought = ""
        target = ""
        log = RunLog(task: "[show] " + t)
        loop?.cancel()
        if let cmd = Direct.match(t) {
            phase = .done("Zrobiłbym od razu, bez modelu: \(cmd.label).")
            return
        }
        phase = .connecting("Łączę się z HP")
        loop = Task { await preview() }
    }

    private func preview() async {
        do {
            phase = .connecting("Łączę się z HP")
            try await brain.ensure { [weak self] s in Task { @MainActor in self?.phase = .connecting(s) } }
            try await screen.start()
            await waitForUserApp()
            phase = .thinking
            mode = "THINK"
            guard let frame = screen.jpeg() else { throw PilotError.message("Nie mam obrazu ekranu.") }
            let t0 = Date()
            let step = try await plan(frame: frame, history: [], number: 1, show: true)
            lastMs = ms(t0, Date())
            thought = step.thought
            mode = step.action.mode
            target = step.action.target
            if let p = step.action.point, !step.action.needsPoint {
                let from = exec.current()
                marker.show(at: from)
                await marker.glide(from: from, to: exec.point(p.0, p.1), speed: speed.pointsPerSecond)
                phase = .done("Tu bym kliknął: \(step.action.target). \(lastMs) ms.")
                try await Task.sleep(nanoseconds: 4_000_000_000)
                marker.hide()
            } else {
                phase = .done("Zrobiłbym: \(step.action.mode.lowercased()) \(step.action.target). \(lastMs) ms.")
            }
            screen.stop()
            mode = ""
        } catch is CancellationError {
            marker.hide()
            screen.stop()
        } catch let e as PilotError {
            marker.hide()
            screen.stop()
            phase = .failed(e.text)
        } catch {
            marker.hide()
            screen.stop()
            phase = .failed(error.localizedDescription)
        }
    }

    /// One step from the model: the fast path grounds a one-target command directly (first step only);
    /// otherwise decide names the action and its target, and ground places the target on the frame.
    private func plan(frame: Data, history: [String], number: Int, show: Bool = false) async throws -> Step {
        var entry: [String: Any] = ["step": number, "frame_kb": frame.count / 1024]
        if show { entry["mode"] = "show" }
        let runLog = log  // a newer task replaces `log`; a cancelled step must not write into it
        defer { if !Task.isCancelled { runLog?.frame(number, frame); runLog?.write(entry) } }
        if number == 1, let fast = FastPath.match(task) {
            mode = "FIND"
            let t0 = Date()
            let p = try await brain.ground(frame: frame, target: fast.target)
            entry["path"] = "fast"
            entry["ground_raw"] = p.raw
            entry["ground_model_ms"] = p.modelMs
            entry["ground_round_ms"] = ms(t0, Date())
            let t1 = Date()
            let v = try await brain.verify(frame: frame, x: p.x, y: p.y, target: fast.target)
            entry["verify_p"] = (v.p * 1000).rounded() / 1000
            entry["verify_round_ms"] = ms(t1, Date())
            if v.p < Brain.sure { entry["refused"] = true; throw PilotError.notFound(fast.target) }
            let action: Action = fast.kind == .double ? .doubleClick(element: task, x: p.x, y: p.y)
                : fast.kind == .right ? .rightClick(element: task, x: p.x, y: p.y)
                : .click(element: task, x: p.x, y: p.y)
            entry["action"] = action.summary
            return Step(thought: "", action: action)
        }
        let t0 = Date()
        let reply = try await brain.decide(frame: frame, task: task, history: history)
        entry["raw"] = reply.raw
        entry["decide_model_ms"] = reply.modelMs
        entry["decide_round_ms"] = ms(t0, Date())
        guard var step = reply.step else {
            entry["error"] = "parse"
            throw PilotError.message("Model odpowiedział nie na temat.")
        }
        thought = step.thought
        mode = "FIND"
        target = step.action.element
        if step.action.needsPoint {
            let t1 = Date()
            let p = try await brain.ground(frame: frame, target: step.action.element)
            step.action = step.action.placed(p.x, p.y)
            entry["ground_raw"] = p.raw
            entry["ground_model_ms"] = p.modelMs
            entry["ground_round_ms"] = ms(t1, Date())
            let t2 = Date()
            let v = try await brain.verify(frame: frame, x: p.x, y: p.y, target: step.action.element)
            entry["verify_p"] = (v.p * 1000).rounded() / 1000
            entry["verify_round_ms"] = ms(t2, Date())
            if v.p < Brain.sure {
                // Not there: the loop records it and lets the model try something else instead of clicking blindly.
                entry["refused"] = true
                entry["thought"] = step.thought
                return Step(thought: step.thought, action: .wait, toElement: "", missing: step.action.element)
            }
        }
        if case .drag = step.action, !step.toElement.isEmpty {
            let p = try await brain.ground(frame: frame, target: step.toElement)
            step.action = step.action.dropped(at: p.x, p.y)
        }
        entry["thought"] = step.thought
        entry["action"] = step.action.summary
        return step
    }

    func resume() {
        guard !task.isEmpty else { return }
        history.append("(the user took control for a moment and may have changed the screen)")
        fly()
    }

    func stop(_ reason: String = "Zatrzymane.") {
        loop?.cancel()
        confirmation?.resume(returning: false)
        confirmation = nil
        land()
        phase = .done(reason)
    }

    func confirm(_ ok: Bool) {
        confirmation?.resume(returning: ok)
        confirmation = nil
    }

    private func fly() {
        loop?.cancel()
        phase = .connecting("Łączę się z HP")
        engaged = true
        loop = Task { await run() }
    }

    private func land() {
        engaged = false
        takeover.stop()
        marker.hide()
        screen.stop()
        mode = ""
    }

    private func userTookOver() {
        guard engaged else { return }
        if case .confirming = phase { return }
        loop?.cancel()
        land()
        disconnect += 1
        phase = .paused("Sterujesz Ty. Wznów, kiedy chcesz.")
    }

    private func userKey(_ code: UInt16) {
        if code == 53 {
            if case .confirming = phase { confirm(false); return }
            if Date().timeIntervalSince(lastEsc) < 0.8 || !engaged { stop(); return }
            lastEsc = Date()
        }
        if case .confirming = phase { return }
        userTookOver()
    }

    private func run() async {
        do {
            phase = .connecting("Łączę się z HP")
            try await brain.ensure { [weak self] s in Task { @MainActor in self?.phase = .connecting(s) } }
            try await screen.start()
            await waitForUserApp()
            try Task.checkCancellation()
            takeover.start()
            marker.show(at: exec.current())
            var repeats = 0
            var previous = ""
            var targets: [String] = []
            var points: [(Int, Int)] = []
            while stepNo < maxSteps {
                try Task.checkCancellation()
                phase = .thinking
                mode = "THINK"
                let tStep = Date()
                guard let frame = screen.jpeg() else { throw PilotError.message("Nie mam obrazu ekranu.") }
                let fast = stepNo == 0 && FastPath.match(task) != nil
                let step = try await plan(frame: frame, history: history, number: stepNo + 1)
                try Task.checkCancellation()
                guard engaged else { return }
                stepNo += 1
                lastMs = ms(tStep, Date())
                thought = step.thought
                if !step.missing.isEmpty {
                    // The check said the named target is not on the screen: no click, tell the model, count it as circling.
                    mode = "MISS"
                    target = step.missing
                    let seen = targets.suffix(4).filter { $0 == step.missing }.count
                    targets.append(step.missing)
                    history.append("looked for \"\(step.missing)\" but it is not on the screen")
                    if seen >= 1 {
                        land()
                        phase = .done("Nie widzę na ekranie: „\(step.missing)”. Przerwałem, żeby nie klikać na ślepo.")
                        return
                    }
                    continue
                }
                mode = step.action.mode
                target = step.action.target
                let at = step.action.point.map { exec.point($0.0, $0.1) }
                let check = Safety.check(step.action, at: at, task: task)
                if case .answer(let text) = step.action {
                    land()
                    phase = .done(text.isEmpty ? "Gotowe." : text)
                    return
                }
                if check.risk == .password {
                    land()
                    phase = .paused(check.label)
                    return
                }
                if check.risk != .none {
                    mode = "HOLD"
                    phase = .confirming(check.label)
                    let ok = await withCheckedContinuation { c in confirmation = c }
                    log?.write(["step": stepNo, "confirmed": ok])
                    try Task.checkCancellation()
                    if !ok {
                        land()
                        phase = .done("Nie zrobiłem tego. Zadanie zatrzymane.")
                        return
                    }
                    mode = step.action.mode
                }
                phase = .acting
                if let at { avoid(at) }
                let tAct = Date()
                try await perform(step.action)
                let acted = Date()
                try Task.checkCancellation()
                if fast {
                    // One-target command: the click was the whole task, no second model call to confirm it.
                    log?.write(["step": stepNo, "act_ms": ms(tAct, acted), "step_ms": ms(tStep, acted), "risk": "\(check.risk)"])
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    land()
                    phase = .done("Gotowe: \(task) (\(String(format: "%.1f", Double(ms(tStep, acted)) / 1000)) s)")
                    return
                }
                let expect: TimeInterval = {
                    switch step.action {
                    case .key, .doubleClick: return 2.0
                    case .write(_, let enter): return enter ? 2.0 : 0.4
                    case .wait: return 2.0
                    case .scroll: return 0.6
                    default: return 1.0
                    }
                }()
                let changed = await screen.settle(since: acted, expect: expect)
                try Task.checkCancellation()
                guard engaged else { return }
                log?.write(["step": stepNo, "act_ms": ms(tAct, acted), "settle_ms": ms(acted, Date()), "step_ms": ms(tStep, Date()),
                            "changed": changed, "risk": "\(check.risk)"])
                let line = step.action.summary + (changed ? "" : " (no visible change)")
                repeats = (line == previous && !changed) ? repeats + 1 : 0
                previous = line
                // Busy screens always "change", so also catch the model going round in circles on the same target.
                let near = step.action.point.map { p in points.suffix(4).filter { hypot(Double($0.0 - p.0), Double($0.1 - p.1)) < 25 }.count } ?? 0
                let same = step.action.element.isEmpty ? 0 : targets.suffix(4).filter { $0 == step.action.element }.count
                let circling = near >= 2 || same >= 2
                targets.append(step.action.element)
                if let pt = step.action.point { points.append(pt) }
                history.append(line)
                if history.count > 12 { history.removeFirst(history.count - 12) }
                if circling {
                    land()
                    phase = .done("Kręcę się w kółko, więc przerwałem. Spróbuj powiedzieć dokładniej, co kliknąć.")
                    log?.write(["step": stepNo, "stop": "circling"])
                    return
                }
                if repeats >= 2 {
                    land()
                    phase = .done("Utknąłem: ta sama akcja nic nie zmienia.")
                    return
                }
            }
            land()
            phase = .done("Przerwałem po \(maxSteps) krokach.")
        } catch is CancellationError {
        } catch let e as PilotError {
            if case .aborted = e { return }
            log?.write(["error": e.text])
            land()
            phase = .failed(e.text)
        } catch {
            log?.write(["error": error.localizedDescription])
            land()
            phase = .failed(error.localizedDescription)
        }
    }

    private func perform(_ a: Action) async throws {
        switch a {
        case .click(_, let x, let y): try await exec.click(exec.point(x, y))
        case .doubleClick(_, let x, let y): try await exec.click(exec.point(x, y), count: 2)
        case .rightClick(_, let x, let y): try await exec.click(exec.point(x, y), right: true)
        case .write(let t, let enter):
            try await exec.type(t)
            if enter { try await exec.key("enter") }
        case .key(let c): try await exec.key(c)
        case .scroll(let d, let n, let x, let y): try await exec.scroll(at: exec.point(x, y), direction: d, amount: n)
        case .drag(_, let x, let y, let tx, let ty): try await exec.drag(from: exec.point(x, y), to: exec.point(tx, ty))
        case .wait: try await Task.sleep(nanoseconds: 1_000_000_000)
        case .answer: break
        }
    }

    private func ms(_ a: Date, _ b: Date) -> Int { Int(b.timeIntervalSince(a) * 1000) }

    // MARK: voice tools. One action each: Gemini plans, Holo on the HP finds the target, Safety still asks.

    /// Shows the panel when an action needs the user's yes while the panel is hidden (voice mode).
    var reveal: () -> Void = {}

    /// Where a target named in words is on the screen, checked by the yes/no crop; never clicks.
    func locate(_ target: String) async -> Result<CGPoint, PilotError> {
        guard !target.isEmpty else { return .failure(.message("not visible: no target given")) }
        do {
            try await brain.ensure { _ in }
            try await screen.start()
            _ = await screen.settle(since: Date().addingTimeInterval(-0.3), expect: 0.2)
            guard let frame = screen.jpeg() else { return .failure(.message("no screen image")) }
            let p = try await brain.ground(frame: frame, target: target)
            let v = try await brain.verify(frame: frame, x: p.x, y: p.y, target: target)
            guard v.p >= Brain.sure else {
                let there = Safety.element(at: exec.point(p.x, p.y))
                let what = there.text.isEmpty ? "" : " (the closest match was \(there.role) \"\(there.text.prefix(60))\")"
                return .failure(.message("not visible: \(target)\(what). Try the visible text or icon without a place, or a keyboard shortcut."))
            }
            return .success(exec.point(p.x, p.y))
        } catch let e as PilotError {
            return .failure(e)
        } catch {
            return .failure(.message(error.localizedDescription))
        }
    }

    /// Asks Nie / Pozwól in the panel when Safety flags an action; true when allowed.
    private func allowed(_ action: Action, at: CGPoint?, task: String) async -> Bool? {
        let check = Safety.check(action, at: at, task: task)
        if check.risk == .password { return nil }
        guard check.risk != .none else { return true }
        reveal()
        mode = "HOLD"
        phase = .confirming(check.label)
        let ok = await withCheckedContinuation { c in confirmation = c }
        phase = .idle
        mode = ""
        return ok
    }

    private func acting<T>(_ body: () async throws -> T) async rethrows -> T {
        engaged = true
        defer { engaged = false }
        return try await body()
    }

    /// Gives the user's app back the keyboard before keys or text go out (G-Pilot itself must never receive them).
    var giveBack: () -> Void = {}

    private func userAppInFront() async {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier else { return }
        giveBack()
        for _ in 0..<15 where NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        // macOS may refuse to hand over activation; hiding G-Pilot always brings the user's last app back to the front.
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
            NSApp.hide(nil)
            for _ in 0..<15 where NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    func toolQuit(_ name: String, named: Bool) async -> String {
        guard let (url, label) = Apps.find(name),
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }) else {
            return "\(name) is not running"
        }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return "refused: that is G-Pilot itself" }
        if !named {
            // The user did not say this app's name: closing it (Xcode, Finder) can lose work, so ask first.
            reveal()
            mode = "HOLD"
            phase = .confirming("Zamknąć \(label)? Nie słyszałem tej nazwy.")
            let ok = await withCheckedContinuation { c in confirmation = c }
            phase = .idle
            mode = ""
            guard ok else { return "refused by the user: do not close \(label)" }
        }
        app.terminate()
        return "asked \(label) to quit"
    }

    func toolOpen(_ name: String) async -> String {
        guard let (url, label) = Apps.find(name) else { return "no app named \(name) on this Mac" }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            try? await Task.sleep(nanoseconds: 600_000_000)
            return "opened \(label)"
        } catch {
            return "could not open \(label): \(error.localizedDescription)"
        }
    }

    func toolClick(_ target: String, kind: String) async -> String {
        let p: CGPoint
        switch await locate(target) {
        case .success(let q): p = q
        case .failure(let e): return e.text
        }
        let action: Action = kind == "double" ? .doubleClick(element: target, x: 0, y: 0)
            : kind == "right" ? .rightClick(element: target, x: 0, y: 0) : .click(element: target, x: 0, y: 0)
        guard let ok = await allowed(action, at: p, task: target) else { return "refused: password field, the user types it" }
        guard ok else { return "refused by the user" }
        do {
            try await acting {
                marker.show(at: exec.current())
                defer { marker.hide() }
                try await exec.click(p, count: kind == "double" ? 2 : 1, right: kind == "right")
            }
            _ = await screen.settle(since: Date(), expect: 0.8)
            return "clicked \(target)"
        } catch {
            return "click failed: \((error as? PilotError)?.text ?? error.localizedDescription)"
        }
    }

    func toolType(_ text: String, enter: Bool) async -> String {
        guard let ok = await allowed(.write(text: text, enter: enter), at: nil, task: text) else {
            return "refused: this is a password field or a password, the user types it"
        }
        guard ok else { return "refused by the user" }
        await userAppInFront()
        do {
            try await acting {
                try await exec.type(text)
                if enter { try await exec.key("enter") }
            }
            return "typed \(text.count) characters" + (enter ? " and pressed enter" : "")
        } catch {
            return "typing failed: \((error as? PilotError)?.text ?? error.localizedDescription)"
        }
    }

    func toolKey(_ keys: String) async -> String {
        let combo = Direct.keyCombo(Direct.fold(keys)) ?? keys.lowercased().replacingOccurrences(of: " ", with: "")
        guard let ok = await allowed(.key(combo: combo), at: nil, task: keys) else { return "refused" }
        guard ok else { return "refused by the user" }
        await userAppInFront()
        do {
            try await acting { try await exec.key(combo) }
            _ = await screen.settle(since: Date(), expect: 0.5)
            return "pressed \(combo)"
        } catch {
            return "unknown key \(keys)"
        }
    }

    /// Centre of the focused window of the app in front, from Accessibility; nil when it has none.
    private func frontWindowCenter() -> CGPoint? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &w) == .success, let w,
              CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
        let win = w as! AXUIElement
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        guard s.width > 50, s.height > 50 else { return nil }
        return CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
    }

    /// Only a part of a window (sidebar, list, panel, popup) needs finding before scrolling; anything else ("December
    /// 2026", "kalendarz główny") scrolls the middle of the front window at once instead of asking the HP for 2-3 s.
    private static let subArea = try! NSRegularExpression(pattern:
        "\\b(pas\\w*|boczn\\w*|panel\\w*|list\\w*|kolumn\\w*|tabel\\w*|okienk\\w*|popup|dialog\\w*|menu|sidebar|list|column|table|pane|panel|inspector|drawer)\\b")

    func toolDraw(_ strokes: [[(Int, Int)]]) async -> String {
        let pts = strokes.map { $0.map { exec.point($0.0, $0.1) } }.filter { $0.count >= 2 }
        guard !pts.isEmpty else { return "no strokes with at least 2 points" }
        await userAppInFront()
        do {
            try await acting {
                marker.show(at: pts[0][0])
                defer { marker.hide() }
                try await exec.draw(pts)
            }
            _ = await screen.settle(since: Date(), expect: 0.4)
            return "drew \(pts.count) strokes"
        } catch {
            return "drawing failed"
        }
    }

    func toolScroll(_ direction: String, amount: Int, target: String) async -> String {
        var at = frontWindowCenter() ?? CGPoint(x: exec.screen.midX, y: exec.screen.midY)
        var note = ""
        let folded = Direct.fold(target)
        let generic = Self.subArea.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) == nil
        if !generic {
            // Scrolling is harmless: if the area is not found, scroll the middle of the screen instead of giving up.
            if case .success(let q) = await locate(target) { at = q } else { note = " (in the middle of the screen)" }
        }
        do {
            try await acting { try await exec.scroll(at: at, direction: direction.isEmpty ? "down" : direction, amount: max(1, min(40, amount))) }
            _ = await screen.settle(since: Date(), expect: 0.4)
            return "scrolled \(direction)" + note
        } catch {
            return "scroll failed"
        }
    }

    func quit() {
        loop?.cancel()
        screen.stop()
        brain.shutdown()
    }
}
