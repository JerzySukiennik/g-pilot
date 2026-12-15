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
        var pointsPerSecond: Double { self == .slow ? 900 : self == .normal ? 1800 : 3600 }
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
    private let maxSteps = 30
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
        exec.shouldAbort = { [weak self] in self?.engaged != true }
        exec.onMove = { [weak self] p in self?.marker.move(to: p) }
        exec.onClick = { [weak self] _ in self?.marker.capture() }
        takeover.isOurs = { [weak self] e in
            if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == Executor.tag { return true }
            guard let self, e.type == .mouseMoved || e.type == .leftMouseDragged else { return false }
            let p = e.cgEvent?.location ?? .zero
            return Date().timeIntervalSince(self.exec.lastPosted == .zero ? .distantPast : self.exec.lastPostedAt) < 0.06
                && hypot(p.x - self.exec.lastPosted.x, p.y - self.exec.lastPosted.y) < 3
        }
        takeover.onMouse = { [weak self] in self?.userTookOver() }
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
        }
    }

    func coolDown() {
        if !busy { screen.stop() }
    }

    func start(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, hasAccess else { checkAccess(); return }
        task = t
        history = []
        stepNo = 0
        thought = ""
        target = ""
        log = RunLog(task: t)
        fly()
    }

    func show(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, hasAccess else { checkAccess(); return }
        task = t
        stepNo = 0
        thought = ""
        target = ""
        log = RunLog(task: "[show] " + t)
        phase = .connecting("Łączę się z HP")
        loop?.cancel()
        loop = Task { await preview() }
    }

    private func preview() async {
        do {
            phase = .connecting("Łączę się z HP")
            try await brain.ensure { [weak self] s in Task { @MainActor in self?.phase = .connecting(s) } }
            try await screen.start()
            phase = .thinking
            mode = "THINK"
            guard let frame = screen.jpeg() else { throw PilotError.message("Nie mam obrazu ekranu.") }
            let t0 = Date()
            let reply = try await brain.step(frame: frame, task: task, history: [])
            lastMs = Int(Date().timeIntervalSince(t0) * 1000)
            log?.frame(1, frame)
            log?.write(["step": 1, "raw": reply.raw, "model_ms": reply.modelMs, "round_ms": lastMs, "mode": "show"])
            guard let step = reply.step else { throw PilotError.message("Model odpowiedział nie na temat.") }
            thought = step.thought
            mode = step.action.mode
            target = step.action.target
            if let p = step.action.point {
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
            try Task.checkCancellation()
            takeover.start()
            marker.show(at: exec.current())
            var repeats = 0
            var previous = ""
            while stepNo < maxSteps {
                try Task.checkCancellation()
                phase = .thinking
                mode = "THINK"
                guard let frame = screen.jpeg() else { throw PilotError.message("Nie mam obrazu ekranu.") }
                let t0 = Date()
                let reply = try await brain.step(frame: frame, task: task, history: history)
                try Task.checkCancellation()
                guard engaged else { return }
                stepNo += 1
                lastMs = Int(Date().timeIntervalSince(t0) * 1000)
                log?.frame(stepNo, frame)
                guard let step = reply.step else {
                    log?.write(["step": stepNo, "raw": reply.raw, "error": "parse"])
                    throw PilotError.message("Model odpowiedział nie na temat.")
                }
                thought = step.thought
                mode = step.action.mode
                target = step.action.target
                let at = step.action.point.map { exec.point($0.0, $0.1) }
                let check = Safety.check(step.action, at: at)
                log?.write(["step": stepNo, "thought": step.thought, "action": step.action.summary, "raw": reply.raw,
                            "model_ms": reply.modelMs, "round_ms": lastMs, "risk": "\(check.risk)"])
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
                let acted = Date()
                try await perform(step.action)
                let expect: TimeInterval = {
                    switch step.action {
                    case .key, .doubleClick: return 2.5
                    case .write(_, let enter): return enter ? 2.5 : 0.5
                    case .wait: return 2.0
                    case .scroll: return 0.8
                    default: return 1.2
                    }
                }()
                let changed = await screen.settle(since: acted, expect: expect)
                let line = step.action.summary + (changed ? "" : " (no visible change)")
                repeats = (line == previous && !changed) ? repeats + 1 : 0
                previous = line
                history.append(line)
                if history.count > 12 { history.removeFirst(history.count - 12) }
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
            land()
            phase = .failed(e.text)
        } catch {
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

    func quit() {
        loop?.cancel()
        screen.stop()
        brain.shutdown()
    }
}
