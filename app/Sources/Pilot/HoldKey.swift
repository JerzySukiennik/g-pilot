// G-Pilot: the one gesture. Hold ⌃⌥ to talk and to mark things on the screen with the mouse; let go to finish.
// ⌃⌥ together with any other key (⌃⌥Space, other apps' ⌃⌥ shortcuts) is a shortcut, not a hold, and is ignored.
import AppKit
import os

private let holdLog = Logger(subsystem: "fun.gzowo.gpilot", category: "hold")

@MainActor
final class HoldKey {
    /// Both keys went down: start the microphone right away so the first word is not cut (kept until confirmed).
    var onPress: () -> Void = {}
    /// Still held after `confirm` seconds with no other key: it is a hold.
    var onHold: () -> Void = {}
    /// Let go after a hold.
    var onRelease: () -> Void = {}
    /// A tap or a shortcut: drop whatever onPress started.
    var onCancel: () -> Void = {}

    private let confirm: Double = 0.18
    private var monitors: [Any] = []
    private var down = false
    private var holding = false
    private var timer: Task<Void, Never>?

    init() {
        let flags: (NSEvent) -> Void = { [weak self] e in MainActor.assumeIsolated { self?.changed(e.modifierFlags) } }
        let key: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.keyPressed() } }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: key) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { key($0); return $0 }) { monitors.append(m) }
    }

    private func changed(_ f: NSEvent.ModifierFlags) {
        let m = f.intersection(.deviceIndependentFlagsMask)
        let both = m.contains(.control) && m.contains(.option) && !m.contains(.command) && !m.contains(.shift)
        holdLog.notice("flags \(m.rawValue, privacy: .public) both=\(both, privacy: .public) down=\(self.down, privacy: .public) holding=\(self.holding, privacy: .public)")
        if both && !down {
            down = true
            onPress()
            timer?.cancel()
            timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((self?.confirm ?? 0.18) * 1_000_000_000))
                guard let self, !Task.isCancelled, self.down else { return }
                self.holding = true
                self.onHold()
            }
        } else if !both && down {
            down = false
            timer?.cancel()
            if holding {
                holding = false
                onRelease()
            } else {
                onCancel()
            }
        }
    }

    private func keyPressed() {
        guard down else { return }
        timer?.cancel()
        let was = holding
        down = false
        holding = false
        // A key during the hold (⌃⌥Space, ⌃⌥→ in another app) means a shortcut; a hold that already started ends quietly.
        if was { onRelease() } else { onCancel() }
    }
}
