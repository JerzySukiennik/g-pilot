// G-Pilot: the panel at the bottom of the screen in the "Czarny i cichy" look (design/SPEC.md): the task field, and the
// few states that need words (consent, pause, results, problems). Pitch black, opaque, sized to its content.
import AppKit
import Combine
import SwiftUI

enum Palette {
    static let base = Color(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255)
    static let raised = Color(red: 0x22 / 255, green: 0x23 / 255, blue: 0x26 / 255)
    static let hairline = Color(red: 0x2E / 255, green: 0x2F / 255, blue: 0x34 / 255)
    static let ink = Color(red: 0xED / 255, green: 0xED / 255, blue: 0xEF / 255)
    static let dim = Color(red: 0x8D / 255, green: 0x8D / 255, blue: 0x93 / 255)
    static let amber = Color(red: 1, green: 0xB5 / 255, blue: 0x47 / 255)
    static let error = Color(red: 1, green: 0x45 / 255, blue: 0x3A / 255)
    static let baseNS = NSColor(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255, alpha: 1)
    static let amberNS = NSColor(red: 1, green: 0xB5 / 255, blue: 0x47 / 255, alpha: 1)
}

final class PilotPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    let pilot: Pilot
    private var atTop = false
    private var previousApp: NSRunningApplication?
    private lazy var panel: PilotPanel = {
        let p = PilotPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 56),
                           styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { p.standardWindowButton($0)?.isHidden = true }
        p.isOpaque = true
        p.backgroundColor = .black
        p.appearance = NSAppearance(named: .darkAqua)
        p.level = .floating
        p.isMovableByWindowBackground = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingController(rootView: PanelView(pilot: pilot, controller: self))
        host.sizingOptions = []
        p.contentViewController = host
        p.delegate = self
        hideChrome(p)
        return p
    }()

    private var hideTask: Task<Void, Never>?
    private var watch: Any?

    private func hideChrome(_ p: NSWindow) {
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { p.standardWindowButton($0)?.isHidden = true }
        p.standardWindowButton(.closeButton)?.superview?.isHidden = true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        hideChrome(panel)
        hideTask?.cancel()
    }

    func windowDidResignKey(_ notification: Notification) {
        hideChrome(panel)
        if pilot.phase == .idle { hide() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled, !self.panel.isKeyWindow else { return }
            switch self.pilot.phase {
            case .done, .failed: self.panel.orderOut(nil); self.pilot.phase = .idle
            default: break
            }
        }
    }

    init(pilot: Pilot) {
        self.pilot = pilot
        super.init()
        pilot.avoid = { [weak self] p in self?.avoid(p) }
        watch = pilot.$phase.sink { [weak self] phase in
            switch phase {
            case .done, .failed: DispatchQueue.main.async { self?.scheduleHide() }
            default: self?.hideTask?.cancel()
            }
        }
        // Remember the last app the user was in, also when a gpilot:// link activated G-Pilot before show() ran.
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            MainActor.assumeIsolated { self?.previousApp = app }
        }
    }

    private var activation: NSObjectProtocol?

    var isVisible: Bool { panel.isVisible }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier { previousApp = front }
        pilot.checkAccess()
        if !panel.isVisible { place(top: false, animate: false) }
        panel.makeKeyAndOrderFront(nil)
        pilot.warmUp()
    }

    func hide() {
        hideTask?.cancel()
        let wasKey = panel.isKeyWindow
        panel.orderOut(nil)
        pilot.coolDown()
        if wasKey { previousApp?.activate() }
    }

    func toggle() {
        if pilot.busy { pilot.stop(); return }
        if panel.isVisible && panel.isKeyWindow { hide() } else { show() }
    }

    func handBack() {
        panel.orderOut(nil)
        panel.orderFrontRegardless()
        previousApp?.activate()
    }

    private func place(top: Bool, animate: Bool) {
        guard let screen = NSScreen.main else { return }
        atTop = top
        let v = screen.visibleFrame
        let f = panel.frame
        let y = top ? v.maxY - f.height - 12 : v.minY + 24
        let frame = NSRect(x: v.midX - f.width / 2, y: y, width: f.width, height: f.height)
        panel.setFrame(frame, display: true, animate: animate)
    }

    private func avoid(_ p: CGPoint) {
        let h = NSScreen.screens.first?.frame.height ?? 0
        let cocoa = NSPoint(x: p.x, y: h - p.y)
        if panel.frame.insetBy(dx: -24, dy: -24).contains(cocoa) { place(top: !atTop, animate: true) }
    }

    func fit(_ size: CGSize) {
        guard let screen = NSScreen.main else { return }
        let w = ceil(size.width), h = ceil(size.height)
        guard abs(panel.frame.height - h) > 0.5 || abs(panel.frame.width - w) > 0.5 else { return }
        let v = screen.visibleFrame
        let y = atTop ? v.maxY - h - 12 : v.minY + 24
        panel.setFrame(NSRect(x: v.midX - w / 2, y: y, width: w, height: h), display: true)
    }

    func windowDidResize(_ notification: Notification) {
        guard let screen = NSScreen.main else { return }
        let v = screen.visibleFrame
        let f = panel.frame
        let y = atTop ? v.maxY - f.height - 12 : v.minY + 24
        let origin = NSPoint(x: v.midX - f.width / 2, y: y)
        if abs(f.minX - origin.x) > 0.5 || abs(f.minY - origin.y) > 0.5 { panel.setFrameOrigin(origin) }
    }
}

/// Buttons inside the panel: raised grey, or white with black text for the one that goes ahead.
struct PressStyle: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Look.font(13))
            .padding(.horizontal, 12)
            .frame(height: 24)
            .foregroundStyle(primary ? Color.black : Color.white)
            .background(ConcentricRectangle(corners: .concentric(minimum: .fixed(12)), isUniform: true).fill(primary ? Color.white : Look.raised))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct PanelView: View {
    @ObservedObject var pilot: Pilot
    let controller: PanelController
    @ObservedObject private var look = LookState.shared
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        content
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { controller.fit($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .containerShape(.rect(cornerRadius: 16))
            .ignoresSafeArea()
            .background(WindowVisibility { look.panelVisible = $0 })
            .animation(.spring(response: 0.32, dampingFraction: 1), value: pilot.phase)
            .onAppear { focused = true }
    }

    @ViewBuilder private var content: some View {
        switch pilot.phase {
        case .idle:
            field
        case .needsAccess:
            access
        case .connecting, .thinking, .acting:
            VoiceBars(live: look.listening)
                .padding(.horizontal, 14)
                .frame(height: 30)
        case .confirming(let label):
            row {
                Text(firstSentence(label)).font(Look.font(13)).foregroundStyle(.white).lineLimit(1)
                Button("Nie") { pilot.confirm(false) }.buttonStyle(PressStyle()).keyboardShortcut(.cancelAction)
                Button("Tak") { pilot.confirm(true) }.buttonStyle(PressStyle(primary: true)).keyboardShortcut(.defaultAction)
            }
        case .paused:
            row {
                Image(systemName: "pause.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                Text("Pauza").font(Look.font(13)).foregroundStyle(.white)
                Button("Wznów") { pilot.resume(); controller.handBack() }.buttonStyle(PressStyle(primary: true))
            }
        case .done(let s):
            message(s, check: s.count <= 40)
        case .failed(let s):
            message(s, check: false)
        }
    }

    private func row<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 8) { c() }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .frame(height: 32)
    }

    private func message(_ s: String, check: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if check { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white) }
            Text(check && s.hasPrefix("Gotowe") ? "Gotowe" : s)
                .font(Look.font(14, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(5)
                .frame(maxWidth: 520, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 32)
    }

    private var field: some View {
        TextField("", text: $text, prompt: Text("Co mam zrobić?").foregroundStyle(Look.dim))
            .textFieldStyle(.plain)
            .font(Look.font(17, weight: .regular))
            .foregroundStyle(.white)
            .focused($focused)
            .onKeyPress(.return, phases: .down) { press in
                guard press.modifiers.contains(.option) else { return .ignored }
                let t = text
                guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return .handled }
                text = ""
                pilot.show(t)
                controller.handBack()
                return .handled
            }
            .onSubmit(submit)
            .padding(.horizontal, 20)
            .frame(width: 520, height: 44)
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Potrzebuję dwóch zgód: Dostępność, żeby klikać i pisać, i Nagrywanie ekranu, żeby widzieć.")
                .font(Look.font(14, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 480, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(Executor.allowed ? "Dostępność ✓" : "Dostępność") {
                    pilot.requestAccess()
                    pilot.openSettings("Privacy_Accessibility")
                }
                .buttonStyle(PressStyle(primary: !Executor.allowed))
                Button(ScreenStream.allowed ? "Nagrywanie ekranu ✓" : "Nagrywanie ekranu") {
                    pilot.requestAccess()
                    pilot.openSettings("Privacy_ScreenCapture")
                }
                .buttonStyle(PressStyle(primary: Executor.allowed && !ScreenStream.allowed))
                Spacer()
                Button("Sprawdź") { pilot.checkAccess() }.buttonStyle(PressStyle())
            }
        }
        .padding(14)
        .frame(width: 508)
    }

    /// Consent shows the action and the thing only: the first sentence, as a question.
    private func firstSentence(_ s: String) -> String {
        let cut = [". ", "? "].compactMap { s.range(of: $0)?.lowerBound }.min()
        guard let cut else { return s }
        let head = s[..<cut]
        return String(head) + (head.hasSuffix("?") ? "" : "?")
    }

    private func submit() {
        let t = text
        guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        text = ""
        pilot.start(t)
        controller.handBack()
    }
}
