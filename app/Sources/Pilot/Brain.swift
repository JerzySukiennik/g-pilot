// G-Pilot: connection to the student model on the HP (tunnel through `hp`, server start, one agent step per request).
import Foundation

@MainActor
final class Brain {
    let base = URL(string: "http://127.0.0.1:8091")!
    private let hp = NSHomeDirectory() + "/.claude/brain/bin/hp"
    private var tunnel: Process?
    private var serveStarted: Date?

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
            try await runHP(["run", "gpilot-serve", "--ram", "700",
                             "powershell -NoProfile -ExecutionPolicy Bypass -File gpilot\\hp_server\\serve.ps1"])
        }
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if await health() { return }
        }
        throw PilotError.message("Model na HP nie wstał w 2 minuty. Kolejka na HP może być zajęta.")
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

    private func runHP(_ args: [String]) async throws {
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
        if code != 0 {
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

    func step(frame: Data, task: String, history: [String]) async throws -> Reply {
        let content: [[String: Any]] = [
            ["type": "text", "text": Protocol.userText(task: task, history: history)],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + frame.base64EncodedString()]],
            ["type": "text", "text": "\n</observation>"]
        ]
        let body: [String: Any] = [
            "messages": [["role": "system", "content": Protocol.system], ["role": "user", "content": content]],
            "temperature": 0,
            "max_tokens": 256,
            "response_format": ["type": "json_schema", "json_schema": ["name": "step", "schema": "__SCHEMA__"]],
            "chat_template_kwargs": ["enable_thinking": false],
            "cache_prompt": true
        ]
        var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 40
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        req.httpBody = Data(json.replacingOccurrences(of: "\"__SCHEMA__\"", with: Protocol.schemaJSON).utf8)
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
        return Reply(step: Protocol.parse(text), raw: text, modelMs: ms)
    }
}
