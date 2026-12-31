import Foundation

/// Spoken commands for free voice control. Parsing is local and deliberately
/// strict: speech that isn't a command must never touch the phone.
enum FreeCommand: Equatable, Sendable {
    enum Direction: String, Sendable { case up, down, left, right }
    case open(String)
    case tap(String, Int?)
    case type(String)
    case scroll(Direction)
    case swipe(Direction)
    case home, back, returnKey, backspace, volumeUp, volumeDown
    /// A larger request, addressed with "Sky", for the on-device model.
    case ask(String)
    case cancel, end

    static func parse(_ spoken: String) -> [FreeCommand] {
        let text = trim(spoken)
        guard let goal = addressed(text) else { return steps(text) }
        guard !goal.isEmpty else { return [] }
        let lower = goal.lowercased()
        let joined = lower.contains(" and ") || lower.contains(" then ")
        let direct = joined ? [] : steps(goal)
        return direct.isEmpty ? [.ask(goal)] : direct
    }

    /// Names to try for a spoken app, best first. Only common mishearings.
    static func appNames(_ spoken: String) -> [String] {
        let name = spoken.lowercased().replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
        let heardAs = ["tick tock": "tiktok", "tic tac": "tiktok", "tick tok": "tiktok", "tic toc": "tiktok",
                       "insta": "instagram", "snap": "snapchat", "fb": "facebook", "whats up": "whatsapp", "what sap": "whatsapp",
                       "chat gbt": "chatgpt", "text messages": "messages", "cod": "call of duty", "pub g": "pubg",
                       "apple music": "music", "google chrome": "chrome", "youtube app": "youtube"]
        var names = [String]()
        if let known = heardAs[name] { names.append(known) }
        names.append(name)
        // "Calculator app" is Calculator, but Cash App and WhatsApp keep theirs.
        if name.hasSuffix(" app") { names.append(trim(String(name.dropLast(4)))) }
        return names.filter { !$0.isEmpty }
    }

    /// Feedback for speech that was meant as a command but can't run.
    static func hint(_ spoken: String) -> String? {
        let words = trim(spoken).lowercased().split(separator: " ")
        guard let verb = words.first.map(String.init), words.count <= 8 else { return nil }
        switch verb {
        case "open", "launch": return "Say the app’s name, like “open YouTube”."
        case "tap", "click", "press", "select": return "Say the words you see, like “tap Settings”."
        case "type", "write": return "Say what to type, like “type hello”."
        case "sky", "skye", "skyphone": return "Say “Sky” and what you want in one sentence."
        default: return nil
        }
    }

    private static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?")))
    }

    // "Sky, …" or "Hey Sky, …". Recognition may write it as Skye or SkyPhone.
    private static func addressed(_ text: String) -> String? {
        var words = text.split(separator: " ").map(String.init)
        func first() -> String { words.first.map { trim($0).lowercased() } ?? "" }
        if words.count > 1, ["hey", "ok", "okay"].contains(first()) {
            let next = trim(words[1]).lowercased()
            guard ["sky", "skye", "skyphone"].contains(next) else { return nil }
            words.removeFirst()
        }
        guard ["sky", "skye", "skyphone"].contains(first()) else { return nil }
        words.removeFirst()
        if first() == "phone" { words.removeFirst() }
        return trim(words.joined(separator: " "))
    }

    private static func steps(_ text: String) -> [FreeCommand] {
        // Dictated text may contain "then". Never split it.
        let lower = text.lowercased()
        if lower.hasPrefix("type ") || lower.hasPrefix("write ") { return single(text).map { [$0] } ?? [] }
        let marked = text.replacingOccurrences(of: #",?\s+(and then|then)\s+"#, with: "\n",
                                               options: [.regularExpression, .caseInsensitive])
        let parts = marked.components(separatedBy: "\n")
        let commands = parts.compactMap(single)
        // Run a sequence only when every part was understood.
        return commands.count == parts.count ? commands : []
    }

    private static func single(_ spoken: String) -> FreeCommand? {
        var text = trim(spoken)
        let fillers = ["please ", "can you ", "could you ", "okay ", "ok ", "hey ", "um ", "uh ", "so ", "now ", "and ", "just ", "yeah ", "yes "]
        while let filler = fillers.first(where: { text.lowercased().hasPrefix($0) }) {
            text = trim(String(text.dropFirst(filler.count)))
        }
        func rest(_ prefixes: [String]) -> String? {
            let lower = text.lowercased()
            guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return nil }
            let value = trim(String(text.dropFirst(prefix.count)))
            return value.isEmpty ? nil : value
        }
        if let words = rest(["type in ", "type ", "write "]) { return .type(words) }
        if text.lowercased().hasSuffix(" please") { text = trim(String(text.dropLast(7))) }
        switch text.lowercased() {
        case "stop listening", "stop skyphone", "stop sky phone", "end session": return .end
        case "stop", "cancel", "never mind", "nevermind": return .cancel
        case "home", "go home", "home screen", "go to home screen", "go to the home screen": return .home
        case "back", "go back": return .back
        case "press enter", "press return", "hit enter", "hit return", "tap enter", "tap return": return .returnKey
        case "backspace": return .backspace
        case "volume up", "turn the volume up", "turn up the volume": return .volumeUp
        case "volume down", "turn the volume down", "turn down the volume": return .volumeDown
        case "scroll", "scroll down", "scroll down more", "scroll more", "keep scrolling": return .scroll(.down)
        case "scroll up", "scroll up more": return .scroll(.up)
        case "swipe left": return .swipe(.left)
        case "swipe right": return .swipe(.right)
        case "swipe up": return .swipe(.up)
        case "swipe down": return .swipe(.down)
        default: break
        }
        if var name = rest(["open up ", "open ", "launch "]) {
            if name.lowercased().hasPrefix("the ") { name = String(name.dropFirst(4)) }
            // "open YouTube open YouTube": people repeat themselves.
            if let again = name.range(of: " open ", options: [.caseInsensitive, .backwards]) {
                name = String(name[again.upperBound...])
            }
            name = trim(name)
            guard !["this", "that", "it", "this app", "that app", "app", "it later"].contains(name.lowercased()) else { return nil }
            return name.isEmpty || name.utf8.count > 80 ? nil : .open(name)
        }
        if var label = rest(["tap on ", "tap ", "click on ", "click ", "press on ", "press ", "select "]) {
            if label.lowercased().hasPrefix("the ") { label = String(label.dropFirst(4)) }
            var position: Int?
            for (index, word) in ["first ", "second ", "third ", "fourth "].enumerated()
            where label.lowercased().hasPrefix(word) {
                position = index + 1
                label = String(label.dropFirst(word.count))
                break
            }
            label = trim(label)
            return label.isEmpty || label.utf8.count > 120 ? nil : .tap(label, position)
        }
        return nil
    }
}

/// Text read from the current screen, with its center as fractions of the image.
struct ScreenLabel: Equatable, Sendable {
    let text: String
    let x: Double
    let y: Double
}

enum LabelMatch: Equatable {
    case one(ScreenLabel), several(Int), none

    static func find(_ target: String, position: Int? = nil, in labels: [ScreenLabel]) -> LabelMatch {
        let wanted = plain(target)
        guard !wanted.isEmpty else { return .none }
        let ordered = labels.sorted { abs($0.y - $1.y) > 0.01 ? $0.y < $1.y : $0.x < $1.x }
        let exact = ordered.filter { plain($0.text) == wanted }
        let phrase = ordered.filter { (" " + plain($0.text) + " ").contains(" " + wanted + " ") }
        let slack = wanted.count >= 8 ? 2 : (wanted.count >= 4 ? 1 : 0)
        let near = slack == 0 ? [] : ordered.filter { distance(plain($0.text), wanted, limit: slack) <= slack }
        guard let found = [exact, phrase, near].first(where: { !$0.isEmpty }) else { return .none }
        if let position { return found.indices.contains(position - 1) ? .one(found[position - 1]) : .several(found.count) }
        return found.count == 1 ? .one(found[0]) : .several(found.count)
    }

    static func plain(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
        let kept = String(folded.map { $0.isLetter || $0.isNumber ? $0 : " " })
        return kept.split(separator: " ").joined(separator: " ")
    }

    private static func distance(_ a: String, _ b: String, limit: Int) -> Int {
        let a = Array(a), b = Array(b)
        guard abs(a.count - b.count) <= limit else { return limit + 1 }
        var row = Array(0...b.count)
        for i in a.indices {
            var diagonal = row[0]
            row[0] = i + 1
            for j in b.indices {
                let next = min(row[j] + 1, row[j + 1] + 1, diagonal + (a[i] == b[j] ? 0 : 1))
                diagonal = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }

    /// The on-device model may never press these by itself. The owner can still
    /// say "tap Send", which is a direct command.
    static func needsOwner(_ label: String) -> Bool {
        let risky: Set<String> = ["send", "buy", "pay", "purchase", "order", "checkout", "subscribe", "delete", "remove",
            "erase", "reset", "post", "publish", "submit", "confirm", "transfer", "allow", "trust", "agree", "accept",
            "call", "facetime", "block", "report", "unfollow", "password", "passcode", "install", "get", "logout", "signout"]
        let words = plain(label).split(separator: " ").map(String.init)
        return words.contains(where: risky.contains) || plain(label).contains("sign out") ||
            plain(label).contains("log out") || plain(label).contains("turn off")
    }
}
