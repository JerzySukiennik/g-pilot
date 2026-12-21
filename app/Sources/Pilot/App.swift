// G-Pilot: app entry, menus, shortcut and lifecycle.
import AppKit
import Carbon
import Combine

@main
@MainActor
enum PilotMain {
    static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pilot: Pilot!
    private var panel: PanelController!
    private var hotkey: Hotkey?
    private var hold: HoldKey?
    private let collector = Collector()
    private var board: Board!
    private var voice: Voice!
    private var demo: LookDemo?
    private var phaseWatch: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let lookDemo = CommandLine.arguments.contains("--look-demo")
        pilot = Pilot()
        panel = PanelController(pilot: pilot)
        NSApp.mainMenu = menu()
        if !lookDemo { hotkey = Hotkey { [weak self] in MainActor.assumeIsolated { self?.panel.toggle() } } }
        board = Board()
        voice = Voice(pilot: pilot, board: board)
        voice.say = { [weak self] text in
            self?.pilot.phase = .done(text)
            self?.panel.show()
        }
        pilot.reveal = { [weak self] in self?.panel.show() }
        pilot.giveBack = { [weak self] in self?.panel.handBack() }
        pilot.voiceTakes = { [weak self] text in
            guard let self else { return false }
            // Instant commands and single clicks stay local. Anything longer goes to Gemini: the small model on the HP
            // cannot plan ("otwórz painta i narysuj ludzika" made it open new windows in a loop).
            if !self.voice.on && (Direct.match(text) != nil || FastPath.match(text) != nil || Voice.key() == nil) { return false }
            self.panel.handBack()
            Task { await self.voice.type(text) }
            return true
        }
        wireLook()
        if lookDemo {
            demo = LookDemo(pilot: pilot, panel: panel, board: board)
            demo?.run()
            return
        }
        // Hold ⌃⌥: talk and mark with the mouse, let go to finish (replaces ⌃⌥V and ⌃⌥D).
        let h = HoldKey()
        h.onPress = { [weak self] in self?.voice.pressed() }
        h.onHold = { [weak self] in
            // The pill takes the panel's place at the bottom while Jurek talks (look E hides it under the panel).
            if self?.panel.isVisible == true { self?.panel.hide() }
            self?.voice.held()
        }
        h.onRelease = { [weak self] in self?.voice.released() }
        h.onCancel = { [weak self] in self?.voice.cancelled() }
        hold = h
        collector.paused = { [weak self] in (self?.pilot.busy ?? false) || !(self?.board.busy.isEmpty ?? true) }
        collector.start()
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs = []
            DispatchQueue.main.async { [weak self] in self?.application(NSApp, open: urls) }
        }
        panel.show()
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panel.show()
        return false
    }

    /// A gpilot:// link can launch G-Pilot, and AppKit then delivers it before applicationDidFinishLaunching:
    /// keep it until everything exists (handling it right away crashed on the not yet created pilot).
    private var pendingURLs: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        guard pilot != nil, voice != nil, panel != nil else {
            pendingURLs += urls
            return
        }
        for url in urls where url.scheme == "gpilot" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            switch url.host {
            case "run":
                if let t = items.first(where: { $0.name == "task" })?.value, !t.isEmpty {
                    panel.show()
                    pilot.start(t)
                    panel.handBack()
                }
            case "show":
                if let t = items.first(where: { $0.name == "task" })?.value, !t.isEmpty {
                    panel.show()
                    pilot.show(t)
                    panel.handBack()
                }
            case "stop":
                pilot.stop()
            case "say":
                if let t = items.first(where: { $0.name == "text" })?.value, !t.isEmpty {
                    panel.handBack()
                    Task { await voice.type(t) }
                }
            case "listen":
                switch items.first(where: { $0.name == "on" })?.value {
                case "1": voice.set(true)
                case "0": voice.set(false)
                default: voice.toggle()
                }
            case "access":
                panel.show()
                pilot.requestAccess()
                pilot.openSettings(Executor.allowed ? "Privacy_ScreenCapture" : "Privacy_Accessibility")
            default:
                panel.show()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard demo == nil else { return }
        pilot.checkAccess()
    }

    /// The look (design/SPEC.md): ink colour from the live frames, and the pointer's think / pause / shake from the phase.
    private func wireLook() {
        board.isLight = { [weak pilot] r in
            (pilot?.screen.luminance(in: r, screenWidth: CGDisplayBounds(CGMainDisplayID()).width) ?? 0) > Look.lightLuma
        }
        pilot.marker.isLight = board.isLight
        var wasPaused = false
        phaseWatch = pilot.$phase.sink { [weak pilot] phase in
            guard let m = pilot?.marker else { return }
            m.think(phase == .thinking)
            var paused = false
            if case .paused = phase { paused = true }
            if paused != wasPaused { m.pause(paused); wasPaused = paused }
            if case .failed(let s) = phase, s.hasPrefix("Nie widzę") { m.shake() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        voice.stop()
        pilot.quit()
    }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Pokaż Pilota", action: #selector(showPanel), keyEquivalent: "p").target = self
        appMenu.addItem(withTitle: "Słuchaj cały czas / przestań", action: #selector(toggleVoice), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Rysuj / przestań", action: #selector(toggleDraw), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Wyczyść tablicę", action: #selector(clearBoard), keyEquivalent: "").target = self
        let collect = NSMenuItem(title: "Zbieraj lekcje w tle", action: #selector(toggleCollect(_:)), keyEquivalent: "")
        collect.target = self
        collect.state = collector.enabled ? .on : .off
        appMenu.addItem(collect)
        let speedItem = NSMenuItem(title: "Prędkość myszy", action: nil, keyEquivalent: "")
        let speedMenu = NSMenu(title: "Prędkość myszy")
        for sp in Pilot.Speed.allCases {
            let i = speedMenu.addItem(withTitle: sp.rawValue, action: #selector(setSpeed(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = sp.rawValue
        }
        speedItem.submenu = speedMenu
        appMenu.addItem(speedItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Zakończ G-Pilot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        bar.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edycja")
        edit.addItem(withTitle: "Cofnij", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Wytnij", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopiuj", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Wklej", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Zaznacz wszystko", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        bar.addItem(editItem)
        return bar
    }

    @objc private func showPanel() { panel.show() }
    @objc private func toggleVoice() { voice.toggle() }
    @objc private func toggleDraw() { board.toggleDrawing() }
    @objc private func clearBoard() { board.clear() }
    @objc private func toggleCollect(_ item: NSMenuItem) {
        collector.enabled.toggle()
        item.state = collector.enabled ? .on : .off
    }
    @objc private func setSpeed(_ sender: NSMenuItem) {
        if let r = sender.representedObject as? String, let sp = Pilot.Speed(rawValue: r) { pilot.speed = sp }
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(setSpeed(_:)) { item.state = (item.representedObject as? String) == pilot.speed.rawValue ? .on : .off }
        return true
    }
}
