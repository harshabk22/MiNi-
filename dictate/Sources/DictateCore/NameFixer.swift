import AppKit
import Foundation

/// Fixes names the speech model mis-hears, using YOUR list (vocabulary.txt + names from Mini's memory).
/// Approach from contextual-ASR research: only change a word when it SOUNDS like a known name (same phonetic key)
/// and is spelled close to it — and never touch ordinary English words (checked against macOS's word list).
public enum NameFixer {
    /// Ordinary English words: the all-lowercase entries of macOS's word list (proper names like "Rahul" are capitalised
    /// there, so they are not in this set).
    public static let englishWords: Set<String> = {
        guard let text = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").filter { $0.first?.isLowercase == true }.map(String.init))
    }()

    /// Simplified Metaphone-style key: first letter kept, similar sounds merged, vowels after the first letter dropped.
    public static func phoneticKey(_ word: String) -> String {
        var w = word.uppercased().filter { $0.isLetter }
        guard let first = w.first else { return "" }
        for (a, b) in [("PH", "F"), ("CK", "K"), ("SCH", "SK"), ("CH", "X"), ("SH", "X"), ("TH", "0"), ("GH", "G"),
                       ("Q", "K"), ("X", "KS"), ("Z", "S"), ("DG", "J")] {
            w = w.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        for (i, ch) in w.enumerated() {
            var c = ch
            if c == "C" { c = "K" }
            if i > 0 && "AEIOUYW".contains(c) { continue }
            if out.last == c { continue }
            out.append(c)
        }
        if "AEIOU".contains(first) { out = String(first) + out.dropFirst() }
        return out
    }

    /// Character-level Levenshtein edit distance (case-insensitive).
    static func charEditDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a.lowercased()), b = Array(b.lowercased())
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var prev = row[0]; row[0] = i
            for j in 1...b.count {
                let cur = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                prev = cur
            }
        }
        return row[b.count]
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let maxLen = max(a.count, b.count)
        guard !a.isEmpty, !b.isEmpty, maxLen > 0 else { return 0 }
        return 1 - Double(charEditDistance(a, b)) / Double(maxLen)
    }

    private static let spellLock = NSLock()

    private static func isValidEnglishSpelling(_ word: String) -> Bool {
        if isEnglishWord(word) { return true }
        return spellLock.withLock {
            NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0).location == NSNotFound
        }
    }

    /// Modern/common lowercase English words omitted from macOS's /usr/share/dict/words (e.g., "mini", "app", "email").
    private static let extraEnglishWords: Set<String> = [
        "mini", "app", "apps", "email", "emails", "wifi", "online", "ok", "okay", "alright", "yeah", "yep", "nope"
    ]

    /// True for ordinary English words including regular plural/verb inflections (`docks`, `secrets`, `working`).
    static func isEnglishWord(_ word: String) -> Bool {
        let low = word.lowercased()
        if englishWords.contains(low) || extraEnglishWords.contains(low) { return true }
        if low.hasSuffix("ies"), low.count > 4, englishWords.contains(String(low.dropLast(3)) + "y") { return true }
        for suffix in ["ing", "ed", "es", "s"] where low.hasSuffix(suffix) && low.count > suffix.count + 2 {
            let stem = String(low.dropLast(suffix.count))
            if englishWords.contains(stem) || englishWords.contains(stem + "e") { return true }
        }
        return false
    }

    private struct WordToken {
        let text: String
        let range: NSRange
        let subTokens: [String]
        let compact: String
        let lower: String
    }

    private static let tokenRegex = try! NSRegularExpression(pattern: "\\b[A-Za-z][A-Za-z'-]*\\b")
    private static let rescueWordRegex = try! NSRegularExpression(pattern: "\\b([A-Za-z][A-Za-z0-9'-]*)\\b")
    private static let typoWordRegex = try! NSRegularExpression(pattern: "\\b([a-z]{6,})\\b")
    private static let pass1FunctionWords: Set<String> = [
        "and", "or", "but", "in", "on", "at", "to", "of", "for", "with", "by", "from", "the", "a", "an"
    ]
    private static let techCueFollowers: Set<String> = [
        "ui", "ux", "sdk", "cli", "api", "apis", "app", "apps", "code", "framework", "widget", "widgets", "screen"
    ]

    private static func normalizeLowConfidenceSet(_ tokens: [String], minLength: Int = 1) -> Set<String> {
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return Set(tokens.map { $0.trimmingCharacters(in: trim).lowercased() }.filter { $0.count >= minLength })
    }

    private static func hasPartialSuffixMismatch(windowSubs: [String], entrySubs: [String]) -> Bool {
        guard windowSubs.count == entrySubs.count else { return false }
        let suffixes = ["s", "es", "ed", "ing", "er", "ers", "ly", "tion", "ment", "ness", "ity", "al"]
        for (w, v) in zip(windowSubs, entrySubs) where w != v {
            if w.hasPrefix(v), w.count > v.count, isEnglishWord(w) {
                let tail = String(w.dropFirst(v.count))
                if suffixes.contains(tail) || tail.count >= 2 { return true }
            }
            if v.hasPrefix(w), v.count > w.count, isEnglishWord(v) {
                let tail = String(v.dropFirst(w.count))
                if suffixes.contains(tail) || tail.count >= 2 { return true }
            }
        }
        return false
    }

    /// Returns the text with mis-heard names and multi-word vocabulary phrases corrected, plus the list of changes.
    public static func apply(_ text: String, names vocabulary: [String],
                             excluding protectedWords: Set<String> = [],
                             lowConfidence: [String] = []) -> (text: String, changes: [String]) {
        let trimmedEntries = vocabulary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 3 }
        guard !trimmedEntries.isEmpty else { return (text, []) }

        let ns = text as NSString
        let matches = tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, []) }

        let tokens: [WordToken] = matches.map { m in
            let w = ns.substring(with: m.range)
            let subs = w.lowercased().split(separator: "-").map { String($0.filter { $0.isLetter }) }.filter { !$0.isEmpty }
            return WordToken(text: w, range: m.range, subTokens: subs,
                             compact: String(w.lowercased().filter { $0.isLetter }), lower: w.lowercased())
        }

        // Precompute separators/sentence breaks between adjacent tokens so windows never swallow digits or punctuation.
        var sentenceBreakBefore = [Bool](repeating: false, count: tokens.count)
        for idx in 1..<tokens.count {
            let prevEnd = tokens[idx - 1].range.location + tokens[idx - 1].range.length
            let curStart = tokens[idx].range.location
            if curStart > prevEnd {
                let gap = ns.substring(with: NSRange(location: prevEnd, length: curStart - prevEnd))
                sentenceBreakBefore[idx] = gap.contains { ".?!;\n,:()[]\"/\\".contains($0) || $0.isNumber }
            }
        }

        let protectedLower = Set(protectedWords.flatMap { w -> [String] in
            let low = w.lowercased()
            let parts = low.split(whereSeparator: { !$0.isLetter && $0 != "-" }).map(String.init)
            return parts.count > 1 ? [low] + parts : [low]
        })
        let lowConfidenceSet = normalizeLowConfidenceSet(lowConfidence)

        func isProtected(_ tok: WordToken) -> Bool {
            protectedLower.contains(tok.lower) || tok.subTokens.contains { protectedLower.contains($0) }
        }

        var edits: [(range: NSRange, replacement: String, change: String?)] = []
        var claimed = Set<Int>()

        // Pass 1: Multi-word, hyphenated, and compound-split vocabulary entries (sorted longest-first).
        let pass1Entries = trimmedEntries.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0 < $1
        }
        for entry in pass1Entries {
            let entrySubs = entry.lowercased()
                .components(separatedBy: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-")))
                .map { String($0.filter { $0.isLetter }) }
                .filter { !$0.isEmpty }
            let vCompact = entrySubs.joined()
            guard !vCompact.isEmpty else { continue }
            let vKey = phoneticKey(vCompact)
            let isCompoundEntry = entry.contains(" ") || entry.contains("-")

            var i = 0
            while i < tokens.count {
                if claimed.contains(i) || isProtected(tokens[i]) { i += 1; continue }

                var bestWindow: (endIdx: Int, sim: Double, exact: Bool)?
                for len in 1...3 {
                    let j = i + len - 1
                    guard j < tokens.count else { break }
                    if len > 1 && (sentenceBreakBefore[j] || claimed.contains(j) || isProtected(tokens[j])) { break }

                    let win = Array(tokens[i...j])
                    let rawSpan = ns.substring(with: NSRange(location: win[0].range.location,
                                                             length: win[len - 1].range.location + win[len - 1].range.length - win[0].range.location))
                    guard isCompoundEntry || len > 1 || rawSpan.contains("-") else { continue }
                    if win.contains(where: { $0.text.contains("'") }) && !entry.contains("'") { continue }

                    let wCompact = win.map(\.compact).joined()
                    guard !wCompact.isEmpty else { continue }
                    let sim = similarity(wCompact, vCompact)
                    guard (phoneticKey(wCompact) == vKey && sim >= 0.65) || sim >= 0.72 else { continue }

                    // Condition (1): whole entry words without swallowing adjacent words or partial suffix mismatches.
                    if len > 1 {
                        let dropFirstSim = similarity(win.dropFirst().map(\.compact).joined(), vCompact)
                        let dropLastSim = similarity(win.dropLast().map(\.compact).joined(), vCompact)
                        guard sim > dropFirstSim + 0.01 && sim > dropLastSim + 0.01 else { continue }
                    }
                    if entrySubs.count > 1 {
                        let vDropFirstSim = similarity(wCompact, entrySubs.dropFirst().joined())
                        let vDropLastSim = similarity(wCompact, entrySubs.dropLast().joined())
                        guard sim > vDropFirstSim + 0.01 && sim > vDropLastSim + 0.01 else { continue }
                    }
                    let wSubs = win.flatMap(\.subTokens)
                    guard !hasPartialSuffixMismatch(windowSubs: wSubs, entrySubs: entrySubs) else { continue }

                    // Condition (3): exact case-insensitive, non-English token, or low-confidence token.
                    let isExact = wCompact == vCompact
                    // Never swallow a function word like "and" into a single-word vocab entry ("front and" -> "frontend").
                    if len > 1 && !isCompoundEntry && !isExact && win.contains(where: { pass1FunctionWords.contains($0.lower) }) { continue }
                    let hasNonEnglish = win.contains { tok in tok.subTokens.contains { !isEnglishWord($0) } }
                    let hasLowConf = win.contains { tok in
                        lowConfidenceSet.contains(tok.lower) || tok.subTokens.contains { lowConfidenceSet.contains($0) }
                    }
                    guard isExact || hasNonEnglish || hasLowConf else { continue }

                    if bestWindow == nil || sim > bestWindow!.sim || (sim == bestWindow!.sim && j > bestWindow!.endIdx) {
                        bestWindow = (j, sim, isExact)
                    }
                }

                if let match = bestWindow {
                    let j = match.endIdx
                    let startLoc = tokens[i].range.location
                    let endLoc = tokens[j].range.location + tokens[j].range.length
                    let fullRange = NSRange(location: startLoc, length: endLoc - startLoc)
                    let rawSpan = ns.substring(with: fullRange)
                    for idx in i...j { claimed.insert(idx) }
                    let preservesLeadingUpper = match.exact
                        && isCompoundEntry
                        && entry.first?.isLowercase == true
                        && rawSpan.first?.isUppercase == true
                    if rawSpan != entry && !preservesLeadingUpper {
                        edits.append((fullRange, entry, match.exact ? nil : "\(rawSpan)→\(entry)"))
                    }
                    i = j + 1
                } else {
                    i += 1
                }
            }
        }

        // Pass 2: Single words outside Pass 1 spans (with confidence-gated English homophone repair).
        let singleNames = trimmedEntries.filter { !$0.contains(" ") && !$0.contains("-") }
        if !singleNames.isEmpty {
            let keyed = singleNames.map { ($0, phoneticKey($0)) }
            for (idx, tok) in tokens.enumerated() {
                guard !claimed.contains(idx), tok.text.count >= 3, !isProtected(tok) else { continue }
                if tok.text.contains("'") && !singleNames.contains(where: { $0.contains("'") }) { continue }
                if let exact = singleNames.first(where: { $0.caseInsensitiveCompare(tok.text) == .orderedSame }) {
                    let isTechProductPhrase = exact.first?.isUppercase == true && tok.text.first?.isLowercase == true
                        && idx + 1 < tokens.count && !sentenceBreakBefore[idx + 1]
                        && techCueFollowers.contains(tokens[idx + 1].lower)
                    if exact != tok.text && (!isEnglishWord(tok.lower) || isTechProductPhrase)
                        && (exact.first?.isUppercase == true || tok.text.first?.isLowercase == true) {
                        edits.append((tok.range, exact, nil))
                    }
                    continue
                }
                let isEng = isEnglishWord(tok.lower)
                let isLowConf = lowConfidenceSet.contains(tok.lower)
                guard !isEng || isLowConf else { continue }

                let key = phoneticKey(tok.text)
                let minSim = isEng ? 0.75 : 0.50
                let candidates = keyed.filter { $0.1 == key }.map { ($0.0, similarity($0.0, tok.text)) }.filter { $0.1 >= minSim }
                if let best = candidates.max(by: { $0.1 < $1.1 }) {
                    edits.append((tok.range, best.0, "\(tok.text)→\(best.0)"))
                }
            }
        }

        var out = text
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            out = (out as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        }
        let changes = edits.sorted { $0.range.location < $1.range.location }.compactMap(\.change)
        return (out, changes)
    }

    /// Rescues a low-confidence primary word when an N-best speech alternative maps directly through an explicit
    /// `wrong -> right` replacement (e.g. `"guitar?"` with alt `"Gitub?"` + `Gitub -> GitHub`) or non-word vocab match.
    public static func rescueFromAlternatives(_ text: String, alternatives: [String], lowConfidence: [String],
                                              names vocabulary: [String], replacements: [Vocabulary.Replacement] = []) -> String {
        guard !lowConfidence.isEmpty, !alternatives.isEmpty, (!replacements.isEmpty || !vocabulary.isEmpty) else { return text }
        let lowSet = normalizeLowConfidenceSet(lowConfidence, minLength: 3)
        guard !lowSet.isEmpty else { return text }

        let altTokens = Set(alternatives.flatMap { $0.components(separatedBy: CharacterSet.whitespacesAndNewlines) }
            .map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters) }
            .filter { $0.count >= 3 })
        var explicitTargets: [(alt: String, resolved: String)] = []
        var nonWordTargets: [(alt: String, resolved: String)] = []
        for at in altTokens {
            let lowA = at.lowercased()
            if let rep = replacements.first(where: { $0.wrong.lowercased() == lowA }) {
                explicitTargets.append((at, rep.right))
            } else if !vocabulary.isEmpty {
                let nf = apply(at, names: vocabulary, lowConfidence: [at]).text
                if nf != at { nonWordTargets.append((at, nf)) }
            }
        }
        guard !explicitTargets.isEmpty || !nonWordTargets.isEmpty else { return text }

        var out = text
        for m in rescueWordRegex.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            let tok = (out as NSString).substring(with: m.range(at: 1))
            let tokLow = tok.lowercased()
            guard tokLow.count >= 3, lowSet.contains(tokLow) else { continue }
            let pool = isValidEnglishSpelling(tok) ? explicitTargets : (explicitTargets + nonWordTargets)
            for cand in pool {
                let rLow = cand.resolved.lowercased()
                if rLow == tokLow { continue }
                let sameLead = tokLow.first == cand.alt.lowercased().first || tokLow.first == rLow.first
                let maxDist = min(3, max(1, (min(tokLow.count, cand.alt.count) + 1) / 2))
                let dist = min(charEditDistance(tokLow, cand.alt), charEditDistance(tokLow, rLow))
                if sameLead && dist <= maxDist, let r = Range(m.range(at: 1), in: out) {
                    out.replaceSubrange(r, with: cand.resolved)
                    break
                }
            }
        }
        return out
    }

    /// Fixes clear single-character missing-letter typos on low-confidence >=6-letter non-words (e.g. `"shamless" -> "shameless"`)
    /// without touching vocabulary terms or morphological suffix shifts (`"miscellane"` stays untouched rather than `"miscellany"`).
    public static func fixLowConfidenceTypo(_ text: String, lowConfidence: [String], vocabulary: [String] = []) -> String {
        let lowSet = normalizeLowConfidenceSet(lowConfidence, minLength: 6)
        guard !lowSet.isEmpty else { return text }
        let vocabLow = Set(vocabulary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var out = text
        for m in typoWordRegex.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            let tok = (out as NSString).substring(with: m.range(at: 1))
            guard lowSet.contains(tok), !vocabLow.contains(tok), !isEnglishWord(tok) else { continue }
            let guess: String? = spellLock.withLock {
                let miss = NSSpellChecker.shared.checkSpelling(of: tok, startingAt: 0)
                guard miss.location != NSNotFound else { return nil }
                return NSSpellChecker.shared.guesses(forWordRange: miss, in: tok, language: "en_US", inSpellDocumentWithTag: 0)?.first
            }
            guard let g = guess, !g.contains(" "), !g.contains("-") else { continue }
            let gLow = g.lowercased()
            guard gLow.prefix(3) == tok.prefix(3),
                  !(gLow.hasSuffix("y") && !tok.hasSuffix("y")),
                  charEditDistance(tok, gLow) == 1,
                  let r = Range(m.range(at: 1), in: out) else { continue }
            out.replaceSubrange(r, with: g)
        }
        return out
    }
}
