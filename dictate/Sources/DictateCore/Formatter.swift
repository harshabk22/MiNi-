import Foundation

/// What kind of app the text is going into. Decides how much formatting is allowed.
public enum Tone: String, Sendable {
    case formal      // Mail, Outlook: full sentences, greeting on its own line
    case casual      // Messages, WhatsApp, Slack: light touch
    case code        // Terminal, editors: no lists, no capitalisation changes, fillers only
    case neutral

    public static func forApp(bundleID: String?) -> Tone {
        let id = (bundleID ?? "").lowercased()
        if ["com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail", "com.superhuman"].contains(where: id.hasPrefix) { return .formal }
        if ["com.apple.mobilesms", "net.whatsapp", "com.tinyspeck.slackmacgap", "com.hnc.discord", "ru.keepcoder.telegram",
            "com.facebook.archon", "desktop.whatsapp"].contains(where: id.hasPrefix) { return .casual }
        if ["com.apple.terminal", "com.googlecode.iterm2", "com.microsoft.vscode", "com.apple.dt.xcode", "com.todesktop",
            "dev.warp", "com.jetbrains", "dev.zed", "com.sublimetext", "co.posit", "com.mitchellh.ghostty"].contains(where: id.hasPrefix) { return .code }
        return .neutral
    }

    private static let cliPrefixes = Set(["git", "cd", "ls", "npm", "pnpm", "yarn", "pip", "pip3", "python",
                                          "python3", "swift", "swiftc", "cargo", "go", "docker", "kubectl",
                                          "curl", "grep", "rg", "rm", "mv", "cp", "mkdir", "chmod", "cat", "ssh"])
    private static let cliFlagRegex = try! NSRegularExpression(pattern: "(?:^|\\s)--?[A-Za-z][A-Za-z0-9-]*\\b")

    /// Promotes `.code` app tone (Terminal / IDE) to `.neutral` when the utterance is clearly natural prose
    /// (such as dictating an AI prompt) rather than a short shell command or code snippet.
    public static func effective(for raw: String, appTone: Tone) -> Tone {
        guard appTone == .code else { return appTone }
        let cleaned = Rules.removeFillers(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let words = cleaned.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard words.count >= 8 else { return .code }
        let lower = cleaned.lowercased()
        if let first = words.first?.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters),
           cliPrefixes.contains(first) {
            return .code
        }
        if lower.contains(" dash ") || cliFlagRegex.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) != nil {
            return .code
        }
        for sym in ["{", "}", "[", "]", ";", "=>", "::", "//", "~/", "./"] where lower.contains(sym) {
            return .code
        }
        return .neutral
    }
}

/// How aggressively the language model should clean up spoken text.
public enum FormatStyle: String, Sendable {
    case literal   // light touch: keep speaker's exact wording and order
    case polish    // clear, natural, grammatical rewrite preserving facts, numbers, names, and negations
}

public struct FormatResult: Sendable {
    public let text: String
    public let path: String          // how it was produced, for the history menu and tests
}

/// Deterministic formatting rules: fast (<1 ms), predictable, and they never drop or invent words.
public enum Rules {
    private struct RegexKey: Hashable {
        let pattern: String
        let optionsRaw: UInt
    }
    private static let regexLock = NSLock()
    private static var regexCache: [RegexKey: NSRegularExpression] = [:]

    static func re(_ p: String, options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression {
        let key = RegexKey(pattern: p, optionsRaw: options.rawValue)
        return regexLock.withLock {
            if let cached = regexCache[key] { return cached }
            let compiled = try! NSRegularExpression(pattern: p, options: options)
            regexCache[key] = compiled
            return compiled
        }
    }
    static func sub(_ s: String, _ p: String, _ t: String) -> String {
        re(p).stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: t)
    }
    static func has(_ s: String, _ p: String) -> Bool { re(p).firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    static let ordinal = "(?:1st|first|2nd|second|3rd|third|4th|fourth|5th|fifth|6th|sixth|finally|lastly)(?!\\s+(?:of all|thought|time|place|thing|class|half|hand|name|floor|day|week|year|world|aid))"

    /// um, uh, erm… (Apple's speech model already drops most of these; this catches the rest)
    public static func removeFillers(_ s: String) -> String {
        // Consume preceding comma when fillers sit before terminal punctuation or end-of-text ("Yeah, um." -> "Yeah.").
        var t = sub(s, "\\s*,\\s*(?:\\b(?:um+|uh+|uhm+|erm+|hmm+)\\b[,\\s]*)+(?=[.?!]|$)", "")
        t = sub(t, "\\b(um+|uh+|uhm+|erm+|hmm+)\\b,?\\s*", "")
        // "the the" -> "the", but real repetition ("had had", "that that") is kept
        t = sub(t, "\\b(?!(?:had|that|very|really|so|no|yes|bye|ha|ok)\\b)(\\w+)(\\s+\\1\\b)+", "$1")
        return tidy(t)
    }

    /// Words before a command word that mean it is just a word ("a silver bullet", "the comma").
    static let notCommand = "(?<!\\b(?:a|an|the|this|that|silver|magic|rubber|single|one|no|my|your|trial|grace|waiting|time)\\s)"

    /// "new line", "new paragraph", "bullet point" said out loud become real layout.
    public static func spokenCommands(_ s: String) -> String {
        var t = sub(s, ",?\\s*\\bnew paragraph\\b[,.]?\\s*", "\n\n")
        t = sub(t, ",?\\s*\\b(new line|next line)\\b[,.]?\\s*", "\n")
        t = sub(t, ",?\\s*\(notCommand)\\b(bullet point|bullet(?!s))\\b[,.:]?\\s*", "\n• ")
        // "period" is only punctuation at the end, before a line break or before a new capitalised sentence
        t = sub(t, "\\s*\(notCommand)\\b(full stop|period)\\b[.]?(?=\\s*$|\\s*\\n|\\s+(?-i:[A-Z]))", ".")
        t = sub(t, "\\s+\(notCommand)\\bcomma\\b(?!-)", ",")
        t = sub(t, "\\s+\(notCommand)\\bquestion mark\\b", "?")
        t = sub(t, "\\s+\(notCommand)\\bexclamation (mark|point)\\b", "!")
        return t
    }

    /// "10, no, actually 11" -> "11". Only the ONE word/number right before the cue is replaced, so nothing big is lost.
    /// Only unambiguous cues: "I mean", "sorry" and "no wait" are often ordinary speech, so the AI handles those.
    public static func selfCorrections(_ s: String) -> String {
        var t = sub(s, "\\b\\d[\\d:.]*\\s*,?\\s*(?:no,?\\s*actually|or actually|no,?\\s*wait),?\\s+(?=\\d)", "")   // "10, no actually 11"
        t = sub(t, "\\b[\\w:]+\\s*,?\\s*(?:or actually|scratch that),?\\s+", "")                           // "today or actually tomorrow"
        return tidy(t)
    }

    /// Unambiguous grammar slips that never need the AI: "should of" -> "should have", "alot" -> "a lot".
    public static func grammar(_ s: String) -> String {
        var t = sub(s, "\\b(should|could|would|must|might)\\s+of\\b(?!\\s+course)", "$1 have")
        t = sub(t, "\\b(a)lot\\b", "$1 lot")
        return t
    }

    /// Common grammar slips only the AI can fix (they depend on the sentence): he don't, they was, your welcome…
    public static func hasGrammarSlip(_ s: String) -> Bool {
        has(s, "\\b(he|she|it) don't\\b|\\b(they|we|you) was\\b|\\bthere (going|gonna|coming)\\b"
            + "|\\btheir (is|are|was|going)\\b|\\byour (welcome|going|gonna|right)\\b"
            + "|\\bits (a|an|the|going|been|not|so|very|time)\\b|\\ba (?!one|once|eu|uni|use|usu|uti|ura|uri|uro|ubi)(?:a|e|i|o|u)[a-z]+")
    }

    /// Capital letter at the start of each sentence, line and list item.
    public static func capitalizeSentences(_ s: String) -> String {
        let r = re("(^|(?<!\\be\\.g|\\bi\\.e|\\bvs|\\betc)[.?!]\\s+|\\n(?:• |\\d+\\. )?)([a-z])", options: [])
        var out = s
        for m in r.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            let range = Range(m.range(at: 2), in: out)!
            out.replaceSubrange(range, with: out[range].uppercased())
        }
        return out
    }

    /// "…we need 3 things 1st book the room 2nd send the slides and a 3rd order lunch, and the meeting is at 11"
    /// -> intro line, numbered items, and the trailing sentence kept as its own paragraph.
    public static func ordinalList(_ s: String) -> String? {
        let parts = re("[,.]?\\s*(?:\\band\\s+(?:a\\s+|the\\s+)?)?\\b\(ordinal)\\b[,:]?\\s*")
        let ns = s as NSString
        let matches = parts.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard matches.count >= 2 else { return nil }
        var pieces: [String] = []
        var last = 0
        for m in matches { pieces.append(ns.substring(with: NSRange(location: last, length: m.range.location - last))); last = m.range.location + m.range.length }
        pieces.append(ns.substring(from: last))
        var intro = pieces[0].trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        var items = pieces.dropFirst().map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ,.")) }
        guard items.allSatisfy({ !$0.isEmpty }) else { return nil }
        var tail = ""
        if let lastItem = items.last {
            if let m = re("\\s*[.?!]\\s*\\band\\b.*$").firstMatch(in: lastItem, range: NSRange(lastItem.startIndex..., in: lastItem)),
               let r = Range(m.range, in: lastItem) {
                tail = String(lastItem[r]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.?!"))
                if tail.lowercased().hasPrefix("and ") { tail = String(tail.dropFirst(4)) }
                items[items.count - 1] = String(lastItem[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            } else if let m = re("\\s*,?\\s*\\band\\s+(?=(?:we|i|it)\\s+[\\w']+|(?:then\\s+)?please\\b|the\\s+\\w+(?:\\s+\\w+){0,3}\\s+(?:is|are|was|were|will|would|can|could|should|need|must|starts|ends)\\b).*$").firstMatch(in: lastItem, range: NSRange(lastItem.startIndex..., in: lastItem)),
                      let r = Range(m.range, in: lastItem) {
                tail = String(lastItem[r]).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
                if tail.lowercased().hasPrefix("and ") { tail = String(tail.dropFirst(4)) }
                items[items.count - 1] = String(lastItem[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            }
        }
        items = items.map { sub($0, "^(\\w+), ", "$1 ").trimmingCharacters(in: CharacterSet(charactersIn: " ,")) }
        var greeting = ""
        let nonAddressees: Set<String> = [
            "so", "and", "but", "then", "well", "um", "we", "i", "you", "they", "for", "to", "can", "let",
            "let's", "we're", "we'll", "we've", "i'm", "i'll", "i've", "you're", "you'll", "they're",
            "if", "the", "a", "an", "that", "this", "there", "here"
        ]
        if let m = re("^(hey|hi|hello|dear)\\s*,?\\s*[\\w'-]+\\s*,?\\s*(so\\s*,?\\s*)?").firstMatch(in: intro, range: NSRange(intro.startIndex..., in: intro)),
           let g = Range(m.range, in: intro) {
            let words = intro[g].components(separatedBy: CharacterSet(charactersIn: " ,")).filter { !$0.isEmpty }
            if words.count >= 2 && !nonAddressees.contains(words[1].lowercased()) {
                greeting = "\(words[0].capitalized) \(words[1]),\n\n"
                intro = String(intro[g.upperBound...])
            }
        }
        intro = intro.trimmingCharacters(in: CharacterSet(charactersIn: " .:"))
        var out = greeting
        if !intro.isEmpty { out += capFirst(intro) + ":\n" }
        out += items.enumerated().map { "\($0.offset + 1). \(capFirst($0.element))" }.joined(separator: "\n")
        if !tail.isEmpty { out += "\n\n" + capFirst(tail.trimmingCharacters(in: CharacterSet(charactersIn: "."))) + "." }
        return out
    }

    static func capFirst(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    static func tidy(_ s: String) -> String {
        var t = sub(s, "[ \\t]{2,}", " ")
        t = sub(t, "\\bi\\b(?=['\\s,.?!]|$)", "I")                     // "i think" -> "I think"
        t = sub(t, " +([,.?!])", "$1")
        t = sub(t, ",([.?!])", "$1")
        t = sub(t, "^[\\s,]+", "")
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Signals that only a language model can format well: loose lists, run-on sentences, self-corrections the rules
    /// leave alone, spoken numbers, long text. Clean short sentences skip the AI (it costs ~1–3 s) in literal mode;
    /// polish mode runs on any 4+ word non-code utterance to fix grammar and phrasing.
    public static func needsAI(_ s: String, tone: Tone, style: FormatStyle = .literal) -> Bool {
        if tone == .code { return false }
        let words = s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        if style == .polish { return words >= 4 }
        if words >= 3 && hasGrammarSlip(s) { return true }
        if words < 8 { return false }
        let looseList = has(s, ",[^,]+,[^,]+,?\\s+and\\b") || has(s, "\\b(three|four|five|\\d+) (things|items|points|steps|tasks)\\b")
            || has(s, "\\b(list|bullet points)\\b")
        let runOn = s.components(separatedBy: CharacterSet(charactersIn: ".?!\n"))
            .contains { $0.split(separator: " ").count >= 20 }
        let correction = has(s, "\\b(i mean|no wait|sorry|scratch that|actually)\\b")
        let listCues = re("\\b(and also|also|then|next|another thing)\\b").numberOfMatches(in: s, range: NSRange(s.startIndex..., in: s)) >= 2
        let num = "(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million)"
        let spokenNumber = has(s, "\\b\(num)\\s+\(num)\\b")
        let unpunctuated = !has(s, "[.?!,]")
        // "my charger my passport some snacks": three noun phrases in a row without commas
        let det = "(?:my|your|our|the|some|a|an|his|her|their)"
        let bareList = has(s, "\\b\(det)\\s+\\w+\\s+\(det)\\s+\\w+\\s+(?:and\\s+)?\(det)\\s+\\w+")
        return looseList || runOn || correction || listCues || spokenNumber || unpunctuated || bareList || words > 45
    }

    /// Apply exact phrase replacements (`wrong -> right`) case-insensitively on word boundaries, returning only matched targets.
    public static func applyReplacementsWithProtected(_ s: String, replacements: [Vocabulary.Replacement]) -> (text: String, protectedTargets: Set<String>) {
        guard !replacements.isEmpty else { return (s, []) }
        var t = s
        var protectedTargets = Set<String>()
        for r in replacements {
            let escaped = NSRegularExpression.escapedPattern(for: r.wrong)
            let rx = re("(?<!\\w)\(escaped)(?!\\w)")   // like \b, but also works when the phrase starts/ends with a symbol
            let range = NSRange(t.startIndex..., in: t)
            guard rx.firstMatch(in: t, range: range) != nil else { continue }
            let safeTarget = NSRegularExpression.escapedTemplate(for: r.right)
            t = rx.stringByReplacingMatches(in: t, range: range, withTemplate: safeTarget)
            protectedTargets.formUnion(Eval.words(r.right))
        }
        return (t, protectedTargets)
    }

    /// Apply exact phrase replacements (`wrong -> right`) case-insensitively on word boundaries.
    public static func applyReplacements(_ s: String, replacements: [Vocabulary.Replacement]) -> String {
        applyReplacementsWithProtected(s, replacements: replacements).text
    }

    /// Expand a voice snippet only when the entire utterance matches its trigger phrase.
    public static func matchSnippet(_ s: String, snippets: [Vocabulary.Snippet]) -> String? {
        guard !snippets.isEmpty else { return nil }
        let normalized = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".?!,")))
        for sn in snippets where sn.trigger.caseInsensitiveCompare(normalized) == .orderedSame {
            return sn.body
        }
        return nil
    }

    /// Deterministic <2 ms punctuation/sentence framing for unpunctuated >16/>22-word runs when AI fails or skips.
    public static func fallbackFrame(_ s: String, tone: Tone) -> String {
        guard tone != .code else { return s }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return s }

        let clauseBreaks: Set<String> = ["and", "but", "so", "because", "which", "while", "although", "though"]
        let strongStarters: Set<String> = ["after", "however", "meanwhile", "otherwise", "therefore", "additionally", "finally"]
        let andClauseNext: Set<String> = ["then", "also", "after", "we", "i", "it", "they", "you", "let's", "please"]

        func frameRun(_ run: String) -> String {
            let words = run.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            let hasTerminalPunct = run.last.map { ".?!:".contains($0) } ?? false
            let hasComma = run.contains(",")
            if words.count <= 16 || (hasTerminalPunct && words.count <= 22 && hasComma) {
                return run
            }
            var out: [String] = []
            var clauseWords = 0
            var sentWords = 0
            for (idx, w) in words.enumerated() {
                let low = w.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)
                let rem = words.count - idx
                let prevEndsPunct = out.last?.last.map { ",.;:?!".contains($0) } ?? false
                let nextLow = idx + 1 < words.count
                    ? words[idx + 1].lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)
                    : ""
                if !out.isEmpty && !prevEndsPunct && rem >= 5 {
                    let isAndBreak = low == "and" && (sentWords >= 14 && andClauseNext.contains(nextLow) || sentWords >= 22)
                    let isStrongBreak = sentWords >= 14 && (strongStarters.contains(low) || (sentWords >= 22 && ["but", "so", "then"].contains(low)))
                    if isAndBreak || isStrongBreak {
                        out[out.count - 1] += "."
                        out.append(capFirst(w))
                        sentWords = 1
                        clauseWords = 1
                        continue
                    }
                    if clauseWords >= 8 && clauseBreaks.contains(low) {
                        out[out.count - 1] += ","
                        out.append(w)
                        clauseWords = 1
                        sentWords += 1
                        continue
                    }
                }
                out.append(w)
                clauseWords += 1
                sentWords += 1
            }
            var joined = out.joined(separator: " ")
            if !hasTerminalPunct { joined += "." }
            return joined
        }

        let lines = trimmed.components(separatedBy: "\n").map { line -> String in
            let l = line.trimmingCharacters(in: .whitespaces)
            guard !l.isEmpty else { return "" }
            if has(l, "^(?:•|-|\\*|\\d+\\.)\\s+") { return l }
            // Split line around existing sentence boundaries and frame only >16/>22-word unpunctuated runs.
            let ns = l as NSString
            let segs = fallbackSegRegex.matches(in: l, range: NSRange(location: 0, length: ns.length))
                .map { ns.substring(with: $0.range).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return segs.map(frameRun).joined(separator: " ")
        }
        return tidy(capitalizeSentences(lines.joined(separator: "\n")))
    }

    private static let fallbackSegRegex = try! NSRegularExpression(pattern: "[^.?!]+[.?!]?")

    /// Deterministic <1 ms repair for spurious mid-clause periods caused by speaking pauses
    /// ("separating the. Nodes" -> "separating the nodes", "add on. In" -> "add on in" when confirmed by N-best
    /// alternatives/confidence) and trailing dangling conjunctions ("...accordingly and." -> "...accordingly.").
    public static func fixPauseBoundaries(_ s: String, alternatives: [String] = [],
                                          lowConfidence: [String] = [], vocabulary: [String] = []) -> String {
        guard !s.isEmpty else { return s }
        var out = s
        let lowSet = Set(lowConfidence.map {
            $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        }.filter { !$0.isEmpty })
        let altLines = alternatives.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let altJoined = altLines.joined(separator: "\n")
        let capVocabLow = Set(vocabulary.filter { $0.first?.isUppercase == true }.map { $0.lowercased() })

        // "a" only counts as an article when lowercase so labels like "Plan A. Next" are preserved.
        let impossibleSentenceEnd: Set<String> = ["the", "an", "my", "your", "our", "their", "its", "into", "without"]
        let pauseBridgeWords: Set<String> = [
            "can", "could", "will", "would", "should", "is", "are", "was", "were",
            "on", "in", "to", "of", "for", "with", "from", "that", "which"
        ]
        let rx = re("\\b([A-Za-z']+)\\.\\s+([A-Za-z][A-Za-z0-9'-]*)\\b", options: [])
        for m in rx.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            let prevRaw = (out as NSString).substring(with: m.range(at: 1))
            let prev = prevRaw.lowercased()
            let next = (out as NSString).substring(with: m.range(at: 2))
            let nextLow = next.lowercased()
            let shouldMergeDet = impossibleSentenceEnd.contains(prev) || prevRaw == "a"

            var shouldMergePause = false
            var restoreComma = false
            if !shouldMergeDet && pauseBridgeWords.contains(prev) && (lowSet.contains(prev) || lowSet.contains(nextLow)) && !altLines.isEmpty {
                let ep = NSRegularExpression.escapedPattern(for: prev)
                let en = NSRegularExpression.escapedPattern(for: nextLow)
                restoreComma = has(altJoined, "\\b\(ep),\\s*\(en)\\b")
                let hasPairSpace = has(altJoined, "\\b\(ep)\\s+\(en)\\b")
                let hasSegTrailComma = altLines.contains { has($0, "(?:^|\\b)\(ep),?$") }
                shouldMergePause = restoreComma || hasPairSpace || hasSegTrailComma
            }
            guard shouldMergeDet || shouldMergePause else { continue }

            let keepCap = (next == "I") || (next.uppercased() == next && next.count >= 2) || capVocabLow.contains(nextLow)
            let repNext = keepCap ? next : (next.prefix(1).lowercased() + next.dropFirst())
            let sep = restoreComma ? ", " : " "
            let startLoc = m.range(at: 1).location + m.range(at: 1).length
            let tailLen = m.range.location + m.range.length - startLoc
            if let r = Range(NSRange(location: startLoc, length: tailLen), in: out) {
                out.replaceSubrange(r, with: sep + repNext)
            }
        }

        if out.split(separator: " ").count >= 7, lowSet.contains("and") {
            out = sub(out, ",?\\s+and\\.$", ".")
        }
        return out
    }

    /// Everything that is certain and fast. Returns nil for the list part if no explicit ordinal list was spoken.
    public static func apply(_ raw: String, tone: Tone,
                             replacements: [Vocabulary.Replacement] = [],
                             snippets: [Vocabulary.Snippet] = [],
                             allowOrdinalList: Bool = true) -> String {
        var t = removeFillers(raw)
        if let expanded = matchSnippet(t, snippets: snippets) { return expanded }
        if tone == .code { return applyReplacements(t, replacements: replacements) }
        t = selfCorrections(t)
        t = grammar(t)
        t = spokenCommands(t)
        if allowOrdinalList, let list = ordinalList(t) { t = list }
        t = applyReplacements(t, replacements: replacements)
        return capitalizeSentences(t.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// The safety check that keeps the AI honest: its output must keep (almost) all of your words and add (almost) none.
public enum Faithfulness {
    static let stop: Set<String> = ["the", "a", "an", "and", "to", "of", "for", "we", "is", "at", "so", "on", "in", "me", "no",
        "actually", "um", "uh", "1st", "2nd", "3rd", "4th", "5th", "first", "second", "third", "fourth", "fifth", "need",
        "things", "i", "mean", "it", "be", "are", "or", "also", "hey", "hi", "hello", "please", "then", "that", "this", "with"]

    private static func stripListMarkers(_ s: String) -> String {
        Rules.re("(?m)^\\s*(?:\\d+\\.|[-•*])\\s+", options: [])
            .stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    /// Content words in order (numbers as digits, so "twenty five" and "25" count as the same word).
    static func words(_ s: String) -> [String] {
        Eval.words(stripListMarkers(s)).filter { $0.count > 1 && !stop.contains($0) || $0.first?.isNumber == true }
    }

    /// Longest common subsequence length: words kept in the same order.
    static func lcs(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1), cur = prev
        for i in 1...a.count {
            for j in 1...b.count { cur[j] = a[i - 1] == b[j - 1] ? prev[j - 1] + 1 : max(prev[j], cur[j - 1]) }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// (ok, fraction of your words kept in order, fraction of output words that are new or moved)
    /// The original as the speaker meant it: "Tuesday, I mean Wednesday" -> "Wednesday", fillers out. The AI is allowed
    /// to apply these, so they don't count as dropped words.
    static func intended(_ s: String) -> String {
        let pre = "(?:\\b(?:\\d{1,2}(?:[: ]\\d{2})?|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty|thirty|forty|fifty)(?:\\s+(?:oh\\s+(?:one|two|three|four|five|six|seven|eight|nine)|(?:ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen)|(?:twenty|thirty|forty|fifty)(?:\\s+(?:one|two|three|four|five|six|seven|eight|nine))?))?)\\s*(?:am\\b|pm\\b|a\\.m\\.(?![A-Za-z])|p\\.m\\.(?![A-Za-z])|o'clock\\b)|\\b[\\w:']+\\b)"
        let cue = "[,.]?\\s*(?:no,?\\s*actually|or actually|i mean|no,?\\s*wait|wait no|no,?\\s*sorry|scratch that)[,.]?\\s+"
        var t = Rules.sub(s, "\(pre)\\s*\(cue)", "")
        t = Rules.sub(t, "\\b(basically|you know|like,|um+|uh+)\\b[,]?\\s*", "")
        return t
    }

    public static func check(original: String, formatted: String) -> (ok: Bool, kept: Double, added: Double) {
        if formatted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (false, 0, 0) }
        let literal = score(original: original, formatted: formatted)
        if literal.ok && sameMeaning(original, formatted) { return literal }
        let meantText = intended(original)
        let meant = score(original: meantText, formatted: formatted)
        if meant.ok && sameMeaning(meantText, formatted) { return meant }
        return (false, literal.kept, literal.added)
    }

    static let negations: Set<String> = ["not", "no", "never", "nothing", "none", "nobody", "nowhere", "neither", "nor", "cannot"]

    static func negationCount(_ s: String) -> Int {
        Eval.words(s).filter { negations.contains($0) || $0.hasSuffix("n't") }.count
    }

    /// Names and other capitalised words that are not at the start of a sentence ("Rahul", "Friday").
    static func names(_ s: String) -> Set<String> {
        let r = Rules.re("(?<![.?!:]\\s)(?<![.?!:])(?<!^)(?<!\\n)(?<!\\n• )(?<!\\d\\.\\s)\\b([A-Z][a-zA-Z'-]+)", options: [.anchorsMatchLines])
        let ns = s as NSString
        return Set(r.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)).lowercased() }
            .filter { $0 != "i" && !$0.hasPrefix("i'") })
    }

    static func numbers(_ s: String) -> Set<String> {
        let stripped = Rules.re("(?m)^\\s*\\d+\\.\\s+", options: []).stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        return Set(Eval.canonicalNumbers(stripped))
    }

    static func wordCount(_ s: String) -> Int {
        Eval.words(stripListMarkers(s)).count
    }

    /// Hard rules no rewrite may break: same numbers, same names, same number of negations ("not", "don't"…).
    static func sameMeaning(_ original: String, _ formatted: String) -> Bool {
        guard numbers(original) == numbers(formatted) else { return false }
        // Nothing invented: at most 1 extra word (10% for long text) counting every word, even "we", "need", "to",
        // which the word check ignores. Covers "you're" -> "you are"; blocks "so bring" -> "we need to bring".
        let origCount = wordCount(original)
        let grown = wordCount(formatted) - origCount
        guard Double(grown) <= max(1, Double(origCount) * 0.10) else { return false }
        let out = Set(Eval.words(formatted))
        guard names(original).allSatisfy({ out.contains($0) }) else { return false }
        return negationCount(original) == negationCount(formatted)
    }

    static func score(original: String, formatted: String) -> (ok: Bool, kept: Double, added: Double) {
        let a = words(original), b = words(formatted)
        guard !a.isEmpty else { return (true, 1, 0) }
        let common = lcs(a, b)
        let kept = Double(common) / Double(a.count)
        let added = Double(b.count - common) / Double(max(b.count, 1))
        if kept >= 0.85 && added <= 0.15 { return (true, kept, added) }
        // Grammar fixes swap a word or two for a close form ("don't" -> "doesn't", "there" -> "they're"):
        // allowed only when every missing word was replaced by a similar-looking one, never just dropped.
        let missing = a.filter { !b.contains($0) }, extra = b.filter { !a.contains($0) }
        let swaps = a.count - common <= 2 && a.count - common == b.count - common && missing.count == extra.count
            && missing.allSatisfy { m in extra.contains { NameFixer.similarity(m, $0) >= 0.5 } }
            && extra.allSatisfy { e in missing.contains { NameFixer.similarity(e, $0) >= 0.5 } }
        return (swaps, kept, added)
    }
}

/// Semantic safety check for Clear Rewrite (polish) mode: allows natural rewording while blocking changed numbers,
/// dropped proper names, flipped negations, chatty LLM prefixes, or large length drift.
public enum FactGuard {
    static let chatPrefixes = [
        "here is", "here's the", "here's a", "sure,", "sure!", "certainly,",
        "output:", "i can't", "i cannot", "i'm sorry", "sorry, i can't",
        "app:", "before cursor:", "spelling hints", "speech guesses:",
        "uncertain asr words:", "uncertain words:", "<dictation>", "</dictation>",
        "rewrite the following", "here is the cleaned", "here is the rewritten", "cleaned text:"
    ]
    static let nonNameStarters: Set<String> = ["ok", "okay", "alright", "yeah", "yep", "nope", "um", "uh", "email", "emails", "wifi", "online", "apps", "app", "ui", "api"]

    private static func stripContractionSuffix(_ s: String) -> String {
        for suf in ["'s", "'ll", "'re", "'ve", "'d", "'m", "n't"] where s.hasSuffix(suf) && s.count > suf.count + 1 {
            return String(s.dropLast(suf.count))
        }
        return s
    }

    private static func leadingProperNames(_ s: String) -> Set<String> {
        let r = Rules.re("(?:^|[.?!:]\\s+|\\n(?:• |\\d+\\.\\s+)?)([A-Z][a-zA-Z'-]+)", options: [.anchorsMatchLines])
        let ns = s as NSString
        var out: Set<String> = []
        for m in r.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let w = ns.substring(with: m.range(at: 1))
            let low = stripContractionSuffix(w.lowercased())
            guard low.count >= 3, !nonNameStarters.contains(low), Vocabulary.isLikelyName(low) else { continue }
            out.insert(w.lowercased())
        }
        return out
    }

    public static func check(original: String, rewritten: String, vocabulary: [String] = []) -> (ok: Bool, reason: String) {
        let trimmed = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "empty") }
        let origTrimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowOut = trimmed.lowercased(), lowIn = origTrimmed.lowercased()
        if chatPrefixes.contains(where: { lowOut.hasPrefix($0) && !lowIn.hasPrefix($0) }) {
            return (false, "chat prefix")
        }
        let meant = Faithfulness.intended(original)
        guard Faithfulness.numbers(original) == Faithfulness.numbers(rewritten)
           || Faithfulness.numbers(meant) == Faithfulness.numbers(rewritten) else {
            return (false, "number changed")
        }
        guard Faithfulness.negationCount(original) == Faithfulness.negationCount(rewritten)
           || Faithfulness.negationCount(meant) == Faithfulness.negationCount(rewritten) else {
            return (false, "negation changed")
        }
        let outWords = Set(Eval.words(rewritten))
        let vocabLowerSet = Set(vocabulary.map { $0.lowercased() } + vocabulary.flatMap { Eval.words($0) })
        let vocabInOut = vocabulary.flatMap { Eval.words($0) }.filter { outWords.contains($0) }
        var requiredNames = Faithfulness.names(meant).filter { !NameFixer.englishWords.contains(stripContractionSuffix($0)) }
        requiredNames.formUnion(leadingProperNames(meant))
        for name in requiredNames {
            if outWords.contains(name) { continue }
            // Permit fixing a misheard name to an explicit vocabulary entry present in the rewrite.
            let fixedByVocab = vocabInOut.contains {
                NameFixer.similarity(name, $0) >= 0.5 || NameFixer.phoneticKey(name) == NameFixer.phoneticKey($0)
            }
            // Permit repairing long (>=5 char) non-dictionary ASR garble (e.g. "Subgeons") into a similar dictionary word ("subagents").
            let fixedByDictionary = !vocabLowerSet.contains(name)
                && name.count >= 5
                && !NameFixer.englishWords.contains(name)
                && outWords.contains { w in
                    (NameFixer.englishWords.contains(w)
                     || (w.hasSuffix("s") && NameFixer.englishWords.contains(String(w.dropLast()))))
                    && NameFixer.similarity(name, w) >= 0.55
                }
            if !fixedByVocab && !fixedByDictionary { return (false, "name dropped") }
        }
        let o = Faithfulness.wordCount(meant), r = Faithfulness.wordCount(rewritten)
        guard r >= max(1, Int(Double(o) * 0.5)) else { return (false, "too short") }
        guard r <= max(o + 2, Int((Double(o) * 1.6).rounded(.up))) else { return (false, "too long") }
        let drift = wordDrift(original: meant, rewritten: rewritten, vocabulary: vocabulary)
        // Your words, not the model's: at most 1 content word dropped or invented per ~12 (8%), counted together.
        let allowed = max(1, Int(Double(drift.originalCount) * 0.08))
        guard drift.dropped.count + drift.added.count <= allowed else {
            let detail = (drift.dropped.map { "-\($0)" } + drift.added.map { "+\($0)" }).prefix(4).joined(separator: " ")
            return (false, "words changed: \(detail)")
        }
        return (true, "ok")
    }

    /// Words a polish rewrite may freely drop: fillers and hedges that carry no meaning.
    static let droppableFillers: Set<String> = ["now", "so", "just", "very", "really", "like", "basically", "actually",
        "well", "okay", "ok", "right", "um", "uh", "you", "know", "kind", "sort", "down", "out", "up", "all"]
    /// Small grammar words a rewrite may add or remove when fixing sentences.
    static let grammarWords: Set<String> = ["am", "was", "were", "has", "have", "had", "will", "would", "can", "do", "does",
        "did", "been", "being", "which", "who", "there", "their", "these", "those", "its", "my", "your", "our", "his", "her",
        "them", "they", "he", "she", "us", "by", "from", "as", "if", "but", "into", "about", "any", "some", "what", "how"]

    /// "don't" -> "do not", so a contraction the model expands is not counted as a change.
    static func expandContractions(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "’", with: "'")
        for (a, b) in [("won't", "will not"), ("can't", "can not"), ("cannot", "can not"), ("n't", " not"), ("'re", " are"),
                       ("'ll", " will"), ("'ve", " have"), ("'m", " am"), ("'d", " would")] {
            t = t.replacingOccurrences(of: a, with: b, options: .caseInsensitive)
        }
        return t
    }

    /// Content words the rewrite lost or invented. A word replaced by a similar-sounding or similar-spelled one
    /// ("basis" -> "base", "Subgeons" -> "subagents", "Raol" -> "Rahul") is a repair, not a change of words.
    public static func wordDrift(original: String, rewritten: String, vocabulary: [String] = [])
        -> (dropped: [String], added: [String], originalCount: Int) {
        let a = Faithfulness.words(expandContractions(original))
        let b = Faithfulness.words(expandContractions(rewritten))
        var inB = [String: Int](), inA = [String: Int]()
        for w in b { inB[w, default: 0] += 1 }
        for w in a { inA[w, default: 0] += 1 }
        var missing: [String] = [], extra: [String] = []
        var bLeft = inB
        for w in a { if let n = bLeft[w], n > 0 { bLeft[w] = n - 1 } else { missing.append(w) } }
        var aLeft = inA
        for w in b { if let n = aLeft[w], n > 0 { aLeft[w] = n - 1 } else { extra.append(w) } }
        func similar(_ x: String, _ y: String) -> Bool {
            if x.count >= 4 && y.count >= 4 && (x.hasPrefix(y) || y.hasPrefix(x)) { return true }   // work / working
            return NameFixer.similarity(x, y) >= 0.5 || (x.count >= 3 && NameFixer.phoneticKey(x) == NameFixer.phoneticKey(y))
        }
        var usedExtra = Set<Int>()
        var dropped: [String] = []
        for m in missing {
            if let j = extra.indices.first(where: { !usedExtra.contains($0) && similar(m, extra[$0]) }) {
                usedExtra.insert(j); continue
            }
            if droppableFillers.contains(m) || grammarWords.contains(m) { continue }
            dropped.append(m)
        }
        let vocabWords = Set(vocabulary.flatMap { Eval.words($0) })
        let added = extra.indices.filter { !usedExtra.contains($0) }.map { extra[$0] }
            .filter { !grammarWords.contains($0) && !vocabWords.contains($0) }
        return (dropped, added, a.count)
    }
}
