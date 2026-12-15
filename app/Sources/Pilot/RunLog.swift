// G-Pilot: private log of every run (frame, model reply, action, timings) for debugging and later training data.
import Foundation

final class RunLog {
    let dir: URL
    private let lines: URL

    init(task: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("G-Pilot/runs/\(f.string(from: Date()))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lines = dir.appendingPathComponent("steps.jsonl")
        write(["task": task, "started": ISO8601DateFormatter().string(from: Date())])
    }

    func frame(_ n: Int, _ data: Data) {
        try? data.write(to: dir.appendingPathComponent(String(format: "step-%02d.jpg", n)))
    }

    func write(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        d.append(0x0A)
        if let h = try? FileHandle(forWritingTo: lines) {
            h.seekToEndOfFile()
            h.write(d)
            try? h.close()
        } else {
            try? d.write(to: lines)
        }
    }
}
