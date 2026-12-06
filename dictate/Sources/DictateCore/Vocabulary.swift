import Foundation
import SQLite3

/// Words the speech model should expect: your own list + names from Mini's memory, plus optional exact replacements
/// (`wrong -> right`) and voice snippets (`snippet: trigger -> text`).
public enum Vocabulary {
    public struct Replacement: Equatable, Sendable {
        public let wrong: String
        public let right: String
        public init(wrong: String, right: String) { self.wrong = wrong; self.right = right }
    }

    public struct Snippet: Equatable, Sendable {
        public let trigger: String
        public let body: String
        public init(trigger: String, body: String) { self.trigger = trigger; self.body = body }
    }

    public struct RulesSet: Sendable {
        public let words: [String]
        public let replacements: [Replacement]
        public let snippets: [Snippet]
    }
    public static let home = FileManager.default.homeDirectoryForCurrentUser
    public static let folder: URL = {
        let f = home.appendingPathComponent("Library/Application Support/MiniDictate")
        let legacy = home.appendingPathComponent("Library/Application Support/MiniFlow")  // old name: move existing settings over once
        if !FileManager.default.fileExists(atPath: f.path) { try? FileManager.default.moveItem(at: legacy, to: f) }
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }()
    public static let userFile = folder.appendingPathComponent("vocabulary.txt")
    /// Where Mini (the assistant) keeps its memory — set by install.sh (`defaults write local.mini.dictate
    /// miniDataPath …`). Optional: Mini Dictate works without Mini.
    static var miniMemory: URL {
        let path = UserDefaults.standard.string(forKey: "miniDataPath")
            ?? home.appendingPathComponent("Documents/Mini/assistant/data").path
        return URL(fileURLWithPath: path).appendingPathComponent("memory.db")
    }

    public static let header = """
    # Mini Dictate — Names & words
    # One name or word per line: your own name, people you message, places, products, words it gets wrong.
    # Example:  Harsha   Rahul   Bengaluru   Kubernetes
    # Exact replacements:  wisfer flow -> Wispr Flow   (or →)
    # Voice snippets:      snippet: my calendly -> https://cal.example/you
    # Lines starting with # are ignored.

    """

    public static func ensureUserFile() {
        guard let text = try? String(contentsOf: userFile, encoding: .utf8) else {
            try? (header + "Mini\n").write(to: userFile, atomically: true, encoding: .utf8)
            return
        }
        let upgraded = upgradedHeader(text)
        if upgraded != text { try? upgraded.write(to: userFile, atomically: true, encoding: .utf8) }
    }

    /// Replaces the old two-line header (from earlier versions) with the current one; every other line is kept.
    public static func upgradedHeader(_ text: String) -> String {
        guard text.hasPrefix("# Mini Flow vocabulary") || text.hasPrefix("# Mini Dictate vocabulary") else { return text }
        var lines = text.components(separatedBy: "\n")
        lines.removeFirst(min(2, lines.count))
        return header + lines.joined(separator: "\n")
    }

    /// Parse user lines into speech-hint words, exact `wrong -> right` replacements, and `snippet: trigger -> body`.
    public static func parseUserLines(_ text: String) -> RulesSet {
        var words: [String] = []
        var replacements: [Replacement] = []
        var snippets: [Snippet] = []
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let arrows = [line.range(of: "->"), line.range(of: "→")].compactMap { $0 }
            if let arrow = arrows.min(by: { $0.lowerBound < $1.lowerBound }) {
                let left = String(line[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
                let right = String(line[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard !left.isEmpty, !right.isEmpty else { continue }
                if left.lowercased().hasPrefix("snippet:") {
                    let trigger = String(left.dropFirst("snippet:".count)).trimmingCharacters(in: .whitespaces)
                    if !trigger.isEmpty { snippets.append(Snippet(trigger: trigger, body: right)) }
                } else {
                    replacements.append(Replacement(wrong: left, right: right))
                }
            } else {
                words.append(line)
            }
        }
        return RulesSet(words: words, replacements: replacements, snippets: snippets)
    }

    public static func loadRules() -> RulesSet {
        let userText = (try? String(contentsOf: userFile, encoding: .utf8)) ?? ""
        let parsed = parseUserLines(userText)
        let combined = parsed.words + namesFromMiniMemory()
        var seen = Set<String>()
        let words = combined.filter { seen.insert($0.lowercased()).inserted }.prefix(100).map { $0 }
        let sortedReps = parsed.replacements.sorted { $0.wrong.count > $1.wrong.count }
        return RulesSet(words: words, replacements: sortedReps, snippets: parsed.snippets)
    }

    /// Reads only `vocabulary.txt` (words, replacement targets, snippets) without consulting assistant/data/memory.db.
    public static func loadUserRules(from url: URL = userFile) -> RulesSet {
        let userText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let parsed = parseUserLines(userText)
        var seen = Set<String>()
        let words = parsed.words.filter { seen.insert($0.lowercased()).inserted }
        let sortedReps = parsed.replacements.sorted { $0.wrong.count > $1.wrong.count }
        return RulesSet(words: words, replacements: sortedReps, snippets: parsed.snippets)
    }

    /// Words + replacement targets from `vocabulary.txt` ONLY for custom language model compilation (never reads memory.db).
    public static func customLMVocabulary(from url: URL = userFile) -> [String] {
        let rules = loadUserRules(from: url)
        var seen = Set<String>()
        var out: [String] = []
        for raw in rules.words + rules.replacements.map(\.right) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    public static func load() -> [String] { loadRules().words }

    /// Filter out calendar words and single ordinary lowercase English words so LLM spelling hints never hijack greetings.
    public static func spellingHints(from words: [String]) -> [String] {
        words.filter { w in
            let low = w.lowercased()
            guard w.count >= 3, !calendarWords.contains(low) else { return false }
            return w.contains(" ") || !NameFixer.englishWords.contains(low)
        }
    }

    static let calendarWords: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]

    /// True for words that look like a person's or product's name, not a weekday, month or ordinary word that was
    /// capitalised at the start of a sentence ("Likes", "Works").
    public static func isLikelyName(_ w: String) -> Bool {
        let l = w.lowercased()
        if calendarWords.contains(l) || NameFixer.englishWords.contains(l) { return false }
        if l.hasSuffix("ies"), l.count > 4, NameFixer.englishWords.contains(String(l.dropLast(3)) + "y") { return false }
        for suffix in ["ing", "ed", "es", "s"] where l.hasSuffix(suffix) && l.count > suffix.count + 2 {
            let stem = String(l.dropLast(suffix.count))
            if NameFixer.englishWords.contains(stem) || NameFixer.englishWords.contains(stem + "e") { return false }
        }
        return true
    }

    /// Capitalised words from Mini's memories ("User name: Alex" -> "Alex"). Read-only.
    static func namesFromMiniMemory() -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(miniMemory.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT fact FROM memories", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let skip: Set<String> = ["User", "The", "I", "My", "Name", "Mini", "Python", "JavaScript"]
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            let fact = String(cString: c)
            for w in fact.split(whereSeparator: { !$0.isLetter && $0 != "-" }) where w.first?.isUppercase == true && w.count > 2 {
                let s = String(w)
                if !skip.contains(s) && isLikelyName(s) { out.append(s) }
            }
        }
        return out
    }
}
