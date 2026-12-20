// G-Pilot: voice mode. Jurek talks, Gemini Live listens and sees the screen, and answers only with tool calls:
// it acts (open, click, type, keys, scroll) or writes and draws on the board when asked. It never speaks.
// Gemini decides what to do; Holo on the HP finds where a named target is and checks it is really there.
import AppKit

@MainActor
final class Voice: ObservableObject {
    @Published private(set) var on = false
    let board: Board
    private unowned let pilot: Pilot
    private var live: Live?
    private let mic = Mic()
    private var frames: Task<Void, Never>?
    private var tools: Task<Void, Never>?
    private var lastSent = Date.distantPast
    private var lastInk = 0
    private var lastActivity = Date()
    private var heardLine = ""
    private var restarts = 0
    private var vlog: RunLog?
    /// Brakes for a model that keeps trying the same thing: signatures of recent actions and actions since Jurek last spoke.
    private var recent: [String] = []
    private var sinceHeard = 0
    var say: (String) -> Void = { _ in }

    static let models = ["gemini-4-live", "gemini-3.1-flash-live-preview"]

    init(pilot: Pilot, board: Board) {
        self.pilot = pilot
        self.board = board
    }

    func toggle() {
        if on { stop() } else { Task { await start() } }
    }

    func set(_ want: Bool) {
        if want != on { toggle() }
    }

    // MARK: session

    /// Typed instead of spoken: starts a session without the microphone if none is running.
    func type(_ text: String) async {
        if !on { await start(mic: false) }
        guard let live else { return }
        lastActivity = Date()
        board.heard = text
        live.text(text)
    }

    private var withMic = true

    func start(resume: String? = nil, mic useMic: Bool = true) async {
        guard !on || resume != nil else { return }
        guard let key = Self.key() else {
            say("Brak klucza Gemini dla G-Pilota (keys write \"~/Library/Application Support/G-Pilot\" gemini).")
            return
        }
        if resume == nil { withMic = useMic }
        if withMic && resume == nil {
            guard await Mic.permission() else {
                say("Pozwól G-Pilotowi na mikrofon: Ustawienia systemowe, Prywatność i ochrona, Mikrofon.")
                return
            }
        }
        on = true
        board.listening = true
        board.heard = ""
        lastActivity = Date()
        if resume == nil { vlog = RunLog(task: "[voice]") }
        Task { try? await pilot.brain.ensure { _ in } }
        do {
            try await pilot.screen.start()
            var connected: Live?
            var lastError: Error?
            for model in Self.models {
                let l = Live()
                l.onCalls = { [weak self] calls in Task { @MainActor in self?.enqueue(calls) } }
                l.onHeard = { [weak self] t in Task { @MainActor in self?.heard(t) } }
                l.onClosed = { [weak self] why in Task { @MainActor in self?.closed(why) } }
                do {
                    try await l.connect(key: key, setup: Self.setup(model: model, resume: resume))
                    connected = l
                    break
                } catch {
                    lastError = error
                }
            }
            guard let l = connected else { throw lastError ?? PilotError.message("Gemini Live nie odpowiada.") }
            live = l
            mic.onChunk = { [weak l, weak board] pcm, level in
                l?.audio(pcm)
                DispatchQueue.main.async { MainActor.assumeIsolated { board?.level = level } }
            }
            if resume == nil && withMic { try mic.start() }
            lastSent = .distantPast
            pumpFrames()
            restarts = 0
        } catch {
            stop()
            say((error as? PilotError)?.text ?? error.localizedDescription)
        }
    }

    func stop() {
        on = false
        frames?.cancel()
        tools?.cancel()
        mic.stop()
        live?.close()
        live = nil
        board.listening = false
        board.busy = ""
        board.heard = ""
        heardLine = ""
        board.stopDrawing()
        if !pilot.busy { pilot.screen.stop() }
    }

    private func closed(_ why: String) {
        guard on else { return }
        // Live sessions end on their own after a while (goAway); pick up where we were with the resumption handle.
        if restarts < 3, let handle = live?.resumeHandle {
            restarts += 1
            live = nil
            Task { await start(resume: handle) }
        } else {
            stop()
            say("Rozmowa z Gemini się skończyła (\(why)). ⌃⌥V zaczyna nową.")
        }
    }

    private func heard(_ t: String) {
        lastActivity = Date()
        sinceHeard = 0
        recent = []
        heardLine = String((heardLine + t).suffix(160))
        board.heard = heardLine.trimmingCharacters(in: .whitespaces)
    }

    /// Up to 2 frames a second when the screen or the user's ink changed, otherwise one every 4 s so the model
    /// always has a recent picture. Stops listening after 5 quiet minutes.
    private func pumpFrames() {
        frames?.cancel()
        frames = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.on, let live = self.live else { return }
                if Date().timeIntervalSince(self.lastActivity) > 300 {
                    self.stop()
                    self.say("Nie słyszałem nic od 5 minut, więc przestałem słuchać. ⌃⌥V wznawia.")
                    return
                }
                let ink = self.board.strokes.reduce(0) { $0 + $1.points.count }
                let changed = self.pilot.screen.lastChange > self.lastSent || ink != self.lastInk
                guard changed || Date().timeIntervalSince(self.lastSent) > 4 else { continue }
                let strokes = self.board.strokes.map(\.points)
                if let jpeg = self.pilot.screen.liveJPEG(ink: strokes, screenWidth: self.board.screen.width) {
                    live.frame(jpeg)
                    self.lastSent = Date()
                    self.lastInk = ink
                }
            }
        }
    }

    // MARK: tools

    private func enqueue(_ calls: [Live.Call]) {
        lastActivity = Date()
        let previous = tools
        tools = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var out: [[String: Any]] = []
            for c in calls {
                guard self.on else { out.append(["id": c.id, "name": c.name, "response": ["result": "stopped by the user"]]); continue }
                let r = await self.run(c)
                out.append(["id": c.id, "name": c.name, "response": ["result": r]])
            }
            self.board.busy = ""
            self.live?.respond(out)
            self.lastActivity = Date()
        }
    }

    private func run(_ c: Live.Call) async -> String {
        func s(_ k: String) -> String { (c.args[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        let acts = ["open_app", "quit_app", "click", "type_text", "press_keys", "scroll", "reveal_file", "open_file"]
        if acts.contains(c.name) {
            let sig = c.name + "|" + s("target") + s("keys") + s("name") + s("text").prefix(40)
            let tries = recent.suffix(6).filter { $0 == sig }.count
            sinceHeard += 1
            recent.append(sig)
            if tries >= 2 {
                return "stopped: you already did exactly this \(tries) times. Do not repeat it. Close any menu you opened (press_keys esc) and ask the user with ask."
            }
            if sinceHeard > 14 {
                return "stopped: 14 actions without hearing the user. Ask the user with ask before doing more."
            }
        }
        let t0 = Date()
        let result = await perform(c)
        vlog?.write(["tool": c.name, "args": c.args.mapValues { "\($0)" }, "ms": Int(Date().timeIntervalSince(t0) * 1000), "result": result])
        return result
    }

    private func perform(_ c: Live.Call) async -> String {
        func s(_ k: String) -> String { (c.args[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        func i(_ k: String, _ d: Int) -> Int { (c.args[k] as? Int) ?? (c.args[k] as? Double).map { Int($0) } ?? d }
        func list(_ k: String) -> [String] { (c.args[k] as? [Any])?.compactMap { $0 as? String } ?? [] }
        func place() -> Board.Place { Board.Place(rawValue: s("place")) ?? .right }
        func near() async -> (CGPoint?, String?) {
            let t = s("near")
            guard !t.isEmpty else { return (nil, nil) }
            switch await pilot.locate(t) {
            case .success(let p): return (p, nil)
            case .failure(let e): return (nil, e.text)
            }
        }
        switch c.name {
        case "open_app":
            board.busy = "Otwieram \(s("name"))"
            return await pilot.toolOpen(s("name"))
        case "reveal_file", "open_file":
            board.busy = (c.name == "reveal_file" ? "Szukam w Finderze: " : "Otwieram: ") + s("name")
            let found = await Files.find(s("name"), hint: s("hint"))
            guard let url = found.first else { return "no file named \(s("name")) in the home folder" }
            let hint = s("hint").lowercased()
            if !hint.isEmpty && !url.path.lowercased().contains(hint) {
                return "no file named \(s("name")) in a folder matching \"\(s("hint"))\". G-Pilot may not have access to Downloads or Documents yet (macOS asks once); ask the user."
            }
            // `open -R` reliably opens a Finder window with the file selected and brings Finder forward;
            // NSWorkspace.activateFileViewerSelecting did nothing when called from G-Pilot in the background.
            let o = Process()
            o.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            o.arguments = c.name == "reveal_file" ? ["-R", url.path] : [url.path]
            try? o.run()
            let others = found.count > 1 ? " (\(found.count - 1) other files have this name, e.g. \(Files.describe(Array(found.dropFirst()))); if the user meant another one, use hint)" : ""
            return (c.name == "reveal_file" ? "shown in Finder: " : "opened: ") + Files.describe([url]) + others
        case "quit_app":
            board.busy = "Zamykam \(s("name"))"
            return await pilot.toolQuit(s("name"))
        case "click":
            board.busy = "Klikam: \(s("target"))"
            return await pilot.toolClick(s("target"), kind: s("kind"))
        case "type_text":
            board.busy = "Piszę"
            return await pilot.toolType(s("text"), enter: (c.args["press_enter"] as? Bool) ?? false)
        case "press_keys":
            board.busy = "Naciskam \(s("keys"))"
            return await pilot.toolKey(s("keys"))
        case "scroll":
            board.busy = "Przewijam"
            return await pilot.toolScroll(s("direction"), amount: i("amount", 5), target: s("target"))
        case "write_note":
            let (p, err) = await near()
            if let err { return err }
            return "note id=" + board.note(s("text"), place: place(), near: p, id: s("id").isEmpty ? nil : s("id"))
        case "write_list":
            let (p, err) = await near()
            if let err { return err }
            let items = list("items")
            let id = board.list(s("title"), items: items, place: place(), near: p, id: s("id").isEmpty ? nil : s("id"))
            return "list id=\(id) with \(items.count) items numbered from 1"
        case "check_item":
            let ok = board.check(s("list_id"), index: i("index", 0), done: (c.args["done"] as? Bool) ?? true)
            return ok ? "ok" : "no such list or item. Board: \(board.summary)"
        case "add_items":
            return board.addItems(s("list_id"), list("items")) ? "ok" : "no such list. Board: \(board.summary)"
        case "circle", "arrow":
            board.busy = "Szukam: \(s("target"))"
            switch await pilot.locate(s("target")) {
            case .success(let p):
                let id = c.name == "circle" ? board.circle(at: p, label: s("label")) : board.arrow(to: p, label: s("label"))
                return "\(c.name) id=\(id)"
            case .failure(let e):
                return e.text
            }
        case "ask":
            let (p, _) = await near()
            return "question id=" + board.question(s("question"), near: p)
        case "erase":
            return board.erase(s("id")) ? "ok" : "no such id. Board: \(board.summary)"
        case "clear_board":
            board.clear(ink: (c.args["ink"] as? Bool) ?? false)
            return "ok"
        case "board_state":
            return board.summary.isEmpty ? "the board is empty" : board.summary
        default:
            return "unknown tool \(c.name)"
        }
    }

    // MARK: configuration

    static func key() -> String? {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("G-Pilot/.env")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var found: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { found[parts[0]] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        if let k = found["GEMINI_API_KEY"], !k.isEmpty { return k }
        return found["GEMINI_API_KEYS"]?.split(separator: ",").first.map(String.init)
    }

    static let instructions = """
    Jesteś G-Pilotem: sterujesz Makiem użytkownika (macOS). Słyszysz go na żywo i widzisz jego ekran.
    Zasady:
    1. Nigdy nic nie mówisz na głos i nie odpowiadasz słowami. Działasz wyłącznie przez narzędzia. Po wywołaniu narzędzi milczysz.
    2. Gdy użytkownik każe coś zrobić, zrób to narzędziami krok po kroku: open_app, quit_app, click, type_text, press_keys, scroll. Aplikację zamykasz przez quit_app, nigdy przez cmd+q. Po każdym kroku spójrz na ekran, zanim zrobisz następny.
    3. W click, circle, arrow i near opisz element słowami tak, jak go widać: jego tekst albo ikonę i miejsce na ekranie, np. "przycisk Zapisz w prawym dolnym rogu okna". Nie podawaj współrzędnych.
    4. Nie piszesz ani nie rysujesz nic z własnej inicjatywy. Tablicy (write_note, write_list, circle, arrow) używasz tylko, gdy użytkownik o to prosi. Pytanie użytkownika ("co to jest?", "jak to działa?") to prośba: odpowiedz jedną krótką notatką write_note obok rzeczy, o którą pyta (near).
    4a. Różowe linie na ekranie to rysunek użytkownika: pokazuje nimi, o co mu chodzi ("to", "ten plik").
    4b. Pliki: żeby pokazać plik w Finderze, użyj reveal_file; żeby go otworzyć, open_file (nazwa pliku z rozszerzeniem, a w hint nazwa projektu, jeśli ją widać). Nie klikaj linków w czacie ani menu, żeby dostać się do pliku.
    5. Gdy wypisałeś listę na prośbę użytkownika i potem wykonujesz ją po kolei, po skończeniu każdego punktu odhacz go check_item.
    6. Gdy naprawdę musisz o coś zapytać, użyj ask z krótkim pytaniem, najlepiej przy elemencie, którego dotyczy (near). Nie pytaj o rzeczy oczywiste.
    7. Wynik narzędzia mówi, czy się udało. "not visible" znaczy, że elementu nie ma na ekranie: opisz go inaczej, przewiń albo zapytaj. "refused" znaczy, że użytkownik się nie zgodził: nie ponawiaj.
    8. Jeśli użytkownik mówi do kogoś innego albo niczego nie chce, nic nie rób.
    8a. Jeśli coś nie wychodzi po 2 próbach, przestań: zamknij menu, które otworzyłeś (press_keys esc), i zapytaj przez ask. Nie poruszaj się po menu kontekstowym strzałkami i Enterem na ślepo.
    9. Na tablicy piszesz po polsku, krótko i konkretnie, chyba że użytkownik chce inaczej. Kod piszesz w edytorze przez type_text, nie na tablicy.
    """

    static func setup(model: String, resume: String?) -> [String: Any] {
        func obj(_ props: [String: [String: Any]], _ required: [String]) -> [String: Any] {
            ["type": "OBJECT", "properties": props, "required": required]
        }
        let str: [String: Any] = ["type": "STRING"]
        let target: [String: Any] = ["type": "STRING", "description": "The element as it looks on the screen: its text or icon and where it is."]
        let place: [String: Any] = ["type": "STRING", "enum": Board.Place.allCases.map(\.rawValue), "description": "Screen region; default right."]
        let near: [String: Any] = ["type": "STRING", "description": "Optional element to put this next to, described like a click target."]
        let items: [String: Any] = ["type": "ARRAY", "items": ["type": "STRING"]]
        let tools: [[String: Any]] = [
            ["name": "open_app", "description": "Open or bring to front a Mac app by name.", "parameters": obj(["name": str], ["name"])],
            ["name": "quit_app", "description": "Quit a Mac app by name. Use this to close an app, never cmd+q.", "parameters": obj(["name": str], ["name"])],
            ["name": "reveal_file", "description": "Show a file in a new Finder window, found by its file name anywhere in the user's home folder. Use this instead of clicking links or menus.",
             "parameters": obj(["name": ["type": "STRING", "description": "File name with extension, e.g. README.md"], "hint": ["type": "STRING", "description": "Project or folder name if visible on the screen, e.g. G-Pilot"]], ["name"])],
            ["name": "open_file", "description": "Open a file in its default app, found by its file name in the user's home folder.",
             "parameters": obj(["name": ["type": "STRING", "description": "File name with extension"], "hint": ["type": "STRING", "description": "Project or folder name if known"]], ["name"])],
            ["name": "click", "description": "Click an element on the screen.",
             "parameters": obj(["target": target, "kind": ["type": "STRING", "enum": ["click", "double", "right"]]], ["target"])],
            ["name": "type_text", "description": "Type text into the focused field or editor (code too).",
             "parameters": obj(["text": str, "press_enter": ["type": "BOOLEAN"]], ["text"])],
            ["name": "press_keys", "description": "Press a key or shortcut, e.g. enter, esc, tab, cmd+s, cmd+shift+4, down.",
             "parameters": obj(["keys": str], ["keys"])],
            ["name": "scroll", "description": "Scroll the screen or the area of a target.",
             "parameters": obj(["direction": ["type": "STRING", "enum": ["up", "down", "left", "right"]], "amount": ["type": "INTEGER"], "target": target], ["direction"])],
            ["name": "write_note", "description": "Write text on the board over the screen. Only when the user asks. Pass id to replace an existing note.",
             "parameters": obj(["text": str, "place": place, "near": near, "id": str], ["text"])],
            ["name": "write_list", "description": "Write a numbered list on the board. Only when the user asks. Pass id to rewrite an existing list.",
             "parameters": obj(["title": str, "items": items, "place": place, "near": near, "id": str], ["items"])],
            ["name": "check_item", "description": "Cross out item `index` (from 1) of a board list when it is done; done=false brings it back.",
             "parameters": obj(["list_id": str, "index": ["type": "INTEGER"], "done": ["type": "BOOLEAN"]], ["list_id", "index"])],
            ["name": "add_items", "description": "Append items to a board list.", "parameters": obj(["list_id": str, "items": items], ["list_id", "items"])],
            ["name": "circle", "description": "Circle an element on the screen, with an optional short label.",
             "parameters": obj(["target": target, "label": str], ["target"])],
            ["name": "arrow", "description": "Point an arrow at an element, with an optional short label.",
             "parameters": obj(["target": target, "label": str], ["target"])],
            ["name": "ask", "description": "Show a short question to the user, next to the element it is about if given.",
             "parameters": obj(["question": str, "near": near], ["question"])],
            ["name": "erase", "description": "Remove one note, list, question, circle or arrow by id.", "parameters": obj(["id": str], ["id"])],
            ["name": "clear_board", "description": "Remove everything from the board; ink=true also removes the user's drawing.",
             "parameters": obj(["ink": ["type": "BOOLEAN"]], [])],
            ["name": "board_state", "description": "List what is on the board with ids.", "parameters": obj([:], [])],
        ]
        var setup: [String: Any] = [
            "model": "models/\(model)",
            "generationConfig": ["responseModalities": ["AUDIO"]],
            "systemInstruction": ["parts": [["text": instructions]]],
            "tools": [["functionDeclarations": tools]],
            "inputAudioTranscription": [String: Any](),
            "contextWindowCompression": ["slidingWindow": [String: Any]()],
            "sessionResumption": resume.map { ["handle": $0] } ?? [String: Any]()
        ]
        if model.hasPrefix("gemini-3.1") { setup["realtimeInputConfig"] = ["automaticActivityDetection": [String: Any]()] }
        return setup
    }
}
