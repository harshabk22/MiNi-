import Foundation
import FoundationModels

public struct MeetingNoteMetadata: Equatable, Sendable {
    public let date: Date
    public let durationSeconds: TimeInterval
    public let appName: String
    public let mode: MeetingMode
    public let speakers: [String]

    public init(date: Date, durationSeconds: TimeInterval, appName: String, mode: MeetingMode, speakers: [String]) {
        self.date = date
        self.durationSeconds = durationSeconds
        self.appName = appName
        self.mode = mode
        self.speakers = speakers
    }
}

public struct MeetingNotesBody: Codable, Equatable, Sendable {
    public var tldr: String
    public var pointsByPerson: [String]
    public var decisions: [String]
    public var actionItems: [String]
    public var currentTopic: String?

    public init(tldr: String, pointsByPerson: [String], decisions: [String],
                actionItems: [String], currentTopic: String? = nil) {
        self.tldr = tldr
        self.pointsByPerson = pointsByPerson
        self.decisions = decisions
        self.actionItems = actionItems
        self.currentTopic = currentTopic
    }
}

/// Chunked Apple FoundationModels (8,192-token) meeting summarizer using Guided JSON (zero external models).
public enum MeetingSummarizer {
    private static let maxChunkPoints = 8
    private static let maxChunkDecisions = 5
    private static let maxChunkActions = 5
    private static let maxFinalPoints = 14
    private static let maxFinalDecisions = 12
    private static let maxFinalActions = 14
    private static let monthMap: [String: String] = [
        "jan": "january", "feb": "february", "mar": "march", "apr": "april",
        "jun": "june", "jul": "july", "aug": "august", "sep": "september",
        "sept": "september", "oct": "october", "nov": "november", "dec": "december"
    ]
    private static let mergeStopWords: Set<String> = [
        "the", "a", "an", "to", "of", "in", "on", "for", "and", "or", "is", "are",
        "was", "were", "be", "by", "at", "with", "that", "this", "we", "will", "it",
        "as", "from", "into", "now", "all", "our", "they", "their", "so", "if"
    ]
    private static let speakerLineRegex = try! NSRegularExpression(pattern: "(?m)^\\[\\d{1,2}:\\d{2}(?::\\d{2})?\\]\\s+([^:\\n]{1,40}):")
    private static let speakerTurnLineRegex = try! NSRegularExpression(pattern: "^\\[\\d{1,2}:\\d{2}(?::\\d{2})?\\]\\s+([^:\\n]{1,40}):\\s*(.+)$")
    private static let prefixTimestampRegex = try! NSRegularExpression(pattern: "^\\[\\d{1,2}:\\d{2}(?::\\d{2})?\\]\\s+[^:\\n]{1,40}:\\s*")
    private static let leadingBulletRegex = try! NSRegularExpression(pattern: "^[-*•]\\s*")
    private static let checklistPrefixRegex = try! NSRegularExpression(pattern: "^\\[[ xX]?\\]\\s*")
    private static let casualActionRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(?:lunch|dinner|breakfast|coffee|flight|airpods|weather|be right back|talk soon|hop off|hang on)\\b"
    )
    private static let workActionRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(?:fix|raise|increase|update|deploy|send|review|check|ship|add|remove|write|investigate|configure|scale|test|handle|build|create|set|reduce|lower|optimize|monitor|restart|rollback|document|schedule)\\b"
    )
    private static let ownerBracketRegex = try! NSRegularExpression(pattern: "^\\[([^\\]]+)\\]\\s*(?:→|->|:)?\\s*(.*)$")
    private static let ownerPrefixRegex = try! NSRegularExpression(pattern: "^([A-Za-z][A-Za-z0-9 .'-]{0,30})\\s*(?:→|->|:)\\s+(.+)$")
    private static let aggregateCountRegex = try! NSRegularExpression(
        pattern: "(?i)(?<![$€£])\\b(?:two|three|four|five|six|seven|eight|nine|ten|several|multiple|[2-9])\\s+(?:[a-z]+\\s+){0,2}?(?:topics?|decisions?|actions?|action items?|items?|points?|issues?|updates?|changes?|areas?|tracks?|speakers?|people|participants?|goals?|priorities|risks?|steps?)\\b"
    )
    private static let correctionCueRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(?:actually|instead|move|moved|push|pushed|change|changed|update|updated|revised|reschedule|rescheduled|replace|replaced)\\b"
    )

    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let cont: CheckedContinuation<T, Never>
        init(_ cont: CheckedContinuation<T, Never>) { self.cont = cont }
        func resolve(_ value: T) {
            let first = lock.withLock { () -> Bool in
                guard !resumed else { return false }
                resumed = true
                return true
            }
            if first { cont.resume(returning: value) }
        }
    }

    private static func withTimeout<T: Sendable>(seconds: Double, onTimeout: T,
                                                 operation: @escaping @Sendable () async -> T) async -> T {
        await withCheckedContinuation { cont in
            let gate = TimeoutGate(cont)
            let work = Task {
                gate.resolve(await operation())
            }
            let sleepTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                work.cancel()
                gate.resolve(onTimeout)
            }
            Task {
                _ = await work.value
                sleepTask.cancel()
            }
        }
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "00:00" }
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    public static func applySpeakerRenames(_ segments: [TimedSegment], mapping: [String: String]) -> [TimedSegment] {
        guard !mapping.isEmpty else { return segments }
        return segments.map { seg in
            var copy = seg
            if let replacement = mapping[seg.speaker]?.trimmingCharacters(in: .whitespacesAndNewlines), !replacement.isEmpty {
                copy.speaker = replacement
            }
            return copy
        }
    }

    public static func renderTranscriptLines(_ segments: [TimedSegment]) -> [String] {
        segments.compactMap { seg in
            let text = MeetingTranscriber.cleanSpacing(seg.text)
            guard !text.isEmpty else { return nil }
            let who = seg.speaker.isEmpty ? "Speaker" : seg.speaker
            return "[\(formatTimestamp(seg.start))] \(who): \(text)"
        }
    }

    public static func estimatedTokens(_ text: String) -> Int {
        text.isEmpty ? 0 : max(1, (text.count + 2) / 3)
    }

    public static func countTokens(_ text: String, model: SystemLanguageModel) async -> Int {
        if #available(macOS 26.4, *) {
            if let n = try? await model.tokenCount(for: Prompt(text)) { return n }
        }
        return estimatedTokens(text)
    }

    public static func chunkTranscriptLinesSync(_ lines: [String], maxTokens: Int = 3500) -> [String] {
        chunkLines(lines, maxTokens: maxTokens) { estimatedTokens($0) }
    }

    /// Splits an oversized line into `(slice, tokenCount)` pairs using binary search (`O(log W)` token checks).
    private static func splitOversizedLineWithCounts(_ line: String, maxTokens: Int,
                                                     measure: (String) async -> Int) async -> [(line: String, tokens: Int)] {
        let fullTok = await measure(line)
        if fullTok <= maxTokens { return [(line, fullTok)] }
        let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var out: [(String, Int)] = []
        var idx = 0
        while idx < words.count {
            var lo = 1, hi = words.count - idx
            var bestLen = 1
            var bestStr = words[idx]
            var bestTok = await measure(bestStr)
            if bestTok <= maxTokens {
                lo = 2
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    let cand = words[idx..<(idx + mid)].joined(separator: " ")
                    let tok = await measure(cand)
                    if tok <= maxTokens {
                        bestLen = mid; bestStr = cand; bestTok = tok
                        lo = mid + 1
                    } else {
                        hi = mid - 1
                    }
                }
            }
            out.append((bestStr, bestTok))
            idx += bestLen
        }
        return out
    }

    private static func tailTruncateTurn(_ line: String, maxTokens: Int, model: SystemLanguageModel) async -> String {
        guard maxTokens > 0 else { return "" }
        if await countTokens(line, model: model) <= maxTokens { return line }
        var prefix = ""
        var body = line
        let ns = line as NSString
        if let m = prefixTimestampRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
            prefix = ns.substring(with: m.range)
            body = ns.substring(from: m.range.location + m.range.length)
        }
        let words = body.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return "" }

        var lo = 1, hi = words.count
        var best = ""
        let prefixWithEllipsis = prefix.isEmpty ? "… " : "\(prefix)… "
        if await countTokens(prefixWithEllipsis + words.last!, model: model) <= maxTokens {
            while lo <= hi {
                let mid = (lo + hi) / 2
                let cand = prefixWithEllipsis + words.suffix(mid).joined(separator: " ")
                if await countTokens(cand, model: model) <= maxTokens {
                    best = cand
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            return best
        }

        let allWords = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        lo = 1; hi = allWords.count
        while lo <= hi {
            let mid = (lo + hi) / 2
            let cand = allWords.suffix(mid).joined(separator: " ")
            if await countTokens(cand, model: model) <= maxTokens {
                best = cand
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    private static func buildOverlapText(from prevLines: [String], overlapLines: Int, capTokens: Int,
                                         model: SystemLanguageModel) async -> String {
        guard overlapLines > 0, capTokens > 0, !prevLines.isEmpty else { return "" }
        let trailing = Array(prevLines.suffix(overlapLines))
        let joined = trailing.joined(separator: "\n")
        if await countTokens(joined, model: model) <= capTokens {
            return joined
        }
        if let last = trailing.last {
            if await countTokens(last, model: model) <= capTokens {
                return last
            }
            return await tailTruncateTurn(last, maxTokens: capTokens, model: model)
        }
        return ""
    }

    public static func chunkTranscriptLines(_ lines: [String], maxTokens: Int = 1050, overlapLines: Int = 2,
                                            model: SystemLanguageModel) async -> [String] {
        let budget = max(1, min(maxTokens, max(1200, model.contextSize / 2 - 500)))
        let overlapCap = overlapLines > 0 ? min(250, max(budget / 3, 0)) : 0
        let headerTokens = overlapLines > 0
            ? await countTokens("[Prior context overlap]\n\n[New transcript]\n", model: model)
            : 0
        let lineMax = max(16, budget - (overlapLines > 0 ? overlapCap + headerTokens : 0))

        var expanded: [(line: String, tokens: Int)] = []
        for line in lines {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            expanded.append(contentsOf: await splitOversizedLineWithCounts(clean, maxTokens: lineMax) { await countTokens($0, model: model) })
        }
        guard !expanded.isEmpty else { return [] }

        var chunks: [String] = []
        var prevNewItems: [(line: String, tokens: Int)] = []
        var curNewLines: [String] = []
        var curNewItems: [(line: String, tokens: Int)] = []
        var curPrefix = ""
        var curTokens = 0

        func startNewChunk(firstItem: (line: String, tokens: Int)) async {
            if prevNewItems.isEmpty || overlapLines <= 0 || overlapCap <= 0 {
                curPrefix = ""
                curNewLines = [firstItem.line]
                curNewItems = [firstItem]
                curTokens = firstItem.tokens
                return
            }
            var overlap = await buildOverlapText(from: prevNewItems.map(\.line), overlapLines: overlapLines,
                                                 capTokens: overlapCap, model: model)
            var prefixTokens = 0
            if !overlap.isEmpty {
                prefixTokens = await countTokens("[Prior context overlap]\n\(overlap)\n\n[New transcript]\n", model: model)
                if prefixTokens + firstItem.tokens > budget {
                    let avail = max(0, budget - firstItem.tokens - headerTokens - 2)
                    overlap = avail > 0 ? await tailTruncateTurn(overlap, maxTokens: min(overlapCap, avail), model: model) : ""
                    prefixTokens = overlap.isEmpty ? 0
                        : await countTokens("[Prior context overlap]\n\(overlap)\n\n[New transcript]\n", model: model)
                }
            }
            curPrefix = overlap.isEmpty ? "" : "[Prior context overlap]\n\(overlap)\n\n[New transcript]\n"
            curNewLines = [firstItem.line]
            curNewItems = [firstItem]
            curTokens = prefixTokens + firstItem.tokens
        }

        // Count each line once and accumulate exact cached token budgets without re-tokenizing growing chunks.
        for item in expanded {
            if curNewLines.isEmpty {
                await startNewChunk(firstItem: item)
                continue
            }
            let nextTokens = curTokens + 1 + item.tokens
            if nextTokens > budget {
                chunks.append(curPrefix + curNewLines.joined(separator: "\n"))
                prevNewItems = curNewItems
                await startNewChunk(firstItem: item)
            } else {
                curNewLines.append(item.line)
                curNewItems.append(item)
                curTokens = nextTokens
            }
        }
        if !curNewLines.isEmpty {
            chunks.append(curPrefix + curNewLines.joined(separator: "\n"))
        }
        return chunks
    }

    private static func chunkLines(_ lines: [String], maxTokens: Int, measure: (String) -> Int) -> [String] {
        var expanded: [String] = []
        for line in lines {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            if measure(clean) <= maxTokens {
                expanded.append(clean)
            } else {
                var cur: [String] = []
                for w in clean.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
                    let cand = (cur + [w]).joined(separator: " ")
                    if !cur.isEmpty && measure(cand) > maxTokens {
                        expanded.append(cur.joined(separator: " "))
                        cur = [w]
                    } else { cur.append(w) }
                }
                if !cur.isEmpty { expanded.append(cur.joined(separator: " ")) }
            }
        }
        var chunks: [String] = []
        var cur: [String] = []
        var curTok = 0
        for line in expanded {
            let tok = measure(line)
            if !cur.isEmpty && curTok + tok > maxTokens {
                chunks.append(cur.joined(separator: "\n"))
                cur = [line]
                curTok = tok
            } else {
                cur.append(line)
                curTok += tok + 1
            }
        }
        if !cur.isEmpty { chunks.append(cur.joined(separator: "\n")) }
        return chunks
    }

    private static func notesSchema(name: String = "MeetingNotes", includeTopic: Bool = true) throws -> GenerationSchema {
        let strArr = DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self))
        var props: [DynamicGenerationSchema.Property] = [
            DynamicGenerationSchema.Property(name: "tldr", description: "1 to 2 concise sentences summarizing ONLY the new transcript.", schema: DynamicGenerationSchema(type: String.self)),
            DynamicGenerationSchema.Property(name: "pointsByPerson", description: "Up to 8 key substantive points prefixed by speaker name, e.g. 'Priya: ...'. Skip small talk.", schema: strArr),
            DynamicGenerationSchema.Property(name: "decisions", description: "Up to 5 concrete decisions agreed in the new transcript, or empty if none.", schema: strArr),
            DynamicGenerationSchema.Property(name: "actionItems", description: "Up to 5 follow-up tasks strictly starting with '[Owner] → Task' using real speaker names (for example '[Priya] → Fix /api/webhook retry handling'). Never prepend topics or API paths before '[Owner]'. Include every speaker's work commitment ('I will ...'), or empty if none.", schema: strArr),
        ]
        if includeTopic {
            props.append(DynamicGenerationSchema.Property(
                name: "currentTopic",
                description: "Short 2-5 word label for the main topic in [New transcript], or empty.",
                schema: DynamicGenerationSchema(type: String.self),
                isOptional: true
            ))
        }
        let root = DynamicGenerationSchema(name: name, properties: props)
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static let chunkInstructions = """
        Extract dense, zero-fluff engineering and work notes strictly from [New transcript].
        If [Prior context overlap] is present, use it ONLY to resolve pronouns, names, or ongoing topics — NEVER output points, decisions, or action items that appear only in [Prior context overlap].
        Ignore off-topic casual chatter, greetings, audio checks, and personal small talk (such as flights, headphones, weather, or lunch).
        Keep exact error codes, status codes, API paths, metrics, units, and revised dates from [New transcript].
        Format pointsByPerson as "Name: point" (max 8) and decisions concisely (max 5).
        Format actionItems strictly starting with "[Owner] → Task" (never put topics or paths before "[Owner]", e.g. write "[Priya] → Fix /api/webhook retry handling"). Record every speaker's concrete work commitment ("I will ...", "I'll ...") in actionItems with that speaker as [Owner], not only in decisions.
        If a speaker revises an earlier value or date inside [New transcript], keep ONLY the final corrected decision.
        Never invent people, numbers, dates, paths, or action items.
        """

    private static let mergeInstructions = """
        Merge partial meeting note chunks into one cohesive final summary without duplicating points or losing any distinct decision, action owner, API path, error code, metric, or number.
        If a later chunk revises or supersedes an earlier date or value (such as moving a ship date), keep ONLY the final updated decision and drop the superseded one.
        Ignore any remaining small talk. Format pointsByPerson as "Name: point" (max 14), decisions concisely (max 12), and actionItems strictly starting with "[Owner] → Task" without topic prefixes before [Owner] (max 14). Keep distinct owners' tasks separate.
        Write tldr in 1-2 crisp sentences covering the core engineering/business outcomes.
        """

    private static func generateStructured(model: SystemLanguageModel, instructions: String,
                                           prompt: String, schema: GenerationSchema,
                                           maxResponseTokens: Int = 1024,
                                           timeout: Double = 15.0) async -> MeetingNotesBody? {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let opts = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maxResponseTokens)
        return await withTimeout(seconds: timeout, onTimeout: nil) {
            do {
                let res = try await session.respond(to: prompt, schema: schema, options: opts)
                guard let data = res.content.jsonString.data(using: .utf8) else { return nil }
                return try JSONDecoder().decode(MeetingNotesBody.self, from: data)
            } catch {
                return nil
            }
        }
    }

    private static func extractSpeakersFromTranscript(_ sourceText: String) -> [String] {
        let ns = sourceText as NSString
        var out: [String] = []
        var seen = Set<String>()
        for m in speakerLineRegex.matches(in: sourceText, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            out.append(name)
        }
        return out
    }

    private static func resolveSpeaker(_ rawOwner: String, allowed: [String]) -> String? {
        let trimmed = rawOwner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let low = trimmed.lowercased()
        if let exact = allowed.first(where: { $0.lowercased() == low }) { return exact }
        let firstWordMatches = allowed.filter {
            $0.split(whereSeparator: { $0.isWhitespace }).first?.lowercased() == low
        }
        if firstWordMatches.count == 1 { return firstWordMatches[0] }
        return nil
    }

    private static func normalizeActionOwners(_ items: [String], allowedSpeakers: [String]) -> [String] {
        items.compactMap { raw in
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            if let arrowRange = cleaned.range(of: "→") ?? cleaned.range(of: "->") {
                let left = String(cleaned[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let task = String(cleaned[arrowRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let leftNS = left as NSString
                if let m = ownerBracketRegex.firstMatch(in: left, range: NSRange(location: 0, length: leftNS.length)) {
                    guard !task.isEmpty else { return nil }
                    let inside = leftNS.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolved = resolveSpeaker(inside, allowed: allowedSpeakers) ?? "Unassigned"
                    return "[\(resolved)] → \(task)"
                }
                if let colon = left.range(of: ":") {
                    let topicPrefix = String(left[..<colon.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let candOwner = String(left[colon.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]")))
                    if resolveSpeaker(topicPrefix, allowed: allowedSpeakers) == nil,
                       let resolved = resolveSpeaker(candOwner, allowed: allowedSpeakers) {
                        let combinedTask = topicPrefix.isEmpty ? task : (task.isEmpty ? topicPrefix : "\(topicPrefix): \(task)")
                        return combinedTask.isEmpty ? nil : "[\(resolved)] → \(combinedTask)"
                    }
                }
                if let resolved = resolveSpeaker(left, allowed: allowedSpeakers) {
                    return task.isEmpty ? nil : "[\(resolved)] → \(task)"
                }
            }
            let ns = cleaned as NSString
            if let m = ownerBracketRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
                let owner = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let task = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !task.isEmpty else { return nil }
                let resolved = resolveSpeaker(owner, allowed: allowedSpeakers) ?? "Unassigned"
                return "[\(resolved)] → \(task)"
            }
            if let m = ownerPrefixRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) {
                let owner = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let task = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let resolved = resolveSpeaker(owner, allowed: allowedSpeakers) {
                    return task.isEmpty ? nil : "[\(resolved)] → \(task)"
                }
            }
            return actionOwnerAndBody(cleaned).body.isEmpty ? nil : cleaned
        }
    }

    /// Filter out hallucinated numbers not grounded in the source chunk/transcript using canonical number normalization.
    static func filterHallucinatedItems(_ items: [String], sourceNums: Set<String>) -> [String] {
        items.filter { item in
            let itemNums = Set(Eval.canonicalNumbers(item))
            return itemNums.isSubset(of: sourceNums)
        }
    }

    private static func isGroundedTldr(_ tldr: String, sourceNums: Set<String>) -> Bool {
        let scrubbed = aggregateCountRegex.stringByReplacingMatches(
            in: tldr,
            range: NSRange(location: 0, length: (tldr as NSString).length),
            withTemplate: " "
        )
        let tldrNums = Set(Eval.canonicalNumbers(scrubbed))
        return tldrNums.isSubset(of: sourceNums)
    }

    private static func mergedSpeakerList(_ primary: [String], _ secondary: [String]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for s in primary + secondary {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
        }
        return out
    }

    public static func verifyNotes(_ notes: MeetingNotesBody, sourceText: String, allowedSpeakers: [String] = []) -> MeetingNotesBody {
        let sourceNums = Set(Eval.canonicalNumbers(sourceText))
        let allSpeakers = mergedSpeakerList(allowedSpeakers, extractSpeakersFromTranscript(sourceText))
        var copy = notes
        copy.pointsByPerson = dedupe(filterHallucinatedItems(copy.pointsByPerson, sourceNums: sourceNums))
        copy.decisions = dedupe(filterHallucinatedItems(copy.decisions, sourceNums: sourceNums))
        let groundedActions = filterHallucinatedItems(copy.actionItems, sourceNums: sourceNums)
        let normalized = allSpeakers.isEmpty ? groundedActions : normalizeActionOwners(groundedActions, allowedSpeakers: allSpeakers)
        copy.actionItems = dedupe(normalized).filter { !actionOwnerAndBody($0).body.isEmpty }
        if copy.tldr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isGroundedTldr(copy.tldr, sourceNums: sourceNums) {
            copy.tldr = copy.pointsByPerson.first ?? copy.decisions.first ?? ""
        }
        return copy
    }

    private static func lexicalTokens(_ text: String) -> (all: Set<String>, wordsOnly: Set<String>, numbers: Set<String>, months: Set<String>) {
        let rawWords = Eval.words(text).map { monthMap[$0] ?? $0 }
        let nums = Set(Eval.canonicalNumbers(text))
        var wordsOnly = Set<String>()
        var months = Set<String>()
        let monthValues = Set(monthMap.values)
        for w in rawWords {
            if monthValues.contains(w) { months.insert(w) }
            if !nums.contains(w) && w.count > 1 && !mergeStopWords.contains(w) && w.first?.isNumber != true {
                wordsOnly.insert(w)
            }
        }
        let all = wordsOnly.union(nums)
        return (all, wordsOnly, nums, months)
    }

    private static func lexicalOverlap(_ a: String, _ b: String) -> Double {
        let tokA = lexicalTokens(a).all
        let tokB = lexicalTokens(b).all
        guard !tokA.isEmpty, !tokB.isEmpty else { return 0 }
        let inter = tokA.intersection(tokB).count
        return Double(inter) / Double(min(tokA.count, tokB.count))
    }

    private static func isSupersededItem(_ candidate: String, by existing: [String], sourceText: String) -> Bool {
        let cTok = lexicalTokens(candidate)
        let hasCueInSource = correctionCueRegex.firstMatch(in: sourceText, range: NSRange(location: 0, length: (sourceText as NSString).length)) != nil
        for item in existing {
            let eTok = lexicalTokens(item)
            if lexicalOverlap(candidate, item) >= 0.55 {
                return true
            }
            if !cTok.numbers.isEmpty && !eTok.numbers.isEmpty && cTok.numbers != eTok.numbers {
                let sharedWords = cTok.wordsOnly.intersection(eTok.wordsOnly)
                let sharedMonths = cTok.months.intersection(eTok.months)
                if !sharedWords.isEmpty {
                    let wordOverlap = Double(sharedWords.count) / Double(min(max(1, cTok.wordsOnly.count), max(1, eTok.wordsOnly.count)))
                    if wordOverlap >= 0.50 || (!sharedMonths.isEmpty && hasCueInSource) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func pruneSupersededDecisions(_ decisions: [String], sourceText: String) -> [String] {
        guard decisions.count > 1 else { return decisions }
        var kept: [String] = []
        for idx in decisions.indices.reversed() {
            let item = decisions[idx]
            if isSupersededItem(item, by: kept, sourceText: sourceText) {
                continue
            }
            kept.insert(item, at: 0)
        }
        return kept
    }

    private static let commitmentRegex = try! NSRegularExpression(
        pattern: "(?i)\\b(?:i will|i'll|i am going to|i'm going to)\\s+([^.?!;\\n]{8,140})"
    )

    private static func isSubstantiveActionClause(_ clause: String) -> Bool {
        let ns = clause as NSString
        let range = NSRange(location: 0, length: ns.length)
        if casualActionRegex.firstMatch(in: clause, range: range) != nil { return false }
        return clause.contains("/") || clause.contains(where: \.isNumber)
            || workActionRegex.firstMatch(in: clause, range: range) != nil
    }

    private static func actionOwnerAndBody(_ item: String) -> (owner: String, body: String) {
        let ns = item as NSString
        if let m = ownerBracketRegex.firstMatch(in: item, range: NSRange(location: 0, length: ns.length)) {
            return (ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines),
                    ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return ("", item)
    }

    private static func recoverSpeakerCommitments(from sourceText: String, into notes: MeetingNotesBody,
                                                  allowedSpeakers: [String]) -> MeetingNotesBody {
        guard !allowedSpeakers.isEmpty else { return notes }
        var copy = notes
        for rawLine in sourceText.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let nsLine = trimmed as NSString
            guard let lm = speakerTurnLineRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)) else { continue }
            let rawSpeaker = nsLine.substring(with: lm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let owner = resolveSpeaker(rawSpeaker, allowed: allowedSpeakers) else { continue }
            let text = nsLine.substring(with: lm.range(at: 2))
            let nsText = text as NSString
            for m in commitmentRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                let clause = nsText.substring(with: m.range(at: 1))
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:")))
                guard isSubstantiveActionClause(clause) else { continue }
                let formattedClause = clause.prefix(1).uppercased() + clause.dropFirst()
                let ownerActions = copy.actionItems.filter {
                    actionOwnerAndBody($0).owner.caseInsensitiveCompare(owner) == .orderedSame
                }
                let alreadyCovered = ownerActions.contains { existing in
                    let body = actionOwnerAndBody(existing).body
                    return lexicalOverlap(body, formattedClause) >= 0.45
                }
                if !alreadyCovered && copy.actionItems.count < maxFinalActions {
                    copy.actionItems.append("[\(owner)] → \(formattedClause)")
                }
            }
        }
        return copy
    }

    private static func dedupeSameOwnerActions(_ items: [String]) -> [String] {
        var kept: [String] = []
        for raw in dedupe(items) {
            let cur = actionOwnerAndBody(raw)
            guard !cur.body.isEmpty else { continue }
            if !cur.owner.isEmpty,
               let matchIdx = kept.firstIndex(where: { existing in
                   let ex = actionOwnerAndBody(existing)
                   return ex.owner.caseInsensitiveCompare(cur.owner) == .orderedSame && lexicalOverlap(ex.body, cur.body) >= 0.65
               }) {
                let curTokCount = Eval.canonicalNumbers(cur.body).count + (cur.body.contains("/") ? 2 : 0)
                let exBody = actionOwnerAndBody(kept[matchIdx]).body
                let exTokCount = Eval.canonicalNumbers(exBody).count + (exBody.contains("/") ? 2 : 0)
                if curTokCount > exTokCount || (curTokCount == exTokCount && raw.count > kept[matchIdx].count) {
                    kept[matchIdx] = raw
                }
                continue
            }
            kept.append(raw)
        }
        return kept
    }

    public static func verifyMergePreservation(chunks: [MeetingNotesBody], merged: MeetingNotesBody,
                                               sourceText: String, allowedSpeakers: [String] = []) -> MeetingNotesBody {
        let allSpeakers = mergedSpeakerList(allowedSpeakers, extractSpeakersFromTranscript(sourceText))
        var result = verifyNotes(merged, sourceText: sourceText, allowedSpeakers: allSpeakers)
        let sourceNums = Set(Eval.canonicalNumbers(sourceText))
        result.decisions = pruneSupersededDecisions(result.decisions, sourceText: sourceText)

        for (cIdx, chunk) in chunks.enumerated() {
            let laterChunks = Array(chunks.dropFirst(cIdx + 1))
            let laterDecisions = laterChunks.flatMap(\.decisions)
            let laterActions = laterChunks.flatMap(\.actionItems)

            for d in filterHallucinatedItems(chunk.decisions, sourceNums: sourceNums) {
                let trimmed = d.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if isSupersededItem(trimmed, by: result.decisions + laterDecisions, sourceText: sourceText) { continue }
                if result.decisions.count < maxFinalDecisions {
                    result.decisions.append(trimmed)
                }
            }

            let groundedActions = filterHallucinatedItems(chunk.actionItems, sourceNums: sourceNums)
            let normalizedActions = allSpeakers.isEmpty ? groundedActions : normalizeActionOwners(groundedActions, allowedSpeakers: allSpeakers)
            for a in normalizedActions {
                let trimmed = a.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if isSupersededItem(trimmed, by: result.actionItems + laterActions, sourceText: sourceText) { continue }
                if result.actionItems.count < maxFinalActions {
                    result.actionItems.append(trimmed)
                }
            }

            for p in filterHallucinatedItems(chunk.pointsByPerson, sourceNums: sourceNums) {
                let trimmed = p.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if isSupersededItem(trimmed, by: result.pointsByPerson, sourceText: sourceText) { continue }
                if result.pointsByPerson.count < maxFinalPoints {
                    result.pointsByPerson.append(trimmed)
                }
            }
        }
        result = recoverSpeakerCommitments(from: sourceText, into: result, allowedSpeakers: allSpeakers)
        return capFinal(result)
    }

    private static func capChunk(_ notes: MeetingNotesBody) -> MeetingNotesBody {
        var copy = notes
        copy.pointsByPerson = Array(dedupe(copy.pointsByPerson).prefix(maxChunkPoints))
        copy.decisions = Array(dedupe(copy.decisions).prefix(maxChunkDecisions))
        copy.actionItems = Array(dedupe(copy.actionItems).prefix(maxChunkActions))
        return copy
    }

    private static func capFinal(_ notes: MeetingNotesBody) -> MeetingNotesBody {
        var copy = notes
        copy.pointsByPerson = Array(dedupe(copy.pointsByPerson).prefix(maxFinalPoints))
        copy.decisions = Array(dedupe(copy.decisions).prefix(maxFinalDecisions))
        copy.actionItems = Array(dedupeSameOwnerActions(copy.actionItems).prefix(maxFinalActions))
        return copy
    }

    private static func extractNewTranscriptSection(_ chunk: String) -> String {
        if let r = chunk.range(of: "\n\n[New transcript]\n") {
            return String(chunk[r.upperBound...])
        }
        if let r = chunk.range(of: "[New transcript]\n") {
            return String(chunk[r.upperBound...])
        }
        return chunk
    }

    private static func extractiveFallback(fromNewTranscriptLines lines: [String], allowedSpeakers: [String]) -> MeetingNotesBody {
        var points: [String] = []
        var decisions: [String] = []
        var actions: [String] = []
        var firstSubstantive = ""

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var who = "Speaker"
            var text = trimmed
            if let r = trimmed.range(of: "^\\[\\d{1,2}:\\d{2}(?::\\d{2})?\\]\\s+", options: .regularExpression) {
                let rest = String(trimmed[r.upperBound...])
                if let colon = rest.range(of: ": ") {
                    who = String(rest[..<colon.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    text = String(rest[colon.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    text = rest
                }
            }
            guard !text.isEmpty else { continue }
            let low = text.lowercased()
            let hasWorkSignal = text.contains("/") || text.contains(where: \.isNumber)
                || ["api", "schema", "webhook", "timeout", "latency", "error", "bug", "test", "deploy",
                    "release", "ship", "decision", "agreed", "freeze", "deadline", "fix", "update", "send"].contains(where: { low.contains($0) })
            if firstSubstantive.isEmpty && hasWorkSignal { firstSubstantive = text }
            if hasWorkSignal && points.count < maxChunkPoints {
                points.append("\(who): \(text)")
            }
            if ["agreed", "decided", "decision", "ship ", "freeze", "deadline", "move ", "push "].contains(where: { low.contains($0) })
                && decisions.count < maxChunkDecisions {
                decisions.append(text)
            }
            if ["i will ", "i'll ", "will fix", "will raise", "will send", "will update", "will check", "need to "].contains(where: { low.contains($0) })
                && actions.count < maxChunkActions {
                let owner = resolveSpeaker(who, allowed: allowedSpeakers) ?? who
                actions.append("[\(owner)] → \(text)")
            }
        }
        if points.isEmpty {
            for rawLine in lines.prefix(maxChunkPoints) {
                let rest = rawLine.replacingOccurrences(of: "^\\[\\d{1,2}:\\d{2}(?::\\d{2})?\\]\\s+", with: "", options: .regularExpression)
                if !rest.isEmpty { points.append(rest) }
            }
        }
        let tldr = firstSubstantive.isEmpty ? (points.first ?? "") : firstSubstantive
        return verifyNotes(
            MeetingNotesBody(tldr: tldr, pointsByPerson: points, decisions: decisions, actionItems: actions),
            sourceText: lines.joined(separator: "\n"),
            allowedSpeakers: allowedSpeakers
        )
    }

    private static func summarizeChunkWithFallback(chunk: String, index: Int, total: Int, priorTopic: String?,
                                                   metadata: MeetingNoteMetadata, model: SystemLanguageModel,
                                                   schema: GenerationSchema) async -> MeetingNotesBody {
        let newText = extractNewTranscriptSection(chunk)
        let topicHint = (priorTopic?.isEmpty == false) ? "Ongoing topic: \(priorTopic!)\n" : ""
        let prompt = "Chunk \(index + 1)/\(total) (\(metadata.appName)):\n\(topicHint)\(chunk)"
        if let part = await generateStructured(model: model, instructions: chunkInstructions, prompt: prompt, schema: schema, maxResponseTokens: 1024) {
            return capChunk(verifyNotes(part, sourceText: newText, allowedSpeakers: metadata.speakers))
        }

        let newLines = newText.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard newLines.count >= 2 else {
            return capChunk(extractiveFallback(fromNewTranscriptLines: newLines, allowedSpeakers: metadata.speakers))
        }

        let mid = newLines.count / 2
        let leftLines = Array(newLines[..<mid])
        let rightLines = Array(newLines[mid...])
        let leftText = leftLines.joined(separator: "\n")
        let rightText = rightLines.joined(separator: "\n")

        let leftPrompt = "Chunk \(index + 1)a/\(total) (\(metadata.appName)):\n\(topicHint)[New transcript]\n\(leftText)"
        let leftPart: MeetingNotesBody = if let p = await generateStructured(model: model, instructions: chunkInstructions, prompt: leftPrompt, schema: schema, maxResponseTokens: 1024) {
            verifyNotes(p, sourceText: leftText, allowedSpeakers: metadata.speakers)
        } else {
            extractiveFallback(fromNewTranscriptLines: leftLines, allowedSpeakers: metadata.speakers)
        }

        let bridge = leftLines.last.map { "[Prior context overlap]\n\($0)\n\n" } ?? ""
        let rightPrompt = "Chunk \(index + 1)b/\(total) (\(metadata.appName)):\n\(bridge)[New transcript]\n\(rightText)"
        let rightPart: MeetingNotesBody = if let p = await generateStructured(model: model, instructions: chunkInstructions, prompt: rightPrompt, schema: schema, maxResponseTokens: 1024) {
            verifyNotes(p, sourceText: rightText, allowedSpeakers: metadata.speakers)
        } else {
            extractiveFallback(fromNewTranscriptLines: rightLines, allowedSpeakers: metadata.speakers)
        }

        let combined = MeetingNotesBody(
            tldr: [leftPart.tldr, rightPart.tldr].filter { !$0.isEmpty }.joined(separator: " "),
            pointsByPerson: leftPart.pointsByPerson + rightPart.pointsByPerson,
            decisions: leftPart.decisions + rightPart.decisions,
            actionItems: leftPart.actionItems + rightPart.actionItems,
            currentTopic: rightPart.currentTopic ?? leftPart.currentTopic
        )
        return capChunk(verifyNotes(combined, sourceText: newText, allowedSpeakers: metadata.speakers))
    }

    private static func dedupe(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmedBase = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = trimmedBase as NSString
            let trimmed = leadingBulletRegex.stringByReplacingMatches(in: trimmedBase, range: NSRange(location: 0, length: ns.length), withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            out.append(trimmed)
        }
        return out
    }

    /// Hierarchical tree-merge so long meetings never silently drop later chunks when exceeding contextSize.
    private static func treeMerge(parts: [MeetingNotesBody], model: SystemLanguageModel, schema: GenerationSchema) async -> MeetingNotesBody? {
        guard !parts.isEmpty else { return nil }
        if parts.count == 1 { return parts[0] }
        let maxMergeTok = max(1200, model.contextSize - 1400)
        var round = parts
        for _ in 0..<4 where round.count > 1 {
            var batches: [[MeetingNotesBody]] = []
            var curBatch: [MeetingNotesBody] = []
            for p in round {
                let block = (curBatch + [p]).enumerated().map { idx, c in
                    "Part \(idx + 1): \(c.tldr)\nPoints: \(c.pointsByPerson.joined(separator: "; "))\nDecisions: \(c.decisions.joined(separator: "; "))\nActions: \(c.actionItems.joined(separator: "; "))"
                }.joined(separator: "\n\n")
                if !curBatch.isEmpty {
                    let tok = await countTokens(block, model: model)
                    if tok > maxMergeTok {
                        batches.append(curBatch)
                        curBatch = [p]
                        continue
                    }
                }
                curBatch.append(p)
            }
            if !curBatch.isEmpty { batches.append(curBatch) }

            var nextRound: [MeetingNotesBody] = []
            for batch in batches {
                if batch.count == 1 { nextRound.append(batch[0]); continue }
                let text = batch.enumerated().map { idx, c in
                    "Part \(idx + 1): \(c.tldr)\nPoints: \(c.pointsByPerson.joined(separator: "; "))\nDecisions: \(c.decisions.joined(separator: "; "))\nActions: \(c.actionItems.joined(separator: "; "))"
                }.joined(separator: "\n\n")
                let merged = await generateStructured(model: model, instructions: mergeInstructions,
                                                      prompt: "Combine into cohesive final meeting notes:\n\n\(text)",
                                                      schema: schema, maxResponseTokens: 1536)
                    ?? MeetingNotesBody(
                        tldr: batch.map(\.tldr).filter { !$0.isEmpty }.joined(separator: " "),
                        pointsByPerson: batch.flatMap(\.pointsByPerson),
                        decisions: batch.flatMap(\.decisions),
                        actionItems: batch.flatMap(\.actionItems)
                    )
                nextRound.append(merged)
            }
            round = nextRound
        }
        return round.first
    }

    /// Generates clean YAML Markdown notes using overlapping FoundationModels chunks, always preserving full verbatim transcript.
    public static func summarizeToMarkdown(segments: [TimedSegment], metadata: MeetingNoteMetadata,
                                           useAI: Bool = true) async -> String {
        let lines = MeetingTranscriber.renderSummarizerLines(segments)
        let rawArchiveText = renderTranscriptLines(segments).joined(separator: "\n")
        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        guard useAI, case .available = model.availability, !lines.isEmpty,
              let chunkSchema = try? notesSchema(name: "MeetingNotesChunk", includeTopic: true),
              let mergeSchema = try? notesSchema(name: "MeetingNotesMerged", includeTopic: false) else {
            return buildMarkdownDocument(metadata: metadata, notes: fallbackNotes(from: segments, metadata: metadata), segments: segments)
        }

        let chunks = await chunkTranscriptLines(lines, maxTokens: 1050, overlapLines: 2, model: model)
        var chunkSummaries: [MeetingNotesBody] = []
        var priorTopic: String?
        for (idx, chunk) in chunks.enumerated() {
            let part = await summarizeChunkWithFallback(
                chunk: chunk,
                index: idx,
                total: chunks.count,
                priorTopic: priorTopic,
                metadata: metadata,
                model: model,
                schema: chunkSchema
            )
            chunkSummaries.append(part)
            if let topic = part.currentTopic?.trimmingCharacters(in: .whitespacesAndNewlines), !topic.isEmpty {
                priorTopic = topic
            }
        }

        guard !chunkSummaries.isEmpty,
              let merged = await treeMerge(parts: chunkSummaries, model: model, schema: mergeSchema) else {
            return buildMarkdownDocument(metadata: metadata, notes: fallbackNotes(from: segments, metadata: metadata), segments: segments)
        }

        let verified = verifyNotes(merged, sourceText: rawArchiveText, allowedSpeakers: metadata.speakers)
        var finalNotes = verifyMergePreservation(chunks: chunkSummaries, merged: verified, sourceText: rawArchiveText, allowedSpeakers: metadata.speakers)
        if finalNotes.tldr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalNotes.tldr = fallbackNotes(from: segments, metadata: metadata).tldr
        }
        return buildMarkdownDocument(metadata: metadata, notes: finalNotes, segments: segments)
    }

    public static var archiveDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/MiniMeetings", isDirectory: true)
    }

    /// Writes finished meeting notes as `YYYY-MM-DD-HHmm-<slug>.md`, avoiding filename collisions.
    public static func saveMarkdownNote(_ markdown: String, metadata: MeetingNoteMetadata,
                                        to directory: URL? = nil) throws -> URL {
        let dir = directory ?? archiveDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd-HHmm"
        let stamp = df.string(from: metadata.date)
        let rawSlug = metadata.mode == .inPerson ? "in-person" : metadata.appName.lowercased()
        let slug = rawSlug.replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let baseName = "\(stamp)-\(slug.isEmpty ? "meeting" : slug)"
        var target = dir.appendingPathComponent("\(baseName).md")
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent("\(baseName)-\(n).md")
            n += 1
        }
        try markdown.write(to: target, atomically: true, encoding: .utf8)
        return target
    }

    public static func fallbackNotes(from segments: [TimedSegment], metadata: MeetingNoteMetadata) -> MeetingNotesBody {
        let mins = max(1, Int((metadata.durationSeconds / 60.0).rounded()))
        let tldr = segments.isEmpty
            ? "No speech was captured during this \(mins)-minute \(metadata.appName) session."
            : "Captured \(segments.count) transcript turns over ~\(mins) min in \(metadata.appName) (AI summary unavailable)."
        var bySpeaker: [String: String] = [:]
        for seg in segments where !seg.text.isEmpty {
            let who = seg.speaker.isEmpty ? "Speaker" : seg.speaker
            if bySpeaker[who] == nil { bySpeaker[who] = seg.text }
        }
        let points = bySpeaker.map { "\($0.key): \($0.value)" }.sorted()
        return MeetingNotesBody(tldr: tldr, pointsByPerson: points, decisions: [], actionItems: [])
    }

    public static func buildMarkdownDocument(metadata: MeetingNoteMetadata, notes: MeetingNotesBody, segments: [TimedSegment]) -> String {
        let iso = ISO8601DateFormatter()
        let dateStr = iso.string(from: metadata.date)
        let durMin = max(1, Int((metadata.durationSeconds / 60.0).rounded()))
        let safeApp = yamlQuoted(metadata.appName)
        let speakerList = metadata.speakers.map { yamlQuoted($0) }.joined(separator: ", ")
        let uniquePoints = dedupe(notes.pointsByPerson)
        let uniqueDecisions = dedupe(notes.decisions)
        let uniqueActions = dedupe(notes.actionItems).compactMap { rawAct -> String? in
            let ns = rawAct as NSString
            let clean = checklistPrefixRegex.stringByReplacingMatches(in: rawAct, range: NSRange(location: 0, length: ns.length), withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return actionOwnerAndBody(clean).body.isEmpty ? nil : clean
        }

        var out: [String] = []
        out.append("---")
        out.append("date: \(dateStr)")
        out.append("duration: \(durMin)m")
        out.append("app: \(safeApp)")
        out.append("mode: \(metadata.mode.rawValue)")
        out.append("speakers: [\(speakerList)]")
        out.append("actions: \(uniqueActions.count)")
        out.append("---")
        out.append("")
        out.append("# Meeting Notes — \(metadata.appName) (\(durMin)m)")
        out.append("")
        out.append("## TL;DR Summary")
        out.append(notes.tldr.trimmingCharacters(in: .whitespacesAndNewlines))
        out.append("")
        out.append("## Points by Person")
        if uniquePoints.isEmpty {
            out.append("- None recorded.")
        } else {
            for pt in uniquePoints { out.append("- \(pt)") }
        }
        out.append("")
        out.append("## Decisions")
        if uniqueDecisions.isEmpty {
            out.append("- None explicitly recorded.")
        } else {
            for d in uniqueDecisions { out.append("- \(d)") }
        }
        out.append("")
        out.append("## Action Items")
        if uniqueActions.isEmpty {
            out.append("- None recorded.")
        } else {
            for clean in uniqueActions {
                out.append("- [ ] \(clean)")
            }
        }
        out.append("")
        out.append("---")
        out.append("")
        out.append("## Transcript")
        let lines = renderTranscriptLines(segments)
        if lines.isEmpty {
            out.append("_No speech transcribed._")
        } else {
            out.append(contentsOf: lines)
        }
        out.append("")
        return out.joined(separator: "\n")
    }

    private static func yamlQuoted(_ s: String) -> String {
        let trimmed = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reserved: Set<String> = ["true", "false", "yes", "no", "on", "off", "null", ""]
        let needsQuote = reserved.contains(trimmed.lowercased())
            || trimmed.first.map({ "-*&!'>|@`".contains($0) }) == true
            || trimmed.contains(where: { ":#[]{},".contains($0) })
        return needsQuote ? "\"\(trimmed)\"" : trimmed
    }
}
