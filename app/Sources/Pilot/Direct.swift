// G-Pilot: commands that need no model at all (open or quit an app, press keys, type quoted text, scroll). They run at once.
import AppKit

enum Direct {
    enum Command {
        case open(URL, String)
        /// A web service in the default browser (Apogee): Gmail, YouTube and so on.
        case web(URL, String)
        case quit(NSRunningApplication, String)
        case key(String)
        case write(String)
        case scroll(String, Int)

        var label: String {
            switch self {
            case .open(_, let n): return "Otwieram \(n)"
            case .web(_, let n): return "Otwieram \(n) w przeglądarce"
            case .quit(_, let n): return "Zamykam \(n)"
            case .key(let c): return "Naciskam \(c)"
            case .write(let t): return "Piszę „\(t)”"
            case .scroll(let d, _): return "Przewijam \(d == "down" ? "w dół" : d == "up" ? "w górę" : d == "left" ? "w lewo" : "w prawo")"
            }
        }

        var action: Action? {
            switch self {
            case .key(let c): return .key(combo: c)
            case .write(let t): return .write(text: t, enter: false)
            default: return nil
            }
        }
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .replacingOccurrences(of: "ł", with: "l").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func strip(_ s: String, _ prefixes: [String]) -> String {
        var r = s
        var changed = true
        while changed {
            changed = false
            for p in prefixes where r.hasPrefix(p + " ") {
                r = String(r.dropFirst(p.count + 1)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
        }
        return r
    }

    private static func rest(_ f: String, after verbs: [String]) -> String? {
        for v in verbs where f.hasPrefix(v + " ") { return String(f.dropFirst(v.count + 1)).trimmingCharacters(in: .whitespaces) }
        return nil
    }

    static func match(_ task: String) -> Command? {
        let raw = task.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        let f = fold(raw)
        guard !f.isEmpty, f.count <= 80 else { return nil }

        // "pokaż ustawienia" = settings of the app in front (⌘,); "ustawienia systemowe" opens System Settings below.
        let settings = ["ustawienia", "ustawienia aplikacji", "ustawienia tej aplikacji", "preferencje", "settings", "preferences",
                        "app settings", "the settings"]
        if let r = rest(f, after: ["pokaz", "otworz", "wlacz", "show", "open"]) ?? (settings.contains(f) ? f : nil), settings.contains(r) {
            return .key("cmd+,")
        }
        if let r = rest(f, after: ["otworz", "uruchom", "wlacz", "odpal", "open", "launch", "start", "pokaz", "wejdz na", "przejdz na", "go to"]) {
            let name = strip(r, ["aplikacje", "aplikacja", "apke", "apka", "program", "the", "app", "strone", "stronke", "mi"])
            if let (url, label) = Web.find(name) { return .web(url, label) }
            if let (url, label) = Apps.find(name) { return .open(url, label) }
            return nil
        }
        if let r = rest(f, after: ["zamknij", "wylacz", "quit", "close"]) {
            if ["okno", "to okno", "karte", "te karte", "window", "this window", "tab", "this tab"].contains(r) { return .key("cmd+w") }
            let name = strip(r, ["aplikacje", "aplikacja", "apke", "apka", "program", "the", "app"])
            if let (url, label) = Apps.find(name),
               let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }) {
                return .quit(app, label)
            }
            return nil
        }
        if let r = rest(f, after: ["nacisnij", "wcisnij", "kliknij klawisz", "nacisnij klawisz", "wcisnij klawisz", "press", "hit", "press key"]) {
            return keyCombo(r).map { .key($0) }
        }
        if let r = rest(f, after: ["napisz", "wpisz", "type", "write"]) {
            // Only quoted text is typed literally; "napisz maila do mamy" is a task for the model.
            let original = raw.dropFirst(raw.count - r.count)
            let t = original.trimmingCharacters(in: .whitespaces)
            for (open, close) in [("„", "”"), ("\"", "\""), ("“", "”"), ("'", "'"), ("«", "»")] where t.hasPrefix(open) && t.hasSuffix(close) && t.count > 2 {
                return .write(String(t.dropFirst(open.count).dropLast(close.count)))
            }
            return nil
        }
        if let r = rest(f, after: ["przewin", "scroll", "przewin strone", "scroll the page"]) {
            let words = r.split(separator: " ").map(String.init)
            let dir: String? = words.contains { ["dol", "down", "nizej"].contains($0) } ? "down"
                : words.contains { ["gore", "gora", "up", "wyzej"].contains($0) } ? "up"
                : words.contains { ["lewo", "left"].contains($0) } ? "left"
                : words.contains { ["prawo", "right"].contains($0) } ? "right" : nil
            guard let dir else { return nil }
            let n = words.compactMap { Int($0) }.first ?? 5
            return .scroll(dir, max(1, min(20, n)))
        }
        return nil
    }

    private static let keyWords: [String: String] = [
        "enter": "enter", "entera": "enter", "return": "enter", "esc": "esc", "escape": "esc", "escapea": "esc", "tab": "tab", "taba": "tab",
        "tabulator": "tab", "spacje": "space", "spacja": "space", "spacji": "space", "space": "space", "backspace": "backspace",
        "delete": "delete", "home": "home", "end": "end", "pageup": "pageup", "pagedown": "pagedown"
    ]
    private static let mods: [String: String] = [
        "cmd": "cmd", "command": "cmd", "⌘": "cmd", "ctrl": "ctrl", "control": "ctrl", "alt": "alt", "option": "alt", "opt": "alt",
        "shift": "shift", "fn": "fn"
    ]

    /// "enter", "strzałkę w dół", "cmd+c", "command shift 4" → a combo Executor.key understands; nil when it is not a key.
    static func keyCombo(_ text: String) -> String? {
        var t = text.replacingOccurrences(of: "'", with: "")
        for (pl, key) in [("strzalke w dol", "down"), ("strzalka w dol", "down"), ("strzalke w gore", "up"), ("strzalka w gore", "up"),
                          ("strzalke w lewo", "left"), ("strzalka w lewo", "left"), ("strzalke w prawo", "right"), ("strzalka w prawo", "right"),
                          ("down arrow", "down"), ("up arrow", "up"), ("left arrow", "left"), ("right arrow", "right"),
                          ("arrow down", "down"), ("arrow up", "up"), ("arrow left", "left"), ("arrow right", "right")] {
            t = t.replacingOccurrences(of: pl, with: key)
        }
        let parts = t.replacingOccurrences(of: "+", with: " ").split(separator: " ").map(String.init).filter { !["i", "klawisz", "key"].contains($0) }
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var out: [String] = []
        for (i, p) in parts.enumerated() {
            if let m = mods[p], i < parts.count - 1 { out.append(m); continue }
            guard i == parts.count - 1 else { return nil }
            let k = keyWords[p] ?? p
            guard Executor.keyCodes[k] != nil else { return nil }
            out.append(k)
        }
        return out.joined(separator: "+")
    }
}

/// Web services that open in the browser rather than in an app (Jurek: "powinien otwierać w przeglądarce rzeczy").
enum Web {
    static let sites: [(names: [String], label: String, url: String)] = [
        (["gmail", "gmaila", "gmailu", "poczte", "poczta", "maile", "maila", "skrzynke", "mail"], "Gmail", "https://mail.google.com/"),
        (["youtube", "youtuba", "jutuba", "yt"], "YouTube", "https://www.youtube.com/"),
        (["kalendarz google", "google kalendarz", "google calendar"], "Kalendarz Google", "https://calendar.google.com/"),
        (["dysk", "dysk google", "google drive", "drive"], "Dysk Google", "https://drive.google.com/"),
        (["chatgpt", "chat gpt", "czat gpt"], "ChatGPT", "https://chatgpt.com/"),
        (["github", "githuba"], "GitHub", "https://github.com/"),
        (["instagram", "instagrama", "insta"], "Instagram", "https://www.instagram.com/"),
        (["facebook", "facebooka", "fejsa"], "Facebook", "https://www.facebook.com/"),
        (["mapy google", "google maps", "mapy"], "Mapy Google", "https://maps.google.com/"),
        (["tlumacz", "tlumacza", "google translate"], "Tłumacz Google", "https://translate.google.com/"),
        (["librus", "librusa", "dziennik"], "Librus", "https://portal.librus.pl/"),
        (["gzowo", "gzowo labs", "gzowo.fun"], "Gzowo Labs", "https://gzowo.fun/"),
        (["google"], "Google", "https://www.google.com/"),
    ]

    static func find(_ query: String) -> (URL, String)? {
        let q = Direct.fold(query)
        if let s = sites.first(where: { $0.names.contains(q) }), let u = URL(string: s.url) { return (u, s.label) }
        // "youtube.com", "https://…": a written address opens as it is.
        if q.range(of: #"^(https?://)?[a-z0-9-]+(\.[a-z0-9-]+)+(/\S*)?$"#, options: .regularExpression) != nil,
           let u = URL(string: q.hasPrefix("http") ? q : "https://" + q) {
            return (u, u.host ?? q)
        }
        return nil
    }
}

/// Installed apps by English name, localized name and common Polish names.
enum Apps {
    private static let polish: [String: String] = [
        "kalkulator": "calculator", "ustawienia systemowe": "system settings",
        "preferencje systemowe": "system settings", "notatki": "notes", "przypomnienia": "reminders", "kalendarz": "calendar",
        "zdjecia": "photos", "wiadomosci": "messages", "poczta": "mail", "muzyka": "music", "mapy": "maps", "kontakty": "contacts",
        "podglad": "preview", "pogoda": "weather", "zegar": "clock", "ksiazki": "books", "monitor aktywnosci": "activity monitor",
        "edytor tekstu": "textedit", "dyktafon": "voice memos", "nagrania glosowe": "voice memos", "skroty": "shortcuts",
        "dom": "home", "chrome": "google chrome", "przegladarka": "safari", "sklep": "app store", "zrzut ekranu": "screenshot",
        "terminal": "terminal", "znajdz": "find my", "aparat": "photo booth", "gry": "games", "hasla": "passwords"
    ]

    private static var cache: [(name: String, url: URL)]?

    private static func all() -> [(name: String, url: URL)] {
        if let c = cache { return c }
        let fm = FileManager.default
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        var out: [(String, URL)] = []
        for d in dirs {
            for item in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where item.hasSuffix(".app") {
                let url = URL(fileURLWithPath: d).appendingPathComponent(item)
                if d.hasSuffix("CoreServices") && item != "Finder.app" { continue }
                out.append((Direct.fold(String(item.dropLast(4))), url))
                let shown = Direct.fold(fm.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                if shown != out.last?.0 { out.append((shown, url)) }
            }
        }
        cache = out
        return out
    }

    /// Whether the user's words name this app (English, localized or Polish name), e.g. "zamknij kalkulator".
    static func mentioned(_ name: String, in words: String) -> Bool {
        let w = Direct.fold(words)
        guard let (url, label) = find(name) else { return w.contains(Direct.fold(name)) }
        let english = Direct.fold(url.deletingPathExtension().lastPathComponent)
        let names = [english, Direct.fold(label), Direct.fold(name)] + polish.filter { $0.value == english }.map(\.key)
        return names.contains { !$0.isEmpty && w.contains($0) }
    }

    static func find(_ query: String) -> (URL, String)? {
        let q = Direct.fold(query)
        guard q.count >= 2 else { return nil }
        let list = all()
        let name = polish[q] ?? q
        if let hit = list.first(where: { $0.name == name }) ?? list.first(where: { $0.name == q }) {
            return (hit.url, FileManager.default.displayName(atPath: hit.url.path).replacingOccurrences(of: ".app", with: ""))
        }
        let partial = Set(list.filter { $0.name.hasPrefix(name) || $0.name.contains(" " + name) }.map(\.url))
        if partial.count == 1, let url = partial.first {
            return (url, FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
        }
        return nil
    }
}
