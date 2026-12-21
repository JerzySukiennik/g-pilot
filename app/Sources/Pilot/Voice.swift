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
        newUtterance()
        utterance = text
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
            forwarding = true
            guard await Mic.permission() else {
                say("Pozwól G-Pilotowi na mikrofon: Ustawienia systemowe, Prywatność i ochrona, Mikrofon.")
                return
            }
        }
        on = true
        connecting = true
        board.listening = withMic || forwarding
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
                l.onTurnComplete = { [weak self] in Task { @MainActor in self?.turnDone() } }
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
            connecting = false
            if resume == nil {
                let f = DateFormatter()
                f.locale = Locale(identifier: "pl_PL")
                f.dateFormat = "EEEE, d MMMM yyyy, HH:mm"
                l.send(["clientContent": ["turns": [["role": "user", "parts": [["text": "(dzisiaj jest \(f.string(from: Date())))"]]]], "turnComplete": false]])
            }
            mic.onChunk = { [weak self] pcm, level in Task { @MainActor in self?.heardAudio(pcm, level: level) } }
            if resume == nil && withMic && !mic.running { try mic.start() }
            if !pending.isEmpty { pending.forEach { l.audio($0) }; pending = [] }
            lastSent = .distantPast
            pumpFrames()
            restarts = 0
        } catch {
            connecting = false
            stop()
            say((error as? PilotError)?.text ?? error.localizedDescription)
        }
    }

    // MARK: hold ⌃⌥ (talk and mark while held, act while talking)

    /// Audio waiting for the hold to be confirmed or the session to connect.
    private var pending: [Data] = []
    /// True while the user holds ⌃⌥ (or in the continuous mode from the menu): microphone audio goes to Gemini.
    private var forwarding = false
    private var holdSession = false

    private func heardAudio(_ pcm: Data, level: Float) {
        board.level = forwarding ? level : 0  // the pill's bars follow the voice only while it is being sent
        if forwarding, let live { live.audio(pcm); sentInHold += 1 } else if mic.running {
            pending.append(pcm)
            if pending.count > 100 { pending.removeFirst(pending.count - 100) }  // 10 s at most
        }
    }

    /// Counts holds, so a release's delayed clean-up never stops the microphone of the next hold.
    private var holdNo = 0
    private var connecting = false
    private var sentInHold = 0

    /// ⌃⌥ went down: microphone on at once (nothing is sent yet), session connecting in the background.
    func pressed() {
        holdNo += 1
        pending = []
        if !mic.running {
            mic.onChunk = { [weak self] pcm, level in Task { @MainActor in self?.heardAudio(pcm, level: level) } }
            do { try mic.start() } catch { vlog?.write(["mic_error": error.localizedDescription]) }
        }
        // A session can look alive while its socket is gone (it closed on its own); then audio went nowhere.
        if on && live?.isOpen != true && !connecting {
            vlog?.write(["live_dead_on_press": true])
            frames?.cancel()
            live?.close()
            live = nil
            on = false
        }
        if !on { holdSession = true; Task { await start(mic: false) } }
    }

    /// Still held: send what was said so far, keep sending, let the user draw. Gemini's own voice detection starts
    /// acting on pauses while the key is still down, so the agent works while the user talks.
    func held() {
        lastActivity = Date()
        board.listening = true
        board.setDrawing(true)
        newUtterance()
        forwarding = true
        sentInHold = 0
        if let live { pending.forEach { live.audio($0) }; sentInHold += pending.count; pending = [] }
        vlog?.write(["hold": "start", "live_open": live?.isOpen ?? false, "mic": mic.running])
    }

    /// Let go: a short tail so the last word arrives, then end of audio; drawing off, ink stays for the agent to see.
    func released() {
        board.setDrawing(false)
        let mine = holdNo
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, self.holdNo == mine else { return }
            self.vlog?.write(["hold": "end", "chunks_sent": self.sentInHold, "live_open": self.live?.isOpen ?? false])
            self.forwarding = false
            // Dots only when something was actually said (silence or a quick tap leaves no pill behind).
            if !self.utterance.trimmingCharacters(in: .whitespaces).isEmpty { self.startWorking() }
            self.live?.send(["realtimeInput": ["audioStreamEnd": true]])
            self.mic.stop()
            self.pending = []
            self.board.listening = false
        }
    }

    /// After the key is released the pill stays (dots) while the agent finishes; it goes when the model ends its turn
    /// with no tool running, or after 25 s with no sign of work, so it can never hang on the screen.
    private var workTimer: Task<Void, Never>?

    private func startWorking() {
        board.working = true
        workTimer?.cancel()
        workTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.board.working = false
        }
    }

    private func turnDone() {
        Task { [weak self] in
            // A tool batch may still be finishing; wait for it, then let the pill go if the key is not held again.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !self.forwarding else { return }
            await self.tools?.value
            if self.board.busy.isEmpty {
                self.workTimer?.cancel()
                self.board.working = false
            }
        }
    }

    /// A tap or a ⌃⌥ shortcut: nothing was meant for G-Pilot.
    func cancelled() {
        if !forwarding {
            mic.stop()
            pending = []
        }
    }

    func stop() {
        on = false
        forwarding = false
        holdSession = false
        pending = []
        frames?.cancel()
        tools?.cancel()
        mic.stop()
        live?.close()
        live = nil
        board.listening = false
        board.working = false
        workTimer?.cancel()
        board.busy = ""
        board.heard = ""
        heardLine = ""
        board.stopDrawing()
        if !pilot.busy { pilot.screen.stop() }
    }

    private func closed(_ why: String) {
        vlog?.write(["live_closed": why])
        guard on else { return }
        // Live sessions end on their own after a while (goAway); pick up where we were with the resumption handle.
        if restarts < 3, let handle = live?.resumeHandle {
            restarts += 1
            live = nil
            Task { await start(resume: handle) }
        } else {
            stop()
            say("Rozmowa z Gemini się skończyła (\(why)). Przytrzymaj ⌃⌥, żeby zacząć od nowa.")
        }
    }

    private var utterance = ""
    private var lastHeardAt = Date.distantPast

    private func heard(_ t: String) {
        lastActivity = Date()
        if Date().timeIntervalSince(lastHeardAt) > 1.5 { newUtterance() }
        lastHeardAt = Date()
        utterance += t
        if !forwarding && board.listening == false { startWorking() }  // the transcript of the last words came after the release
        heardLine = String((heardLine + t).suffix(160))
        board.heard = heardLine.trimmingCharacters(in: .whitespaces)
    }

    /// The user starts saying something new: log what they said before, drop old questions (this is the answer),
    /// reset the brakes and give the model a sharp picture of the screen.
    private func newUtterance() {
        if !utterance.trimmingCharacters(in: .whitespaces).isEmpty { vlog?.write(["heard": utterance.trimmingCharacters(in: .whitespaces)]) }
        utterance = ""
        sinceHeard = 0
        recent = []
        board.clearQuestions()
        if let jpeg = pilot.screen.liveJPEG(width: 1440, ink: board.strokes.map(\.points), screenWidth: board.screen.width, quality: 0.7) {
            live?.context(jpeg)
        }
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
        if !forwarding { startWorking() }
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
            // After anything that changes the screen, send what it looks like now together with the result:
            // realtime frames lag, and without this the model pressed "next month" twice before seeing the first.
            let acted = calls.contains { ["open_app", "quit_app", "click", "type_text", "press_keys", "scroll", "reveal_file", "open_file", "reveal_folder", "open_url", "compose_email", "draw_strokes"].contains($0.name) }
            if acted, self.on {
                _ = await self.pilot.screen.settle(since: Date(), expect: 0.35)
                if let jpeg = self.pilot.screen.liveJPEG(width: 1440, ink: self.board.strokes.map(\.points), screenWidth: self.board.screen.width, quality: 0.7) {
                    self.live?.context(jpeg)
                }
            }
            self.live?.respond(out)
            self.lastActivity = Date()
        }
    }

    private func run(_ c: Live.Call) async -> String {
        func s(_ k: String) -> String { (c.args[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        let acts = ["open_app", "quit_app", "click", "type_text", "press_keys", "scroll", "reveal_file", "open_file", "reveal_folder", "open_url", "compose_email", "draw_strokes"]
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
            var url: URL
            let given = (s("path") as NSString).expandingTildeInPath
            if !given.isEmpty, FileManager.default.fileExists(atPath: given) {
                url = URL(fileURLWithPath: given)
            } else {
                let found = await Files.find(s("name"), hint: s("hint"))
                guard let first = found.first else { return "no file named \(s("name")) in the home folder" }
                let hint = s("hint")
                let best = Files.fits(first, hint: hint)
                if !hint.isEmpty && best == 0 {
                    // The user named the folder in their own words ("Michael Jackson"): list every project that has
                    // the file so the model can match the meaning (Motown 25) and call again with that name as hint.
                    let have = Set(found.compactMap(Files.project))
                    let without = Files.projects().map(\.name).filter { !have.contains($0) }
                    if !have.isEmpty {
                        return "no folder path contains \"\(hint)\". Projects that have \(s("name")): " + have.sorted().prefix(80).joined(separator: ", ")
                            + ". Projects WITHOUT it: " + without.prefix(120).joined(separator: ", ")
                            + ". If the project the user means is in the first list, call again with hint set to its exact name. If it is in the second list, that project has no such file: tell the user with ask and offer to open the project folder (reveal_folder)."
                    }
                    return "no file named \(s("name")) in a folder matching \"\(hint)\". Files with that name: " + Files.describe(Array(found.prefix(8)), limit: 8)
                        + ". Pick one with path, or ask the user which one."
                }
                // Several equally good files: let the model choose from the list (it knows what the user means,
                // e.g. "the Michael Jackson folder" = Motown 25) instead of opening the most recent one.
                let tied = found.filter { Files.fits($0, hint: hint) == best }
                if tied.count > 1 {
                    return "several files fit: " + Files.describe(Array(tied.prefix(10)), limit: 10)
                        + ". Call again with path set to the one the user means; if you cannot tell, ask the user."
                }
                url = first
            }
            // `open -R` reliably opens a Finder window with the file selected and brings Finder forward;
            // NSWorkspace.activateFileViewerSelecting did nothing when called from G-Pilot in the background.
            let o = Process()
            o.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            o.arguments = c.name == "reveal_file" ? ["-R", url.path] : [url.path]
            try? o.run()
            return (c.name == "reveal_file" ? "shown in Finder: " : "opened: ") + Files.describe([url])
        case "draw_strokes":
            // [[[x,y],[x,y],...], ...] in 0-1000 screen coordinates
            let raw = (c.args["strokes"] as? [Any]) ?? []
            let strokes: [[(Int, Int)]] = raw.compactMap { s in
                (s as? [Any])?.compactMap { p -> (Int, Int)? in
                    guard let a = p as? [Any], a.count >= 2 else { return nil }
                    let x = (a[0] as? Int) ?? (a[0] as? Double).map { Int($0) }, y = (a[1] as? Int) ?? (a[1] as? Double).map { Int($0) }
                    guard let x, let y else { return nil }
                    return (max(0, min(1000, x)), max(0, min(1000, y)))
                }
            }
            board.busy = "Rysuję"
            return await pilot.toolDraw(strokes)
        case "open_url":
            var raw = s("url")
            if !raw.hasPrefix("http") { raw = "https://" + raw }
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme ?? "") else { return "not a web address: \(s("url"))" }
            NSWorkspace.shared.open(url)
            try? await Task.sleep(nanoseconds: 800_000_000)
            return "opened \(url.absoluteString) in the browser"
        case "compose_email":
            // Gmail's compose window with everything filled in; sending stays a click on Wyślij, which needs a yes.
            var c = URLComponents(string: "https://mail.google.com/mail/")!
            c.queryItems = [URLQueryItem(name: "view", value: "cm"), URLQueryItem(name: "fs", value: "1"),
                            URLQueryItem(name: "to", value: s("to")), URLQueryItem(name: "su", value: s("subject")),
                            URLQueryItem(name: "body", value: s("body"))]
            guard let url = c.url else { return "could not build the Gmail link" }
            NSWorkspace.shared.open(url)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return "Gmail compose opened in the browser with the recipient, subject and text filled in; nothing is sent. To send, click Wyślij/Send (the user confirms)."
        case "reveal_folder":
            let want = Direct.fold(s("name"))
            let all = Files.projects()
            guard let hit = all.first(where: { Direct.fold($0.name) == want }) ?? all.first(where: { Direct.fold($0.name).hasSuffix("/" + want) })
                    ?? all.first(where: { Direct.fold($0.name).contains(want) }) else {
                return "no project folder named \(s("name")). Projects: " + all.map(\.name).prefix(120).joined(separator: ", ")
            }
            let o = Process()
            o.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            o.arguments = [hit.url.path]
            try? o.run()
            return "opened the folder \(hit.name) in Finder"
        case "quit_app":
            board.busy = "Zamykam \(s("name"))"
            return await pilot.toolQuit(s("name"), named: Apps.mentioned(s("name"), in: utterance + " " + heardLine))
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
    Jesteś G-Pilotem: sterujesz Makiem użytkownika (macOS). Słyszysz go na żywo i widzisz jego ekran. Dzisiejsza data jest w pierwszej wiadomości.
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
    10. Wszystko robisz sam. Nigdy nie proś użytkownika, żeby coś kliknął albo przewinął. Pytasz tylko o informacje, których nie da się zobaczyć (np. który z kilku plików).
    11. Gdy znasz skrót klawiszowy, użyj go zamiast klikania: np. w Kalendarzu (widok miesiąca) do innej daty dochodzisz przewijaniem: scroll down (w przyszłość) albo up, amount 8 to mniej więcej tydzień, 30 to ok. miesiąc; po każdym przewinięciu sprawdź na zrzucie, czy szukany dzień jest już widoczny: nagłówek pokazuje miesiąc, którego jest najwięcej w widoku, a dni sąsiednich miesięcy są szare, więc patrz na numer dnia w siatce (np. szary 30 w rzędzie 25-31), nie na nagłówek; gdy dzień jest widoczny, skończ; cmd+t wraca do dzisiaj; nie klikaj strzałek miesięcy i nie używaj okna "przejdź do daty"; w Finderze nowe okno cmd+n; w przeglądarce nowa karta cmd+t. Po każdym kroku dostajesz zrzut ekranu "(ekran teraz)": sprawdź na nim efekt, zanim zrobisz następny krok.
    11a. Daty bez roku to najbliższa przyszła taka data.
    12. Miejsce na ekranie (lewo/prawo/góra) dopisuj do opisu celu tylko, gdy jesteś pewny. Gdy wynik to "not visible", opisz cel samym widocznym tekstem albo ikoną, bez miejsca.
    13. Gdy reveal_file albo open_file zwraca kilka plików, wybierz ten, o który chodzi użytkownikowi (np. "folder Michaela Jacksona" to ten z Motown 25) i wywołaj je ponownie z path. Jeśli nie da się zgadnąć, zapytaj przez ask, podając 2-3 nazwy folderów.
    14. Zamykaj tylko aplikacje, które użytkownik nazwał.
    14b. Do rysowania w aplikacji (np. Paint w przeglądarce: https://jspaint.app) używasz draw_strokes z punktami wewnątrz płótna, które widzisz na ostatnim zrzucie.
    14a. Serwisy internetowe otwierasz w przeglądarce przez open_url, nie w aplikacjach: maile to Gmail w przeglądarce (nie aplikacja Mail), a nowy mail piszesz przez compose_email (adresat, temat, treść), potem pokazujesz go użytkownikowi; YouTube, Kalendarz Google, Dysk, ChatGPT, GitHub, Instagram też w przeglądarce.
    15. Jeśli aplikacja pokazuje logowanie, dodawanie konta albo prośbę o hasło (np. Mail bez konta pokazuje "Add Account"), przerwij: nie wpisuj tam nic, zamknij to okno (press_keys esc) i zapytaj przez ask, jak ma to zrobić.
    16. Wysłanie wiadomości, maila albo posta zawsze potwierdza użytkownik w okienku G-Pilota; przygotuj wszystko, a na końcu poproś o zgodę.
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
             "parameters": obj(["name": ["type": "STRING", "description": "File name, e.g. README.md"], "hint": ["type": "STRING", "description": "Words from the folder path the user means (project or folder name), e.g. G-Pilot or Motown 25"], "path": ["type": "STRING", "description": "Exact path from an earlier result, when choosing among several files"]], ["name"])],
            ["name": "draw_strokes", "description": "Draw with the mouse in an app (a paint app, a canvas): each stroke is a list of [x, y] points, 0-1000 from the top-left of the screen, drawn as one drag. Look at the latest screenshot to place it inside the canvas.",
             "parameters": obj(["strokes": ["type": "ARRAY", "items": ["type": "ARRAY", "items": ["type": "ARRAY", "items": ["type": "INTEGER"]]]]], ["strokes"])],
            ["name": "open_url", "description": "Open a web address in the user's browser (Apogee). Use it for web services: Gmail, YouTube, Google Calendar, Drive, ChatGPT, GitHub, Instagram and any site.",
             "parameters": obj(["url": str], ["url"])],
            ["name": "compose_email", "description": "Open a new Gmail message in the browser with recipient, subject and body filled in. It does not send.",
             "parameters": obj(["to": str, "subject": str, "body": str], ["to"])],
            ["name": "reveal_folder", "description": "Open one of the user's project folders in Finder by its name (e.g. Motown 25, G-Pilot).",
             "parameters": obj(["name": str], ["name"])],
            ["name": "open_file", "description": "Open a file in its default app, found by its file name in the user's home folder.",
             "parameters": obj(["name": ["type": "STRING", "description": "File name"], "hint": ["type": "STRING", "description": "Words from the folder path the user means"], "path": ["type": "STRING", "description": "Exact path from an earlier result"]], ["name"])],
            ["name": "click", "description": "Click an element on the screen.",
             "parameters": obj(["target": target, "kind": ["type": "STRING", "enum": ["click", "double", "right"]]], ["target"])],
            ["name": "type_text", "description": "Type text into the focused field or editor (code too).",
             "parameters": obj(["text": str, "press_enter": ["type": "BOOLEAN"]], ["text"])],
            ["name": "press_keys", "description": "Press a key or shortcut, e.g. enter, esc, tab, cmd+s, cmd+shift+4, down.",
             "parameters": obj(["keys": str], ["keys"])],
            ["name": "scroll", "description": "Scroll the front window. Give target only to scroll a part of it (a sidebar, a list, a panel). amount 1-40 (about 3 lines each; in Calendar's month view 8 is about one week).",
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
