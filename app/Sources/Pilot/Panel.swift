// G-Pilot: the floating autopilot panel (AP annunciator, mode readout, task field, confirmations) in the "Autopilot" style.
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
        p.backgroundColor = Palette.baseNS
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
        let y = top ? v.maxY - f.height - 12 : v.minY + 28
        let frame = NSRect(x: v.midX - f.width / 2, y: y, width: f.width, height: f.height)
        panel.setFrame(frame, display: true, animate: animate)
    }

    private func avoid(_ p: CGPoint) {
        let h = NSScreen.screens.first?.frame.height ?? 0
        let cocoa = NSPoint(x: p.x, y: h - p.y)
        if panel.frame.insetBy(dx: -24, dy: -24).contains(cocoa) { place(top: !atTop, animate: true) }
    }

    func fit(_ height: CGFloat) {
        guard let screen = NSScreen.main, abs(panel.frame.height - height) > 0.5 else { return }
        let v = screen.visibleFrame
        let y = atTop ? v.maxY - height - 12 : v.minY + 28
        panel.setFrame(NSRect(x: v.midX - 300, y: y, width: 600, height: height), display: true)
    }

    func windowDidResize(_ notification: Notification) {
        guard let screen = NSScreen.main else { return }
        let v = screen.visibleFrame
        let f = panel.frame
        let y = atTop ? v.maxY - f.height - 12 : v.minY + 28
        let origin = NSPoint(x: v.midX - f.width / 2, y: y)
        if abs(f.minX - origin.x) > 0.5 || abs(f.minY - origin.y) > 0.5 { panel.setFrameOrigin(origin) }
    }
}

struct BlurFade: ViewModifier {
    let radius: CGFloat
    let opacity: Double
    func body(content: Content) -> some View { content.blur(radius: radius).opacity(opacity) }
}

extension AnyTransition {
    static var blurFade: AnyTransition {
        .modifier(active: BlurFade(radius: 6, opacity: 0), identity: BlurFade(radius: 0, opacity: 1))
    }
}

struct PressStyle: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            .frame(height: 26)
            .foregroundStyle(primary ? Color.black : Palette.ink)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(primary ? Palette.amber : Palette.raised))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(primary ? .clear : Palette.hairline, lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.18, dampingFraction: 1), value: configuration.isPressed)
    }
}

struct Annunciator: View {
    let engaged: Bool
    let flashTrigger: Int
    @State private var lit = false
    @State private var off = false

    var body: some View {
        let on = engaged || lit
        Text(off && !engaged ? "OFF" : "AP")
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .tracking(0.6)
            .foregroundStyle(on ? Color.black : (off ? Palette.amber : Palette.dim))
            .frame(width: 38, height: 22)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(on ? Palette.amber : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(on ? Color.clear : (off ? Palette.amber : Palette.hairline), lineWidth: 1))
            .animation(.easeOut(duration: 0.12), value: on)
            .onChange(of: flashTrigger) { _, _ in flash() }
            .onChange(of: engaged) { _, now in if now { off = false } }
    }

    private func flash() {
        off = true
        Task { @MainActor in
            for i in 0..<6 {
                lit = i % 2 == 0
                try? await Task.sleep(nanoseconds: 170_000_000)
            }
            lit = false
        }
    }
}

struct PanelView: View {
    @ObservedObject var pilot: Pilot
    let controller: PanelController
    @State private var text = ""
    @FocusState private var focused: Bool

    private var spring: Animation { .spring(response: 0.34, dampingFraction: 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Annunciator(engaged: pilot.engaged, flashTrigger: pilot.disconnect)
                if pilot.busy { readout } else { field }
            }
            .frame(height: 32)
            if let detail { detail.padding(.top, 8).transition(.blurFade) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 600, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controller.fit($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Palette.base)
        .ignoresSafeArea()
        .animation(spring, value: pilot.phase)
        .onAppear { focused = true }
    }

    private var field: some View {
        HStack(spacing: 10) {
            TextField("", text: $text, prompt: Text("Co mam zrobić?").foregroundStyle(Palette.dim))
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(Palette.ink)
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
                .disabled(pilot.phase == .needsAccess)
            Menu {
                Picker("Prędkość myszy", selection: $pilot.speed) {
                    ForEach(Pilot.Speed.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.dim)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Prędkość myszy")
            Text("⌃⌥Space")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Palette.dim.opacity(0.7))
        }
    }

    private var readout: some View {
        HStack(spacing: 12) {
            Text(pilot.mode)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .tracking(0.8)
                .foregroundStyle(Palette.amber)
                .frame(minWidth: 62, alignment: .leading)
                .id("mode-" + pilot.mode)
                .transition(.blurFade)
            Text(pilot.target.isEmpty ? pilot.task : pilot.target)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .id("target-" + pilot.target)
                .transition(.blurFade)
            Spacer(minLength: 8)
            if pilot.stepNo > 0 {
                Text(String(format: "%.1f s", Double(pilot.lastMs) / 1000).replacingOccurrences(of: ".", with: ","))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.dim.opacity(0.75))
                    .contentTransition(.numericText())
                    .help("Ile trwał ostatni ruch modelu (z siecią)")
                Text(String(format: "%02d", pilot.stepNo))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.dim)
                    .contentTransition(.numericText())
            }
            Button("Stop") { pilot.stop() }
                .buttonStyle(PressStyle())
        }
    }

    private var detail: AnyView? {
        switch pilot.phase {
        case .idle:
            return nil
        case .needsAccess:
            return AnyView(access)
        case .connecting(let s):
            return AnyView(line(s, Palette.dim))
        case .thinking, .acting:
            return pilot.thought.isEmpty ? nil : AnyView(line(pilot.thought, Palette.dim).id("t-" + pilot.thought))
        case .confirming(let label):
            return AnyView(HStack(spacing: 8) {
                line(label, Palette.ink)
                Spacer(minLength: 8)
                Button("Nie") { pilot.confirm(false) }.buttonStyle(PressStyle()).keyboardShortcut(.cancelAction)
                Button("Pozwól") { pilot.confirm(true) }.buttonStyle(PressStyle(primary: true)).keyboardShortcut(.defaultAction)
            })
        case .paused(let s):
            return AnyView(HStack(spacing: 8) {
                line(s, Palette.ink)
                Spacer(minLength: 8)
                Button("Zakończ") { pilot.stop("Zakończone.") }.buttonStyle(PressStyle())
                Button("Wznów") { pilot.resume(); controller.handBack() }.buttonStyle(PressStyle(primary: true))
            })
        case .done(let s):
            return AnyView(line(s, Palette.ink))
        case .failed(let s):
            return AnyView(line(s, Palette.error))
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 10) {
            line("Pilot potrzebuje dwóch zgód: Dostępność, żeby klikać i pisać, i Nagrywanie ekranu, żeby widzieć.", Palette.ink)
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
    }

    private func line(_ s: String, _ color: Color) -> some View {
        Text(s)
            .font(.system(size: 13))
            .foregroundStyle(color)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submit() {
        let t = text
        guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        text = ""
        pilot.start(t)
        controller.handBack()
    }
}
