// G-Pilot: connection to the student model on the HP (tunnel through `hp`, server start, one agent step per request).
import Foundation

@MainActor
final class Brain {
    let base = URL(string: "http://127.0.0.1:8091")!
    private let hp = NSHomeDirectory() + "/.claude/brain/bin/hp"
    private var tunnel: Process?
    private var serveStarted: Date?
    /// Set after the first image went through the freshly started server.
    var primed = false

    private var env: [String: String] {
        var e = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        e["PATH"] = "/usr/local/bin:/opt/homebrew/bin:\(home)/.local/bin:\(home)/.local/node/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return e
    }

    private var logURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("G-Pilot")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tunnel.log")
    }

    func health() async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("health"))
        req.timeoutInterval = 3
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return String(decoding: data, as: UTF8.self).contains("ok")
    }

    private var ensuring: Task<Void, Error>?

    func ensure(_ say: @escaping (String) -> Void) async throws {
        if let t = ensuring { return try await t.value }
        let t = Task { try await connect(say) }
        ensuring = t
        defer { ensuring = nil }
        try await t.value
    }

    private func portOpen() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(8091).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    private func connect(_ say: @escaping (String) -> Void) async throws {
        if !portOpen() {
            say("Łączę się z HP")
            if tunnel?.isRunning != true { try startTunnel() }
            for _ in 0..<100 where !portOpen() {
                try await Task.sleep(nanoseconds: 300_000_000)
                if tunnel?.isRunning != true { break }
            }
            guard portOpen() else {
                throw PilotError.message("Nie mogę połączyć się z HP. Sprawdź, czy laptop jest włączony i ma internet.")
            }
        }
        if await health() { return }
        if serveStarted.map({ Date().timeIntervalSince($0) > 150 }) ?? true {
            say("Uruchamiam model na HP")
            serveStarted = Date()
            primed = false
            // `hp desktop` starts at once instead of waiting in the HP job queue behind long jobs; exit 3 means it already runs.
            try await runHP(["desktop", "gpilot-serve", "--ram", "700",
                             "powershell -NoProfile -ExecutionPolicy Bypass -File gpilot\\hp_server\\serve.ps1"], okCodes: [0, 3])
        }
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if await health() { return }
        }
        throw PilotError.message("Model na HP nie wstał w 2 minuty. Może brakuje tam wolnej pamięci (hp status).")
    }

    private func startTunnel() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: hp)
        p.arguments = ["tunnel", "8091"]
        p.environment = env
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let h = try FileHandle(forWritingTo: logURL)
        p.standardOutput = h
        p.standardError = h
        try p.run()
        tunnel = p
    }

    private func runHP(_ args: [String], okCodes: Set<Int32> = [0]) async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: hp)
        p.arguments = args
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let code: Int32 = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                p.waitUntilExit()
                c.resume(returning: p.terminationStatus)
            }
        }
        if !okCodes.contains(code) {
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw PilotError.message("HP: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    func shutdown() {
        if tunnel?.isRunning == true { tunnel?.terminate() }
        tunnel = nil
    }

    struct Reply {
        let step: Step?
        let raw: String
        let modelMs: Int
    }

    struct Point {
        let x: Int
        let y: Int
        let raw: String
        let modelMs: Int
    }

    /// Probability that the spot the grounding picked really is the target: a yes/no question about a 360×220 crop
    /// around the point with a red ring at its centre. Measured (tools/hp_speed/verify.py): real targets median 0.70,
    /// targets that are not on the screen median 0.35 (p90 0.46), so below `Brain.sure` the click is refused.
    static let sure = 0.5

    func verify(frame: Data, x: Int, y: Int, target: String) async throws -> (p: Double, ms: Int) {
        guard let crop = Crop.ring(frame: frame, x: x, y: y) else { return (1, 0) }
        let q = "The red circle marks the spot where a click would land. Is the element inside the red circle this target: \(target)? " +
            "Answer yes only if that exact element is inside the circle."
        let content: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + crop.base64EncodedString()]],
            ["type": "text", "text": q]
        ]
        let (text, ms, probs) = try await complete(messages: [["role": "user", "content": content]],
                                                   schema: #"{"type":"object","properties":{"answer":{"enum":["yes","no"]}},"required":["answer"]}"#,
                                                   maxTokens: 8, logprobs: true)
        if let (y, n) = probs { return (y / max(y + n, 1e-9), ms) }
        return (text.contains("yes") ? 1 : 0, ms)
    }

    /// What to do next, with the target named in words (no coordinates).
    func decide(frame: Data, task: String, history: [String]) async throws -> Reply {
        let content: [[String: Any]] = [
            ["type": "text", "text": Protocol.userText(task: task, history: history)],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + frame.base64EncodedString()]],
            ["type": "text", "text": "\n</observation>"]
        ]
        let (text, ms, _) = try await complete(
            messages: [["role": "system", "content": Protocol.decideSystem], ["role": "user", "content": content]],
            schema: Protocol.decideSchemaJSON, maxTokens: 200)
        return Reply(step: Protocol.parse(text), raw: text, modelMs: ms)
    }

    /// Where a target is on the frame, in [0, 1000] coordinates. Holo's own grounding format: about 14 tokens out.
    func ground(frame: Data, target: String) async throws -> Point {
        let content: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + frame.base64EncodedString()]],
            ["type": "text", "text": Protocol.groundPrompt(target)]
        ]
        let (text, ms, _) = try await complete(messages: [["role": "user", "content": content]], schema: Protocol.pointSchemaJSON, maxTokens: 24)
        guard let p = Protocol.parsePoint(text) else { throw PilotError.message("Model nie wskazał miejsca na ekranie.") }
        return Point(x: p.0, y: p.1, raw: text, modelMs: ms)
    }

    /// One-token text request: resets the HP server's idle timer without touching the GPU much.
    func keepAlive() async {
        var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "messages": [["role": "user", "content": "ok"]], "max_tokens": 1, "chat_template_kwargs": ["enable_thinking": false]
        ])
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Returns the text, model milliseconds and, with `logprobs`, the probabilities of "yes" and "no" at the answer token.
    private func complete(messages: [[String: Any]], schema: String, maxTokens: Int,
                          logprobs: Bool = false) async throws -> (String, Int, (Double, Double)?) {
        var body: [String: Any] = [
            "messages": messages,
            "temperature": 0,
            "max_tokens": maxTokens,
            "response_format": ["type": "json_schema", "json_schema": ["name": "step", "schema": "__SCHEMA__"]],
            "chat_template_kwargs": ["enable_thinking": false],
            "cache_prompt": true
        ]
        if logprobs { body["logprobs"] = true; body["top_logprobs"] = 5 }
        var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 40
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        // The schema goes in verbatim: JSONSerialization would reorder its keys and the model follows key order.
        req.httpBody = Data(json.replacingOccurrences(of: "\"__SCHEMA__\"", with: schema).utf8)
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: req)
        } catch {
            if (error as? URLError)?.code == .cancelled { throw PilotError.aborted }
            throw PilotError.message("Model na HP nie odpowiada (\(error.localizedDescription)).")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PilotError.message("Model zwrócił coś nieczytelnego.")
        }
        if let err = obj["error"] as? [String: Any] {
            throw PilotError.message("Model: \(err["message"] as? String ?? "błąd")")
        }
        let text = ((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String ?? ""
        let t = obj["timings"] as? [String: Any]
        let ms = Int(((t?["prompt_ms"] as? Double) ?? 0) + ((t?["predicted_ms"] as? Double) ?? 0))
        var yesNo: (Double, Double)?
        let tokens = (((obj["choices"] as? [[String: Any]])?.first?["logprobs"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
        for tok in tokens {
            var top: [String: Double] = [:]
            for alt in (tok["top_logprobs"] as? [[String: Any]]) ?? [] {
                let key = ((alt["token"] as? String) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                if let lp = alt["logprob"] as? Double { top[key] = max(top[key] ?? -100, lp) }
            }
            if top["yes"] != nil || top["no"] != nil {
                yesNo = (exp(top["yes"] ?? -30), exp(top["no"] ?? -30))
                break
            }
        }
        return (text, ms, yesNo)
    }
}
