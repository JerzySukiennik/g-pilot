// G-Pilot: action vocabulary, the JSON schema the model must follow, prompts and parsing.
import Foundation

enum PilotError: Error {
    case aborted
    case message(String)

    var text: String {
        switch self {
        case .aborted: return "Zatrzymane."
        case .message(let m): return m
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
    let action: Action
}

enum Protocol {
    static let schemaJSON = """
    {"type":"object","properties":{"thought":{"type":"string","maxLength":240},"tool_call":{"anyOf":[\
    {"type":"object","properties":{"tool_name":{"const":"click"},"element":{"type":"string","maxLength":80},"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000}},"required":["tool_name","element","x","y"]},\
    {"type":"object","properties":{"tool_name":{"const":"double_click"},"element":{"type":"string","maxLength":80},"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000}},"required":["tool_name","element","x","y"]},\
    {"type":"object","properties":{"tool_name":{"const":"right_click"},"element":{"type":"string","maxLength":80},"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000}},"required":["tool_name","element","x","y"]},\
    {"type":"object","properties":{"tool_name":{"const":"write"},"content":{"type":"string","maxLength":300},"press_enter":{"type":"boolean"}},"required":["tool_name","content","press_enter"]},\
    {"type":"object","properties":{"tool_name":{"const":"key"},"combo":{"type":"string","maxLength":24}},"required":["tool_name","combo"]},\
    {"type":"object","properties":{"tool_name":{"const":"scroll"},"direction":{"enum":["up","down","left","right"]},"amount":{"type":"integer","minimum":1,"maximum":10},"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000}},"required":["tool_name","direction","amount","x","y"]},\
    {"type":"object","properties":{"tool_name":{"const":"drag"},"element":{"type":"string","maxLength":80},"x":{"type":"integer","minimum":0,"maximum":1000},"y":{"type":"integer","minimum":0,"maximum":1000},"to_x":{"type":"integer","minimum":0,"maximum":1000},"to_y":{"type":"integer","minimum":0,"maximum":1000}},"required":["tool_name","element","x","y","to_x","to_y"]},\
    {"type":"object","properties":{"tool_name":{"const":"wait"}},"required":["tool_name"]},\
    {"type":"object","properties":{"tool_name":{"const":"answer"},"content":{"type":"string","maxLength":300}},"required":["tool_name","content"]}\
    ]}},"required":["thought","tool_call"]}
    """


    static let system = """
    You are G-Pilot, a computer-use agent that operates the user's Mac (macOS) in real time. \
    Each turn you see the current screen inside <observation> and the actions you already took. \
    Choose exactly one next action that moves the task forward.
    Rules:
    - Coordinates are integers in [0, 1000] relative to the screenshot: x from the left edge, y from the top edge.
    - "thought" is one short sentence of at most 20 words.
    - To open an app, press key "cmd+space", write its name and press enter.
    - "write" types into the focused field; click the field first if it is not focused.
    - If an action had no visible effect, try something different.
    - Use "answer" when the task is done or when you need the user. Answer in the user's language.
    <output_format>
    ```json
    \(schemaJSON)
    ```
    </output_format>
    """

    static func userText(task: String, history: [String]) -> String {
        let past = history.isEmpty ? "none" : history.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        return "Task: \(task)\nPrevious actions:\n\(past)\n<observation>\n"
    }

    static func parse(_ text: String) -> Step? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let call = obj["tool_call"] as? [String: Any],
              let name = call["tool_name"] as? String else { return nil }
        let thought = obj["thought"] as? String ?? ""
        func i(_ k: String) -> Int { max(0, min(1000, (call[k] as? Int) ?? (call[k] as? Double).map { Int($0) } ?? 0)) }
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
        return Step(thought: thought, action: action)
    }
}
