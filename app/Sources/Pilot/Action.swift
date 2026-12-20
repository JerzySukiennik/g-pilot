// G-Pilot: action vocabulary, the JSON schema the model must follow, prompts and parsing.
import Foundation

enum PilotError: Error {
    case aborted
    case message(String)
    /// The model pointed somewhere, but the check on that spot says the target is not there.
    case notFound(String)

    var text: String {
        switch self {
        case .aborted: return "Zatrzymane."
        case .message(let m): return m
        case .notFound(let t): return "Nie widzę na ekranie: „\(t)”. Powiedz inaczej albo pokaż, gdzie to jest."
        }
    }
}

enum Action {
    case click(element: String, x: Int, y: Int)
    case doubleClick(element: String, x: Int, y: Int)
    case rightClick(element: String, x: Int, y: Int)
    case write(text: String, enter: Bool)
    case key(combo: String)
    case scroll(direction: String, amount: Int, x: Int, y: Int)
    case drag(element: String, x: Int, y: Int, toX: Int, toY: Int)
    case wait
    case answer(text: String)

    var mode: String {
        switch self {
        case .click: return "CLICK"
        case .doubleClick: return "2× CLICK"
        case .rightClick: return "R-CLICK"
        case .write: return "TYPE"
        case .key: return "KEY"
        case .scroll: return "SCROLL"
        case .drag: return "DRAG"
        case .wait: return "WAIT"
        case .answer: return "DONE"
        }
    }

    var target: String {
        switch self {
        case .click(let e, _, _), .doubleClick(let e, _, _), .rightClick(let e, _, _), .drag(let e, _, _, _, _): return e
        case .write(let t, let enter): return "„\(t)”" + (enter ? " ⏎" : "")
        case .key(let c): return c
        case .scroll(let d, let a, _, _): return "\(d) ×\(a)"
        case .wait: return ""
        case .answer(let t): return t
        }
    }

    var point: (Int, Int)? {
        switch self {
        case .click(_, let x, let y), .doubleClick(_, let x, let y), .rightClick(_, let x, let y), .scroll(_, _, let x, let y), .drag(_, let x, let y, _, _):
            return (x, y)
        default:
            return nil
        }
    }

    /// Actions from the decide step name their target but have no coordinates yet (-1 until grounded).
    var needsPoint: Bool { point.map { $0.0 < 0 } ?? false }

    func placed(_ x: Int, _ y: Int) -> Action {
        switch self {
        case .click(let e, _, _): return .click(element: e, x: x, y: y)
        case .doubleClick(let e, _, _): return .doubleClick(element: e, x: x, y: y)
        case .rightClick(let e, _, _): return .rightClick(element: e, x: x, y: y)
        case .scroll(let d, let a, _, _): return .scroll(direction: d, amount: a, x: x, y: y)
        case .drag(let e, _, _, let tx, let ty): return .drag(element: e, x: x, y: y, toX: tx, toY: ty)
        default: return self
        }
    }

    func dropped(at x: Int, _ y: Int) -> Action {
        if case .drag(let e, let ax, let ay, _, _) = self { return .drag(element: e, x: ax, y: ay, toX: x, toY: y) }
        return self
    }

    /// Text the grounding call looks for on the screen.
    var element: String {
        switch self {
        case .click(let e, _, _), .doubleClick(let e, _, _), .rightClick(let e, _, _), .drag(let e, _, _, _, _): return e
        case .scroll(let d, _, _, _): return "the scrollable area to scroll \(d)"
        default: return ""
        }
    }

    var summary: String {
        switch self {
        case .click(let e, let x, let y): return "click \"\(e)\" at (\(x), \(y))"
        case .doubleClick(let e, let x, let y): return "double_click \"\(e)\" at (\(x), \(y))"
        case .rightClick(let e, let x, let y): return "right_click \"\(e)\" at (\(x), \(y))"
        case .write(let t, let enter): return "write \"\(t)\"" + (enter ? " and press enter" : "")
        case .key(let c): return "key \(c)"
        case .scroll(let d, let a, let x, let y): return "scroll \(d) \(a) at (\(x), \(y))"
        case .drag(let e, let x, let y, let tx, let ty): return "drag \"\(e)\" from (\(x), \(y)) to (\(tx), \(ty))"
        case .wait: return "wait"
        case .answer(let t): return "answer \"\(t)\""
        }
    }
}

struct Step {
    let thought: String
    var action: Action
    /// Drop target of a drag, grounded separately.
    var toElement: String = ""
    /// Set when the target the model named could not be confirmed on the screen; the step does nothing.
    var missing: String = ""
}

/// Two calls per step, both to the same small model on the HP:
/// decide (what to do next, target named in words, no coordinates) and ground (where that target is on the screen).
/// Measured on the HP (tools/hp_speed): grounding alone hits 25/29 targets in 0.68 s, while asking the agent format for
/// coordinates hits 16/29 in 2.1 s. Simple one-target commands skip the decide call (FastPath).
enum Protocol {
    static let decideSchemaJSON = """
    {"type":"object","properties":{"thought":{"type":"string","maxLength":160},"tool_call":{"anyOf":[\
    {"type":"object","properties":{"tool_name":{"const":"click"},"element":{"type":"string","maxLength":90}},"required":["tool_name","element"]},\
    {"type":"object","properties":{"tool_name":{"const":"double_click"},"element":{"type":"string","maxLength":90}},"required":["tool_name","element"]},\
    {"type":"object","properties":{"tool_name":{"const":"right_click"},"element":{"type":"string","maxLength":90}},"required":["tool_name","element"]},\
    {"type":"object","properties":{"tool_name":{"const":"write"},"content":{"type":"string","maxLength":300},"press_enter":{"type":"boolean"}},"required":["tool_name","content","press_enter"]},\
    {"type":"object","properties":{"tool_name":{"const":"key"},"combo":{"type":"string","maxLength":24}},"required":["tool_name","combo"]},\
    {"type":"object","properties":{"tool_name":{"const":"scroll"},"direction":{"enum":["up","down","left","right"]},"amount":{"type":"integer","minimum":1,"maximum":10},"element":{"type":"string","maxLength":90}},"required":["tool_name","direction","amount","element"]},\
    {"type":"object","properties":{"tool_name":{"const":"drag"},"element":{"type":"string","maxLength":90},"to_element":{"type":"string","maxLength":90}},"required":["tool_name","element","to_element"]},\
    {"type":"object","properties":{"tool_name":{"const":"wait"}},"required":["tool_name"]},\
    {"type":"object","properties":{"tool_name":{"const":"answer"},"content":{"type":"string","maxLength":300}},"required":["tool_name","content"]}\
    ]}},"required":["thought","tool_call"]}
    """

    static let decideSystem = """
    You are G-Pilot, a computer-use agent that operates the user's Mac (macOS) in real time. \
    You see the current screen and the actions you already took. Choose exactly one next action that moves the task forward.
    Rules:
    - "thought" is one short sentence.
    - For click, double_click, right_click, scroll and drag, "element" names the target by its visible text or icon and its place on the screen, for example "the 'Help' menu in the menu bar". Another model finds it on the screen.
    - To open an app, press key "cmd+space", write its name and press enter.
    - "write" types into the focused field; click the field first if it is not focused.
    - If an action had no visible effect, try something different.
    - Use "answer" when the task is done or when you need the user. Answer in the user's language.
    <output_format>
    ```json
    \(decideSchemaJSON)
    ```
    </output_format>
    """

    static let pointSchemaJSON = """
    {"type":"object","properties":{"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000}},"required":["x","y"]}
    """

    /// Holo's own grounding prompt, the format it was trained on.
    static func groundPrompt(_ target: String) -> String {
        "Localize an element on the GUI image according to the provided target and output a click position.\n" +
        " * You must output a valid JSON following the format: \(pointSchemaJSON)\n Your target is:\n\(target)"
    }

    static func userText(task: String, history: [String]) -> String {
        let past = history.isEmpty ? "none" : history.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        return "Task: \(task)\nPrevious actions:\n\(past)\n<observation>\n"
    }

    static func parsePoint(_ text: String) -> (Int, Int)? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        func n(_ k: String) -> Int? { (obj[k] as? Int) ?? (obj[k] as? Double).map { Int($0) } }
        guard let x = n("x"), let y = n("y") else { return nil }
        return (max(0, min(1000, x)), max(0, min(1000, y)))
    }

    static func parse(_ text: String) -> Step? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let call = obj["tool_call"] as? [String: Any],
              let name = call["tool_name"] as? String else { return nil }
        let thought = obj["thought"] as? String ?? ""
        func i(_ k: String) -> Int {
            guard let v = (call[k] as? Int) ?? (call[k] as? Double).map({ Int($0) }) else { return -1 }
            return max(0, min(1000, v))
        }
        func s(_ k: String) -> String { (call[k] as? String) ?? "" }
        let action: Action
        switch name {
        case "click": action = .click(element: s("element"), x: i("x"), y: i("y"))
        case "double_click": action = .doubleClick(element: s("element"), x: i("x"), y: i("y"))
        case "right_click": action = .rightClick(element: s("element"), x: i("x"), y: i("y"))
        case "write": action = .write(text: s("content"), enter: (call["press_enter"] as? Bool) ?? false)
        case "key": action = .key(combo: s("combo"))
        case "scroll": action = .scroll(direction: s("direction"), amount: max(1, min(10, i("amount"))), x: i("x"), y: i("y"))
        case "drag": action = .drag(element: s("element"), x: i("x"), y: i("y"), toX: i("to_x"), toY: i("to_y"))
        case "wait": action = .wait
        case "answer": action = .answer(text: s("content"))
        default: return nil
        }
        return Step(thought: thought, action: action, toElement: s("to_element"))
    }
}

/// One-target commands ("kliknij Pomoc", "click the Help menu") go straight to grounding: one short call instead of two.
enum FastPath {
    enum Kind { case click, double, right }
    struct Hit {
        let kind: Kind
        let target: String
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).replacingOccurrences(of: "ł", with: "l")
    }

    private static let double = ["kliknij dwa razy", "kliknij dwukrotnie", "dwukrotnie kliknij", "double click", "double-click", "doubleclick"]
    private static let right = ["kliknij prawym", "prawym przyciskiem kliknij", "right click", "right-click", "rightclick"]
    private static let click = ["kliknij", "nacisnij", "wcisnij", "stuknij", "otworz menu", "rozwin menu", "pokaz menu",
                                "click", "press", "tap", "open the menu", "open menu"]
    /// A second instruction after the first one means the task has several steps.
    private static let more = try! NSRegularExpression(pattern:
        "\\b(i|a|oraz|potem|nastepnie|and|then)\\s+(kliknij|nacisnij|wcisnij|napisz|wpisz|otworz|zamknij|przewin|wyslij|wybierz|click|press|type|write|open|close|scroll|send|select)\\b|\\b(potem|nastepnie|then)\\b|[;\\n]")
    private static let keyName = try! NSRegularExpression(pattern:
        "^(enter|return|esc|escape|tab|spacj[aeę]|space|delete|backspace|cmd|command|ctrl|control|alt|option|shift|fn|f\\d+|strzalk|arrow)\\b|\\+")

    static func match(_ task: String) -> Hit? {
        let raw = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count <= 100 else { return nil }
        let f = fold(raw)
        let range = NSRange(f.startIndex..., in: f)
        guard more.firstMatch(in: f, range: range) == nil else { return nil }
        for (kind, verbs) in [(Kind.double, double), (.right, right), (.click, click)] {
            for v in verbs where f.hasPrefix(v + " ") {
                var rest = String(f.dropFirst(v.count + 1))
                for filler in ["przyciskiem myszy ", "przyciskiem ", "na ", "w ", "on ", "the "] where rest.hasPrefix(filler) {
                    rest = String(rest.dropFirst(filler.count))
                }
                guard rest.count >= 2, keyName.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) == nil else { return nil }
                return Hit(kind: kind, target: raw)
            }
        }
        return nil
    }
}
