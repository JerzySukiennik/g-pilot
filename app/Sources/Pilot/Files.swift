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
        // "README" without an extension matches README.md, README.txt and so on.
        let bare = !clean.contains(".")
        let query = bare ? "kMDItemFSName == '\(clean).*'c || kMDItemFSName == '\(clean)'c" : "kMDItemFSName == '\(clean)'c"
        let out: String = await withCheckedContinuation { c in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
                p.arguments = ["-onlyin", NSHomeDirectory(), query]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = FileHandle.nullDevice
                try? p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                c.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
        let words = hint.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 2 }
        let urls = out.split(separator: "\n").map(String.init)
            .filter { path in !skip.contains { path.contains($0) } }
            .map { URL(fileURLWithPath: $0) }
        func modified(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        // Hint first (a project name seen on the screen), then Jurek's project folders, then the most recent change.
        let projects = NSHomeDirectory() + "/Downloads/AI/"
        func score(_ u: URL) -> Int { fits(u, hint: words.joined(separator: " ")) }
        return urls.sorted { a, b in
            let ha = score(a), hb = score(b)
            if ha != hb { return ha > hb }
            let pa = a.path.hasPrefix(projects), pb = b.path.hasPrefix(projects)
            if pa != pb { return pa }
            return modified(a) > modified(b)
        }
    }

    /// How many hint words a path contains (0 = the hint does not fit at all).
    /// Whole words only: "25" must be a word of the path ("Motown 25"), not digits inside "20191008050251".
    static func fits(_ url: URL, hint: String) -> Int {
        let tokens = Set(url.path.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        return hint.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count >= 2 && tokens.contains($0) }.count
    }

    /// "ChatGPT/Motown 25" for a file right in a project folder of `~/Downloads/AI/<Claude|ChatGPT>/Projects/`
    /// (or one group level below, like `AIe/G-Pilot`); nil for files deeper inside a project.
    static func project(_ url: URL) -> String? {
        let root = NSHomeDirectory() + "/Downloads/AI/"
        guard url.path.hasPrefix(root) else { return nil }
        let parts = url.path.dropFirst(root.count).split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[1] == "Projects", parts.count <= 5 else { return nil }
        return ([parts[0]] + parts[2..<(parts.count - 1)]).joined(separator: "/")
    }

    /// Every project folder, "ChatGPT/Motown 25" → its URL (group folders like Claude/AIe are opened one level).
    static func projects() -> [(name: String, url: URL)] {
        let fm = FileManager.default
        var out: [(String, URL)] = []
        for side in ["Claude", "ChatGPT"] {
            let base = URL(fileURLWithPath: NSHomeDirectory() + "/Downloads/AI/\(side)/Projects")
            for d in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] where d.hasDirectoryPath {
                out.append(("\(side)/\(d.lastPathComponent)", d))
                if d.lastPathComponent == "AIe" {
                    for e in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] where e.hasDirectoryPath {
                        out.append(("\(side)/AIe/\(e.lastPathComponent)", e))
                    }
                }
            }
        }
        return out.sorted { $0.0 < $1.0 }
    }

    static func describe(_ urls: [URL], limit: Int = 3) -> String {
        let home = NSHomeDirectory()
        return urls.prefix(limit).map { $0.path.replacingOccurrences(of: home, with: "~") }.joined(separator: ", ")
    }
}
