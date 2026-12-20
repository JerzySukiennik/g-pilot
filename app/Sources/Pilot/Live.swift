// G-Pilot: Gemini Live connection. It hears the microphone, sees screen frames and answers only with tool calls;
// its audio output is never played.
import Foundation

final class Live: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    struct Call: @unchecked Sendable {
        let id: String
        let name: String
        let args: [String: Any]
    }

    static let endpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!

    var onCalls: (([Call]) -> Void)?
    var onCancel: (([String]) -> Void)?
    var onHeard: ((String) -> Void)?
    var onClosed: ((String) -> Void)?
    var onTurnComplete: (() -> Void)?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private let lock = NSLock()
    private var ready: CheckedContinuation<Void, Error>?
    private var closed = false
    private(set) var resumeHandle: String?

    /// False once the socket closed for any reason (goAway, network, server error).
    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return !closed && task != nil
    }

    func connect(key: String, setup: [String: Any]) async throws {
        var req = URLRequest(url: Self.endpoint)
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let t = s.webSocketTask(with: req)
        t.maximumMessageSize = 16 << 20
        session = s
        task = t
        t.resume()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock(); ready = c; lock.unlock()
            send(["setup": setup])
            receive()
        }
    }

    func send(_ obj: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    func audio(_ pcm: Data) {
        send(["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm.base64EncodedString()]]])
    }

    func frame(_ jpeg: Data) {
        send(["realtimeInput": ["video": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]])
    }

    /// A sharp full screenshot added to the context without asking for a reply. Live downsizes realtime video frames,
    /// so the model gets one of these when the user starts speaking and judges places and small text better.
    func context(_ jpeg: Data) {
        send(["clientContent": ["turns": [["role": "user", "parts": [
            ["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]],
            ["text": "(ekran teraz)"]
        ]]], "turnComplete": false]])
    }

    /// A typed request in place of speech (gpilot://say, tests).
    func text(_ t: String) {
        send(["clientContent": ["turns": [["role": "user", "parts": [["text": t]]]], "turnComplete": true]])
    }

    func respond(_ responses: [[String: Any]]) {
        send(["toolResponse": ["functionResponses": responses]])
    }

    func close() {
        lock.lock(); closed = true; lock.unlock()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.finish(e.localizedDescription)
            case .success(let msg):
                var data: Data?
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: break
                }
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.handle(obj) }
                self.receive()
            }
        }
    }

    private func handle(_ m: [String: Any]) {
        if m["setupComplete"] != nil {
            lock.lock(); let r = ready; ready = nil; lock.unlock()
            r?.resume()
        }
        if let tc = m["toolCall"] as? [String: Any], let fcs = tc["functionCalls"] as? [[String: Any]] {
            let calls = fcs.compactMap { f -> Call? in
                guard let id = f["id"] as? String, let name = f["name"] as? String else { return nil }
                return Call(id: id, name: name, args: f["args"] as? [String: Any] ?? [:])
            }
            if !calls.isEmpty { onCalls?(calls) }
        }
        if let c = m["toolCallCancellation"] as? [String: Any], let ids = c["ids"] as? [String] { onCancel?(ids) }
        if let sc = m["serverContent"] as? [String: Any], (sc["turnComplete"] as? Bool) == true { onTurnComplete?() }
        if let sc = m["serverContent"] as? [String: Any], let it = sc["inputTranscription"] as? [String: Any],
           let t = it["text"] as? String, !t.isEmpty {
            onHeard?(t)
        }
        if let u = m["sessionResumptionUpdate"] as? [String: Any], let h = u["newHandle"] as? String, (u["resumable"] as? Bool) ?? true {
            lock.lock(); resumeHandle = h; lock.unlock()
        }
        if m["goAway"] != nil { finish("goAway") }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish("\(closeCode.rawValue) \(reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")")
    }

    private func finish(_ why: String) {
        lock.lock()
        let r = ready
        ready = nil
        let quiet = closed
        closed = true
        lock.unlock()
        if let r { r.resume(throwing: PilotError.message("Gemini Live: \(why)")); return }
        if !quiet { onClosed?(why) }
    }
}
