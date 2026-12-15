// G-Pilot: app entry, menus, shortcut and lifecycle.
import AppKit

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

    func applicationDidFinishLaunching(_ notification: Notification) {
        pilot = Pilot()
        panel = PanelController(pilot: pilot)
        NSApp.mainMenu = menu()
        hotkey = Hotkey { [weak self] in MainActor.assumeIsolated { self?.panel.toggle() } }
        panel.show()
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panel.show()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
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
        pilot.checkAccess()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pilot.quit()
    }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Pokaż Pilota", action: #selector(showPanel), keyEquivalent: "p").target = self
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
}
