// G-Pilot: stops before sending, deleting, paying or typing into password fields, using the real UI element under the action.
import AppKit
import ApplicationServices

enum Risk {
    case none, send, delete, pay, password, window
}

struct SafetyCheck {
    let risk: Risk
    let label: String
}

enum Safety {
    private static let messaging: Set<String> = [
        "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "com.apple.mail", "com.tinyspeck.slackmacgap",
        "com.hnc.Discord", "ru.keepcoder.Telegram", "com.facebook.archon", "com.microsoft.teams2", "us.zoom.xos"
    ]
    private static let send = pattern("send|wyslij|wysli|post|opublikuj|publish|reply|odpowiedz|submit|tweet|share|udostepnij|przeslij|komentuj")
    private static let delete = pattern("delete|usun|remove|trash|kosz|oproznij|erase|wymaz|discard|odrzuc|wyczysc|empty trash")
    private static let pay = pattern("pay|zaplac|zaplaty|platnosc|platnosci|buy|kup|kupuje|order|zamow|zamawiam|checkout|purchase|subscribe|subskrybuj|zakup|doladuj|przelew|transfer|oplac|place order")
    private static let secret = pattern("password|haslo|hasla|passcode|pin|kod sms|cvv|cvc")
    private static let messageField = pattern("message|wiadomosc|wiadomosci|chat|czat|comment|komentarz|reply|odpowiedz")

    private static func pattern(_ words: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "\\b(\(words))\\b", options: [.caseInsensitive])
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .replacingOccurrences(of: "ł", with: "l")
    }

    private static func hits(_ r: NSRegularExpression, _ s: String) -> Bool {
        let f = fold(s)
        return r.firstMatch(in: f, range: NSRange(f.startIndex..., in: f)) != nil
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return "" }
        return (v as? String) ?? ""
    }

    /// Subrole of the element under a point ("AXCloseButton", "AXMinimizeButton", ...).
    static func subrole(at p: CGPoint) -> String {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success,
              let el else { return "" }
        return attr(el, kAXSubroleAttribute as String)
    }

    private static let closing = pattern("zamknij|zamkn|minimalizuj|zminimalizuj|schowaj|ukryj|pelny ekran|powieksz|close|minimi[sz]e|hide|full ?screen|zoom|quit|wylacz")

    static func element(at p: CGPoint) -> (role: String, text: String) {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success,
              let el else { return ("", "") }
        let text = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute]
            .map { attr(el, $0 as String) }.filter { !$0.isEmpty && $0.count < 120 }.joined(separator: " ")
        return (attr(el, kAXRoleAttribute as String), text)
    }

    /// Title of the highlighted item of an open menu (context menus are driven with arrows and Enter).
    static func highlightedMenuItem() -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return "" }
        let el = v as! AXUIElement
        guard attr(el, kAXRoleAttribute as String) == "AXMenuItem" else { return "" }
        return attr(el, kAXTitleAttribute as String)
    }

    static func focusedIsSecure() -> Bool {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return false }
        let el = v as! AXUIElement
        return attr(el, kAXSubroleAttribute as String) == "AXSecureTextField" || attr(el, kAXRoleAttribute as String) == "AXSecureTextField"
    }

    static func check(_ action: Action, at p: CGPoint?, task: String = "") -> SafetyCheck {
        let app = NSWorkspace.shared.frontmostApplication
        // A small model that cannot find its target tends to land on the window's traffic lights: closing the user's
        // window looks like a crash, so those buttons need a yes unless the task itself asks for it.
        if let p, action.point != nil, !hits(closing, task) {
            let sub = subrole(at: p)
            let names = ["AXCloseButton": "zamknąć okno", "AXMinimizeButton": "zminimalizować okno",
                         "AXFullScreenButton": "przełączyć okno na pełny ekran", "AXZoomButton": "powiększyć okno"]
            if let what = names[sub] {
                return SafetyCheck(risk: .window, label: "Chcę \(what) \(app?.localizedName ?? ""), a zadanie o to nie prosi. Pozwolić?")
            }
        }
        let appName = app?.localizedName ?? ""
        let inMessenger = messaging.contains(app?.bundleIdentifier ?? "")
        switch action {
        case .click(let e, _, _), .doubleClick(let e, _, _):
            let ax: (role: String, text: String) = p.map(element(at:)) ?? (role: "", text: "")
            let words = e + " " + ax.text
            let name = ax.text.isEmpty ? e : ax.text
            if hits(pay, words) { return SafetyCheck(risk: .pay, label: "Kliknąć „\(name)” w \(appName). To może być płatność albo zakup.") }
            if hits(delete, words) { return SafetyCheck(risk: .delete, label: "Kliknąć „\(name)” w \(appName). To może coś usunąć.") }
            if hits(send, words) { return SafetyCheck(risk: .send, label: "Kliknąć „\(name)” w \(appName). To może coś wysłać.") }
        case .write(let t, let enter):
            if focusedIsSecure() { return SafetyCheck(risk: .password, label: "To pole hasła. Wpisz je sam, potem wznów.") }
            if enter && (inMessenger || hits(messageField, t)) {
                return SafetyCheck(risk: .send, label: "Wpisać „\(t)” i nacisnąć Enter w \(appName)? To może coś wysłać.")
            }
        case .key(let c):
            let k = c.lowercased().replacingOccurrences(of: " ", with: "")
            if ["enter", "return", "space"].contains(k) {
                let item = highlightedMenuItem()
                if !item.isEmpty && (hits(delete, item) || hits(send, item) || hits(pay, item)) {
                    return SafetyCheck(risk: .delete, label: "Wybrać „\(item)” z menu w \(appName)?")
                }
            }
            if k == "cmd+enter" || k == "cmd+return" || k == "ctrl+enter" {
                return SafetyCheck(risk: .send, label: "Nacisnąć \(c) w \(appName)? To zwykle wysyła.")
            }
            if (k == "enter" || k == "return") && inMessenger {
                return SafetyCheck(risk: .send, label: "Nacisnąć Enter w \(appName). To może wysłać wiadomość.")
            }
            if k == "cmd+q" || k == "command+q" {
                return SafetyCheck(risk: .window, label: "Nacisnąć ⌘Q, czyli zamknąć \(appName)?")
            }
            if k == "cmd+backspace" || k == "cmd+delete" || k == "shift+cmd+backspace" || k == "cmd+shift+backspace" || k == "cmd+shift+delete" {
                return SafetyCheck(risk: .delete, label: "Nacisnąć \(c) w \(appName). To usuwa.")
            }
        default:
            break
        }
        if case .write(let t, _) = action, hits(secret, t) {
            return SafetyCheck(risk: .password, label: "Wygląda na hasło albo kod. Wpisz je sam, potem wznów.")
        }
        return SafetyCheck(risk: .none, label: "")
    }
}
