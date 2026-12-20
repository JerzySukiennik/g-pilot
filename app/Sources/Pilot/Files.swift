// G-Pilot: finding files by name for "pokaż ten plik w Finderze" / "otwórz ten plik" without clicking through any UI.
// Spotlight finds every file with that exact name in the home folder; the hint (a project or folder name the agent read
// on the screen) and the most recent change decide which one is meant.
import AppKit

enum Files {
    private static let skip = ["/Library/", "/node_modules/", "/.git/", "/.build/", "/Niepotrzebne/", "/.Trash/", "/DerivedData/"]

    /// Spotlight hides results from Downloads, Documents and Desktop from apps without access to those folders, and
    /// Jurek's projects live in Downloads. Listing each folder once makes macOS ask for access (one prompt per folder).
    /// The first listing blocks until the user answers macOS's prompt, so it runs off the main thread: the panel and
    /// the board keep working while the question is on the screen.
    nonisolated(unsafe) private static var asked = false

    static func askForFolders() async {
        guard !asked else { return }
        asked = true
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                for f in ["Downloads", "Documents", "Desktop"] {
                    _ = try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/" + f)
                }
                c.resume()
            }
        }
    }

    static func find(_ name: String, hint: String = "") async -> [URL] {
        await askForFolders()
        let clean = (name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.contains("'") else { return [] }
        let out: String = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
                p.arguments = ["-onlyin", NSHomeDirectory(), "kMDItemFSName == '\(clean)'c"]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = FileHandle.nullDevice
                try? p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                c.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
        let h = hint.lowercased().trimmingCharacters(in: .whitespaces)
        let urls = out.split(separator: "\n").map(String.init)
            .filter { path in !skip.contains { path.contains($0) } }
            .map { URL(fileURLWithPath: $0) }
        func modified(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        // Hint first (a project name seen on the screen), then Jurek's project folders, then the most recent change.
        let projects = NSHomeDirectory() + "/Downloads/AI/"
        return urls.sorted { a, b in
            let ha = !h.isEmpty && a.path.lowercased().contains(h), hb = !h.isEmpty && b.path.lowercased().contains(h)
            if ha != hb { return ha }
            let pa = a.path.hasPrefix(projects), pb = b.path.hasPrefix(projects)
            if pa != pb { return pa }
            return modified(a) > modified(b)
        }
    }

    static func describe(_ urls: [URL]) -> String {
        let home = NSHomeDirectory()
        return urls.prefix(3).map { $0.path.replacingOccurrences(of: home, with: "~") }.joined(separator: ", ")
    }
}
