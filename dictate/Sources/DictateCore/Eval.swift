import Foundation

/// Scoring for the regression set (dictatetest --eval): word error rate after normalisation, and a layout check
/// (sentence and list-item counts), so changes to speech, rules or AI can be measured instead of guessed.
public enum Eval {
    static let units = ["zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
                        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
                        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19]
    static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]

    /// Spoken numbers to digits: "twenty five" -> "25", "one hundred" -> "100", "three thousand" -> "3000", "eleven" -> "11".
    public static func numberize(_ tokens: [String]) -> [String] {
        var base: [String] = []
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if let n = tens[t] {
                if i + 1 < tokens.count, let u = units[tokens[i + 1]], u > 0, u < 10 { base.append(String(n + u)); i += 2; continue }
                base.append(String(n)); i += 1; continue
            }
            if let n = units[t] {
                if i + 1 < tokens.count, tokens[i + 1] == "hundred" { base.append(String(n * 100)); i += 2; continue }
                base.append(String(n)); i += 1; continue
            }
            base.append(t); i += 1
        }
        var out: [String] = []
        i = 0
        while i < base.count {
            if let val = Int(base[i]), val > 0, i + 1 < base.count {
                let scale = base[i + 1]
                if scale == "thousand" { out.append(String(val * 1_000)); i += 2; continue }
                if scale == "million" { out.append(String(val * 1_000_000)); i += 2; continue }
            }
            out.append(base[i]); i += 1
        }
        return out
    }

    private enum CanonTokKind {
        case word(String)
        case spoken(Int)
        case digits(String)
    }

    private struct CanonTok {
        var kind: CanonTokKind
        let hadHyphenAfter: Bool
        let hadCommaAfter: Bool
    }

    private static let canonClockRegex = try! NSRegularExpression(pattern: "(?<!:)\\b(\\d{1,2}):(\\d{2})(?!\\d|:)\\b")
    private static let canonTokRegex = try! NSRegularExpression(pattern: "[a-z0-9]+(?:[.:'][a-z0-9]+)*")
    private static let nonYearFollowingNouns: Set<String> = [
        "am", "pm", "oclock", "ms", "s", "sec", "secs", "second", "seconds",
        "min", "mins", "minute", "minutes", "hour", "hours", "hr", "hrs",
        "day", "days", "week", "weeks", "month", "months", "year", "years",
        "item", "items", "chair", "chairs", "table", "tables", "monitor", "monitors",
        "dollar", "dollars", "buck", "bucks", "cent", "cents", "percent",
        "inch", "inches", "foot", "feet", "mile", "miles", "kg", "g", "mg", "lb", "lbs",
        "mb", "gb", "tb", "kb", "px", "x", "blocker", "blockers", "thing", "things",
        "time", "times", "people", "person", "user", "users"
    ]
    private static let onePrevDeterminers: Set<String> = [
        "this", "that", "which", "each", "every", "some", "any", "no", "another"
    ]
    private static let oneFollowingNouns: Set<String> = [
        "thing", "issue", "bug", "item", "point", "reason", "person", "way", "more", "other", "day", "time"
    ]
    private static let countableUnitsBlockingForOne: Set<String> = [
        "blocker", "blockers", "second", "seconds", "sec", "secs", "minute", "minutes", "min", "mins",
        "hour", "hours", "hr", "hrs", "week", "weeks", "month", "months", "year", "years",
        "dollar", "dollars", "percent", "item", "items", "x", "s", "ms"
    ]

    /// Canonical number representations for FactGuard/MeetingSummarizer verification:
    /// preserves decimals/versions, normalizes clock/unit forms and compound spoken numbers/years,
    /// and ignores standalone non-numeric "one" pronouns only after compound folding.
    public static func canonicalNumbers(_ s: String) -> [String] {
        var t = s.lowercased().replacingOccurrences(of: "’", with: "'")
        t = t.replacingOccurrences(of: "(?<=\\d),(?=\\d{3}\\b)", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?<![a-z])a\\.m\\.?(?![a-z])", with: "am", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?<![a-z])p\\.m\\.?(?![a-z])", with: "pm", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\bo'clock\\b", with: "oclock", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\bv(\\d+(?:\\.\\d+)*)\\b", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?<=\\d)(am|pm|ms|s|sec|secs|second|seconds|min|mins|minute|minutes|x)\\b",
                                   with: " $1", options: .regularExpression)

        // Normalize H:00 -> H and H:MM -> HMM (guarded against H:MM:SS).
        let nsClock = t as NSString
        for m in canonClockRegex.matches(in: t, range: NSRange(location: 0, length: nsClock.length)).reversed() {
            let hStr = nsClock.substring(with: m.range(at: 1))
            let mStr = nsClock.substring(with: m.range(at: 2))
            guard let hVal = Int(hStr) else { continue }
            let rep = mStr == "00" ? "\(hVal)" : "\(hVal)\(mStr)"
            t = (t as NSString).replacingCharacters(in: m.range, with: rep)
        }

        let ns = t as NSString
        let matches = canonTokRegex.matches(in: t, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }

        // Pass A: classify raw tokens and record trailing '-' / ','.
        var passA: [CanonTok] = []
        passA.reserveCapacity(matches.count)
        for m in matches {
            let raw = ns.substring(with: m.range)
            let afterIdx = m.range.location + m.range.length
            let nextChar: String = afterIdx < ns.length ? ns.substring(with: NSRange(location: afterIdx, length: 1)) : ""
            let hyp = nextChar == "-"
            let com = nextChar == ","
            if raw.first?.isNumber == true {
                passA.append(CanonTok(kind: .digits(raw), hadHyphenAfter: hyp, hadCommaAfter: com))
            } else if let u = units[raw] {
                passA.append(CanonTok(kind: .spoken(u), hadHyphenAfter: hyp, hadCommaAfter: com))
            } else if let te = tens[raw] {
                passA.append(CanonTok(kind: .spoken(te), hadHyphenAfter: hyp, hadCommaAfter: com))
            } else {
                passA.append(CanonTok(kind: .word(raw), hadHyphenAfter: hyp, hadCommaAfter: com))
            }
        }

        func isWord(_ tok: CanonTok, _ w: String) -> Bool {
            if case .word(let s) = tok.kind { return s == w }
            return false
        }
        func spokenVal(_ tok: CanonTok) -> Int? {
            if case .spoken(let v) = tok.kind { return v }
            return nil
        }
        func intVal(_ tok: CanonTok) -> (val: Int, isSpoken: Bool)? {
            switch tok.kind {
            case .spoken(let v): return (v, true)
            case .digits(let s):
                if !s.contains("."), !s.contains(":"), let v = Int(s) { return (v, false) }
                return nil
            case .word: return nil
            }
        }

        // Pass B: fold tens (20..90) + units (1..9).
        var passB: [CanonTok] = []
        var i = 0
        while i < passA.count {
            if let a = spokenVal(passA[i]), a >= 20, a % 10 == 0,
               i + 1 < passA.count, let b = spokenVal(passA[i + 1]), b > 0, b < 10 {
                passB.append(CanonTok(kind: .spoken(a + b),
                                      hadHyphenAfter: passA[i + 1].hadHyphenAfter,
                                      hadCommaAfter: passA[i + 1].hadCommaAfter))
                i += 2
                continue
            }
            passB.append(passA[i]); i += 1
        }

        // Pass C1: fold N hundred [and] M.
        var passC1: [CanonTok] = []
        i = 0
        while i < passB.count {
            if let n = spokenVal(passB[i]), n > 0, n < 100,
               i + 1 < passB.count, isWord(passB[i + 1], "hundred") {
                var total = n * 100
                var next = i + 2
                if next + 1 < passB.count, isWord(passB[next], "and"),
                   let rem = spokenVal(passB[next + 1]), rem > 0, rem < 100 {
                    total += rem
                    next += 2
                } else if next < passB.count, let rem = spokenVal(passB[next]), rem > 0, rem < 100 {
                    total += rem
                    next += 1
                }
                passC1.append(CanonTok(kind: .spoken(total),
                                       hadHyphenAfter: passB[next - 1].hadHyphenAfter,
                                       hadCommaAfter: passB[next - 1].hadCommaAfter))
                i = next
                continue
            }
            passC1.append(passB[i]); i += 1
        }

        // Pass C2: fold thousand / million with optional remainder (< scale) across optional bridging "and".
        var passC2: [CanonTok] = []
        i = 0
        while i < passC1.count {
            if let val = intVal(passC1[i])?.val, val > 0, i + 1 < passC1.count,
               isWord(passC1[i + 1], "million") || isWord(passC1[i + 1], "thousand") {
                let isMillion = isWord(passC1[i + 1], "million")
                var total = val * (isMillion ? 1_000_000 : 1_000)
                var next = i + 2
                if isMillion, next + 1 < passC1.count, let rem = spokenVal(passC1[next]), rem > 0, rem < 1000,
                   isWord(passC1[next + 1], "thousand") {
                    total += rem * 1_000
                    next += 2
                }
                if next + 1 < passC1.count, isWord(passC1[next], "and"),
                   let rem = spokenVal(passC1[next + 1]), rem > 0, rem < 1000 {
                    total += rem
                    next += 2
                } else if next < passC1.count, let rem = spokenVal(passC1[next]), rem > 0, rem < 1000 {
                    total += rem
                    next += 1
                }
                passC2.append(CanonTok(kind: .spoken(total),
                                       hadHyphenAfter: passC1[next - 1].hadHyphenAfter,
                                       hadCommaAfter: passC1[next - 1].hadCommaAfter))
                i = next
                continue
            }
            passC2.append(passC1[i]); i += 1
        }

        // Pass D: fold 2-part clock times immediately preceding am/pm/oclock ("5 30 pm", "ten oh five pm", "ten fifteen pm").
        var passD: [CanonTok] = []
        i = 0
        while i < passC2.count {
            if let h = intVal(passC2[i])?.val, (1...12).contains(h) {
                if i + 3 < passC2.count,
                   isWord(passC2[i + 1], "oh") || isWord(passC2[i + 1], "o"),
                   let m = intVal(passC2[i + 2])?.val, (1...9).contains(m),
                   isWord(passC2[i + 3], "am") || isWord(passC2[i + 3], "pm") || isWord(passC2[i + 3], "oclock") {
                    passD.append(CanonTok(kind: .digits("\(h)0\(m)"),
                                          hadHyphenAfter: passC2[i + 2].hadHyphenAfter,
                                          hadCommaAfter: passC2[i + 2].hadCommaAfter))
                    i += 3
                    continue
                }
                if i + 2 < passC2.count,
                   let m = intVal(passC2[i + 1])?.val, (0...59).contains(m),
                   isWord(passC2[i + 2], "am") || isWord(passC2[i + 2], "pm") || isWord(passC2[i + 2], "oclock") {
                    let rep = m == 0 ? "\(h)" : String(format: "%d%02d", h, m)
                    passD.append(CanonTok(kind: .digits(rep),
                                          hadHyphenAfter: passC2[i + 1].hadHyphenAfter,
                                          hadCommaAfter: passC2[i + 1].hadCommaAfter))
                    i += 2
                    continue
                }
            }
            passD.append(passC2[i]); i += 1
        }

        // Pass E: fold spoken years (e.g. "twenty twenty six" -> "2026") when NOT followed by unit/clock nouns.
        var passE: [CanonTok] = []
        i = 0
        while i < passD.count {
            if let a = spokenVal(passD[i]), (18...20).contains(a), i + 1 < passD.count {
                if let b = spokenVal(passD[i + 1]), (10...99).contains(b), !passD[i + 1].hadHyphenAfter {
                    let nextWord: String? = (i + 2 < passD.count) ? { if case .word(let w) = passD[i + 2].kind { return w }; return nil }() : nil
                    if nextWord == nil || !nonYearFollowingNouns.contains(nextWord!) {
                        passE.append(CanonTok(kind: .spoken(a * 100 + b),
                                              hadHyphenAfter: passD[i + 1].hadHyphenAfter,
                                              hadCommaAfter: passD[i + 1].hadCommaAfter))
                        i += 2
                        continue
                    }
                }
                if i + 2 < passD.count,
                   isWord(passD[i + 1], "oh") || isWord(passD[i + 1], "o"),
                   let b = spokenVal(passD[i + 2]), (1...9).contains(b), !passD[i + 2].hadHyphenAfter {
                    let nextWord: String? = (i + 3 < passD.count) ? { if case .word(let w) = passD[i + 3].kind { return w }; return nil }() : nil
                    if nextWord == nil || !nonYearFollowingNouns.contains(nextWord!) {
                        passE.append(CanonTok(kind: .spoken(a * 100 + b),
                                              hadHyphenAfter: passD[i + 2].hadHyphenAfter,
                                              hadCommaAfter: passD[i + 2].hadCommaAfter))
                        i += 3
                        continue
                    }
                }
            }
            passE.append(passD[i]); i += 1
        }

        // Pass F: ignore remaining standalone non-numeric "one" pronouns AFTER all compound folding.
        func wordAt(_ idx: Int) -> String? {
            guard passE.indices.contains(idx) else { return nil }
            if case .word(let w) = passE[idx].kind { return w }
            return nil
        }

        var out: [String] = []
        for idx in 0..<passE.count {
            let tok = passE[idx]
            switch tok.kind {
            case .spoken(let v):
                if v == 1 {
                    let prevW = wordAt(idx - 1)
                    let nextW = wordAt(idx + 1)
                    let afterDet = prevW.map { onePrevDeterminers.contains($0) } ?? false && !tok.hadHyphenAfter
                    let forOne = prevW == "for" && !tok.hadHyphenAfter && !(nextW.map { countableUnitsBlockingForOne.contains($0) } ?? false)
                    let oneOfThe = nextW == "of" && wordAt(idx + 2) == "the"
                    let beforeOneNoun = !tok.hadHyphenAfter && (nextW.map { oneFollowingNouns.contains($0) } ?? false)
                    if afterDet || forOne || oneOfThe || beforeOneNoun { continue }
                }
                out.append(String(v))
            case .digits(let d):
                out.append(d)
            case .word:
                continue
            }
        }
        return out
    }

    /// Lowercased words without punctuation, spoken and comma-grouped numbers normalized ("$3,000" -> "3000", "twenty-five" -> "25").
    public static func words(_ s: String) -> [String] {
        let grouped = s.replacingOccurrences(of: "(?<=\\d),(?=\\d{3}\\b)", with: "", options: .regularExpression)
        let raw = grouped.lowercased().replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
        return numberize(raw)
    }

    static func editDistance(_ a: [String], _ b: [String]) -> Int {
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

    /// Word error rate: (substitutions + deletions + insertions) / reference words.
    public static func wer(reference: String, hypothesis: String) -> Double {
        let r = words(reference), h = words(hypothesis)
        guard !r.isEmpty else { return h.isEmpty ? 0 : 1 }
        return Double(editDistance(r, h)) / Double(r.count)
    }

    static let marker = try! NSRegularExpression(pattern: "^\\s*(?:[•\\-*]|\\d+\\.)\\s+")
    static let stop = try! NSRegularExpression(pattern: "[.?!](?=\\s|$)")

    /// Sentence and list-item counts: the shape of the text, independent of exact wording.
    public static func layout(_ s: String) -> (sentences: Int, items: Int) {
        var sentences = 0, items = 0
        for line in s.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let ns = line as NSString
            var body = line
            if let m = marker.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                items += 1
                body = ns.substring(from: m.range.length)
            }
            let n = stop.numberOfMatches(in: body, range: NSRange(body.startIndex..., in: body))
            sentences += max(n, 1)
        }
        return (sentences, items)
    }

    /// Lines of "raw<TAB>expected" (\n written as \\n); # comments and blank lines skipped.
    public static func loadCases(_ url: URL, columns: Int = 2) -> [[String]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            if line.hasPrefix("#") || line.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            let cols = line.components(separatedBy: "\t").map { $0.replacingOccurrences(of: "\\n", with: "\n") }
            return cols.count >= columns ? cols : nil
        }
    }

    /// Nearest-rank quantile `q` (in 0...1) over `values`, returning 0 when empty.
    public static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clamped = max(0.0, min(1.0, q))
        let rank = max(1, Int(ceil(clamped * Double(sorted.count))))
        return sorted[min(sorted.count - 1, rank - 1)]
    }
}
