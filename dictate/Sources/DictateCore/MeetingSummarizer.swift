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

    public init(tldr: String, pointsByPerson: [String], decisions: [String], actionItems: [String]) {
        self.tldr = tldr
        self.pointsByPerson = pointsByPerson
        self.decisions = decisions
        self.actionItems = actionItems
    }
}

/// Chunked Apple FoundationModels (8,192-token) meeting summarizer using Guided JSON (zero external models).
public enum MeetingSummarizer {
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

    private static func splitOversizedLine(_ line: String, maxTokens: Int, measure: (String) async -> Int) async -> [String] {
        if await measure(line) <= maxTokens { return [line] }
        let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var out: [String] = []
        var cur: [String] = []
        for w in words {
            let candidate = (cur + [w]).joined(separator: " ")
            if !cur.isEmpty {
                let tok = await measure(candidate)
                if tok > maxTokens {
                    out.append(cur.joined(separator: " "))
                    cur = [w]
                    continue
                }
            }
            cur.append(w)
        }
        if !cur.isEmpty { out.append(cur.joined(separator: " ")) }
        return out
    }

    public static func chunkTranscriptLines(_ lines: [String], maxTokens: Int = 3500, model: SystemLanguageModel) async -> [String] {
        let budget = min(maxTokens, max(1200, model.contextSize / 2 - 500))
        var expanded: [String] = []
        for line in lines {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            expanded.append(contentsOf: await splitOversizedLine(clean, maxTokens: budget) { await countTokens($0, model: model) })
        }
        var chunks: [String] = []
        var cur: [String] = []
        var curTok = 0
        for line in expanded {
            let tok = await countTokens(line, model: model)
            if !cur.isEmpty && curTok + tok > budget {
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

    private static func notesSchema(name: String = "MeetingNotes") throws -> GenerationSchema {
        let strArr = DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self))
        let root = DynamicGenerationSchema(
            name: name,
            properties: [
                DynamicGenerationSchema.Property(name: "tldr", description: "1 to 2 concise sentences summarizing the meeting.", schema: DynamicGenerationSchema(type: String.self)),
                DynamicGenerationSchema.Property(name: "pointsByPerson", description: "Key points prefixed by speaker name, e.g. 'Priya: ...'", schema: strArr),
                DynamicGenerationSchema.Property(name: "decisions", description: "Concrete decisions made, or empty if none.", schema: strArr),
                DynamicGenerationSchema.Property(name: "actionItems", description: "Follow-up tasks formatted as '[Owner] → Task', or empty if none.", schema: strArr),
            ]
        )
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static let chunkInstructions = """
        Summarize a meeting transcript chunk accurately using ONLY facts, numbers, and names present in the text.
        Keep tldr to 1-2 crisp sentences. Format pointsByPerson as "Name: point" and actionItems as "[Owner] → Task".
        Never invent people, numbers, dates, or action items.
        """

    private static let mergeInstructions = """
        Merge partial meeting note summaries into one clean final summary without duplicating points or losing any decision,
        action owner, or number. Format pointsByPerson as "Name: point" and actionItems as "[Owner] → Task".
        """

    private static func generateStructured(model: SystemLanguageModel, instructions: String,
                                           prompt: String, schema: GenerationSchema,
                                           timeout: Double = 15.0) async -> MeetingNotesBody? {
        let session = LanguageModelSession(model: model, instructions: instructions)
        let opts = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 1024)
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

    /// Filter out hallucinated numbers not grounded in the source chunk/transcript.
    static func filterHallucinatedItems(_ items: [String], sourceNums: Set<String>) -> [String] {
        items.filter { item in
            let itemNums = Set(Eval.words(item).filter { $0.first?.isNumber == true })
            return itemNums.isSubset(of: sourceNums)
        }
    }

    private static func verifyNotes(_ notes: MeetingNotesBody, sourceText: String) -> MeetingNotesBody {
        let sourceNums = Set(Eval.words(sourceText).filter { $0.first?.isNumber == true })
        var copy = notes
        copy.pointsByPerson = dedupe(filterHallucinatedItems(copy.pointsByPerson, sourceNums: sourceNums))
        copy.decisions = dedupe(filterHallucinatedItems(copy.decisions, sourceNums: sourceNums))
        copy.actionItems = dedupe(filterHallucinatedItems(copy.actionItems, sourceNums: sourceNums))
        let tldrNums = Set(Eval.words(copy.tldr).filter { $0.first?.isNumber == true })
        if !tldrNums.isSubset(of: sourceNums) {
            copy.tldr = copy.pointsByPerson.first ?? ""
        }
        return copy
    }

    private static func dedupe(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^[-*•]\\s*", with: "", options: .regularExpression)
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
                                                      prompt: "Combine into cohesive final meeting notes:\n\n\(text)", schema: schema)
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

    /// Generates clean YAML Markdown notes using chunked FoundationModels, always preserving full transcript.
    public static func summarizeToMarkdown(segments: [TimedSegment], metadata: MeetingNoteMetadata,
                                           useAI: Bool = true) async -> String {
        let lines = renderTranscriptLines(segments)
        let fullText = lines.joined(separator: "\n")
        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        guard useAI, case .available = model.availability, !lines.isEmpty,
              let schema = try? notesSchema() else {
            return buildMarkdownDocument(metadata: metadata, notes: fallbackNotes(from: segments, metadata: metadata), segments: segments)
        }

        let chunks = await chunkTranscriptLines(lines, maxTokens: 3500, model: model)
        var chunkSummaries: [MeetingNotesBody] = []
        for (idx, chunk) in chunks.enumerated() {
            let prompt = "Chunk \(idx + 1)/\(chunks.count) (\(metadata.appName)):\n\(chunk)"
            if let part = await generateStructured(model: model, instructions: chunkInstructions, prompt: prompt, schema: schema) {
                chunkSummaries.append(verifyNotes(part, sourceText: chunk))
            }
        }

        guard !chunkSummaries.isEmpty,
              let merged = await treeMerge(parts: chunkSummaries, model: model, schema: schema) else {
            return buildMarkdownDocument(metadata: metadata, notes: fallbackNotes(from: segments, metadata: metadata), segments: segments)
        }

        var finalNotes = verifyNotes(merged, sourceText: fullText)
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

        var out: [String] = []
        out.append("---")
        out.append("date: \(dateStr)")
        out.append("duration: \(durMin)m")
        out.append("app: \(safeApp)")
        out.append("mode: \(metadata.mode.rawValue)")
        out.append("speakers: [\(speakerList)]")
        out.append("actions: \(notes.actionItems.count)")
        out.append("---")
        out.append("")
        out.append("# Meeting Notes — \(metadata.appName) (\(durMin)m)")
        out.append("")
        out.append("## TL;DR Summary")
        out.append(notes.tldr.trimmingCharacters(in: .whitespacesAndNewlines))
        out.append("")
        out.append("## Points by Person")
        if notes.pointsByPerson.isEmpty {
            out.append("- None recorded.")
        } else {
            for pt in dedupe(notes.pointsByPerson) { out.append("- \(pt)") }
        }
        out.append("")
        out.append("## Decisions")
        if notes.decisions.isEmpty {
            out.append("- None explicitly recorded.")
        } else {
            for d in dedupe(notes.decisions) { out.append("- \(d)") }
        }
        out.append("")
        out.append("## Action Items")
        if notes.actionItems.isEmpty {
            out.append("- None recorded.")
        } else {
            for rawAct in dedupe(notes.actionItems) {
                let clean = rawAct.replacingOccurrences(of: "^\\[[ xX]?\\]\\s*", with: "", options: .regularExpression)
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
