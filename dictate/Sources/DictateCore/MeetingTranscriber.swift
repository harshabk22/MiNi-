@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

public struct TimedSegment: Equatable, Sendable, Codable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String
    public let alternatives: [String]
    public var speaker: String
    public let lowConfidence: [String]

    public init(start: TimeInterval, end: TimeInterval, text: String, alternatives: [String] = [],
                speaker: String = "", lowConfidence: [String] = []) {
        self.start = start
        self.end = end
        self.text = text
        self.alternatives = alternatives
        self.speaker = speaker
        self.lowConfidence = lowConfidence
    }

    enum CodingKeys: String, CodingKey {
        case start, end, text, alternatives, speaker, lowConfidence
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decode(TimeInterval.self, forKey: .start)
        end = try c.decode(TimeInterval.self, forKey: .end)
        text = try c.decode(String.self, forKey: .text)
        alternatives = try c.decodeIfPresent([String].self, forKey: .alternatives) ?? []
        speaker = try c.decodeIfPresent(String.self, forKey: .speaker) ?? ""
        lowConfidence = try c.decodeIfPresent([String].self, forKey: .lowConfidence) ?? []
    }
}

/// Post-call offline transcriber built on Apple's OS-managed SpeechTranscriber (zero app RAM).
public enum MeetingTranscriber {
    public static func cleanSpacing(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func resolveMeetingLocale() async -> Locale {
        let installed = await SpeechTranscriber.installedLocales
        if let override = UserDefaults.standard.string(forKey: "meetingLocale"), !override.isEmpty {
            let loc = Locale(identifier: override)
            if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: loc),
               installed.contains(supported) {
                return supported
            }
        }
        let regionCode = Locale.current.region?.identifier
        if let regionCode,
           let regional = installed.first(where: { $0.region?.identifier == regionCode && $0.language.languageCode?.identifier == "en" }) {
            return regional
        }
        if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: SpeechEngine.locale),
           installed.contains(supported) {
            return supported
        }
        return installed.first ?? SpeechEngine.locale
    }

    private static func finiteRange(_ start: CMTime, _ end: CMTime) -> (TimeInterval, TimeInterval)? {
        let s = start.seconds, e = end.seconds
        guard s.isFinite, e.isFinite, s >= 0 else { return nil }
        return (s, max(s, e))
    }

    /// Splits a single time-indexed SpeechTranscriber result into pause-delimited segments with low-confidence tokens.
    public static func extractTimedSegments(from result: SpeechTranscriber.Result,
                                            pauseThreshold: TimeInterval = 0.45,
                                            trackSpeaker: String = "") -> [TimedSegment] {
        let alts = SpeechEngine.mergeAlternatives(result.alternatives.map { String($0.characters) },
                                                primary: String(result.text.characters), limit: 3)
        let fallbackRange = finiteRange(result.range.start, result.range.end) ?? (0, 0)
        var pieces: [(start: TimeInterval, end: TimeInterval, text: String, confidence: Double?)] = []
        for run in result.text.runs {
            let chunk = String(result.text[run.range].characters)
            guard !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let conf = run.transcriptionConfidence
            if let tr = run.audioTimeRange, let fin = finiteRange(tr.start, tr.end) {
                pieces.append((fin.0, fin.1, chunk, conf))
            } else {
                pieces.append((fallbackRange.0, fallbackRange.1, chunk, conf))
            }
        }
        guard !pieces.isEmpty else {
            let clean = cleanSpacing(String(result.text.characters))
            guard !clean.isEmpty else { return [] }
            let runs = result.text.runs.map { (String(result.text[$0.range].characters), $0.transcriptionConfidence) }
            return [TimedSegment(start: fallbackRange.0, end: fallbackRange.1,
                                 text: clean, alternatives: alts, speaker: trackSpeaker,
                                 lowConfidence: SpeechEngine.extractLowConfidenceWords(runs: runs))]
        }

        var grouped: [TimedSegment] = []
        var curStart = pieces[0].start
        var curEnd = pieces[0].end
        var curText = pieces[0].text
        var curRuns: [(String, Double?)] = [(pieces[0].text, pieces[0].confidence)]
        for p in pieces.dropFirst() {
            if p.start - curEnd >= pauseThreshold {
                let cleaned = cleanSpacing(curText)
                if !cleaned.isEmpty {
                    grouped.append(TimedSegment(start: curStart, end: max(curStart, curEnd),
                                                text: cleaned, alternatives: alts, speaker: trackSpeaker,
                                                lowConfidence: SpeechEngine.extractLowConfidenceWords(runs: curRuns)))
                }
                curStart = p.start
                curEnd = p.end
                curText = p.text
                curRuns = [(p.text, p.confidence)]
            } else {
                curEnd = max(curEnd, p.end)
                curText = SpeechEngine.join(curText, p.text)
                curRuns.append((p.text, p.confidence))
            }
        }
        let tail = cleanSpacing(curText)
        if !tail.isEmpty {
            grouped.append(TimedSegment(start: curStart, end: max(curStart, curEnd),
                                        text: tail, alternatives: alts, speaker: trackSpeaker,
                                        lowConfidence: SpeechEngine.extractLowConfidenceWords(runs: curRuns)))
        }
        return grouped
    }

    /// Transcribes a recorded `.caf` / `.wav` track offline sequentially and releases model retention promptly.
    public static func transcribeFile(_ url: URL, trackSpeaker: String, locale: Locale? = nil,
                                      vocab: [String] = [], pauseThreshold: TimeInterval = 0.45) async throws -> [TimedSegment] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }

        let loc: Locale
        if let locale { loc = locale } else { loc = await resolveMeetingLocale() }
        var preset = SpeechTranscriber.Preset.timeIndexedTranscriptionWithAlternatives
        preset.attributeOptions.insert(.transcriptionConfidence)
        let transcriber = SpeechTranscriber(locale: loc, preset: preset)
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: false)
        let modules: [any SpeechModule] = [transcriber, detector]
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        let analyzer = SpeechAnalyzer(modules: modules, options: options)
        let hints = Vocabulary.spellingHints(from: vocab)
        if !hints.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = hints
            try await analyzer.setContext(ctx)
        }
        var format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: file.processingFormat)
        if format == nil {
            format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules)
        }
        if let format {
            try? await analyzer.prepareToAnalyze(in: format)
        }

        let collectorTask = Task<[TimedSegment], Error> {
            var all: [TimedSegment] = []
            for try await res in transcriber.results where res.isFinal {
                all.append(contentsOf: extractTimedSegments(from: res, pauseThreshold: pauseThreshold, trackSpeaker: trackSpeaker))
            }
            return all
        }

        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collectorTask.value
        } catch {
            await analyzer.cancelAndFinishNow()
            collectorTask.cancel()
            throw error
        }
    }

    private static let tokenRegex = try! NSRegularExpression(pattern: "[A-Za-z0-9']+")

    private static func isKnownEnglishWord(_ word: String) -> Bool {
        let l = word.lowercased()
        if NameFixer.englishWords.contains(l) { return true }
        if l.hasSuffix("ies"), l.count > 4, NameFixer.englishWords.contains(String(l.dropLast(3)) + "y") { return true }
        for suffix in ["ing", "ed", "es", "s"] where l.hasSuffix(suffix) && l.count > suffix.count + 2 {
            let stem = String(l.dropLast(suffix.count))
            if NameFixer.englishWords.contains(stem) || NameFixer.englishWords.contains(stem + "e") { return true }
        }
        return false
    }

    private static func localPhoneticKey(_ word: String) -> String {
        let cleaned = word.replacingOccurrences(of: "(?i)\\bwh", with: "w", options: .regularExpression)
        return NameFixer.phoneticKey(cleaned)
    }

    /// Repairs multi-word/hyphenated vocabulary phrases and low-confidence homophones without touching confident English words.
    private static func repairPhrasesAndHomophones(_ text: String, vocabulary: [String],
                                                   excluding protectedWords: Set<String>,
                                                   lowConfidence: [String]) -> (text: String, protectedTargets: Set<String>) {
        guard !vocabulary.isEmpty, !text.isEmpty else { return (text, []) }
        let ns = text as NSString
        let matches = tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, []) }

        let tokens = matches.map { (text: ns.substring(with: $0.range), range: $0.range) }
        let lowSet = Set(lowConfidence.map { $0.lowercased() })
        let entries: [(raw: String, words: [String], compact: String, key: String)] = vocabulary.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { return nil }
            let eMatches = tokenRegex.matches(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length))
            let words = eMatches.map { (trimmed as NSString).substring(with: $0.range) }
            guard !words.isEmpty else { return nil }
            let compact = words.joined().lowercased()
            return (trimmed, words, compact, localPhoneticKey(compact))
        }.sorted { ($0.raw.count, $0.words.count) > ($1.raw.count, $1.words.count) }
        guard !entries.isEmpty else { return (text, []) }

        struct SpanReplacement {
            let startIdx: Int
            let endIdx: Int
            let range: NSRange
            let replacement: String
            let entryLen: Int
            let wordCountDelta: Int
            let similarity: Double
        }

        var candidates: [SpanReplacement] = []
        for i in 0..<tokens.count {
            let maxK = min(3, tokens.count - i)
            for k in stride(from: maxK, through: 1, by: -1) {
                let j = i + k - 1
                var validGap = true
                var hasHyphen = false
                for m in i..<j {
                    let gStart = tokens[m].range.location + tokens[m].range.length
                    let gLen = tokens[m + 1].range.location - gStart
                    guard gLen >= 0 else { validGap = false; break }
                    let gap = ns.substring(with: NSRange(location: gStart, length: gLen))
                    if !gap.allSatisfy({ $0.isWhitespace || $0 == "-" }) {
                        validGap = false
                        break
                    }
                    if gap.contains("-") { hasHyphen = true }
                }
                guard validGap else { continue }

                let wTokens = (i...j).map { tokens[$0].text }
                if wTokens.contains(where: { protectedWords.contains($0.lowercased()) }) { continue }
                let wCompact = wTokens.joined().lowercased()
                let wKey = localPhoneticKey(wCompact)
                let hasNonEnglish = wTokens.contains { !isKnownEnglishWord($0) }
                let hasLowConf = wTokens.contains { lowSet.contains($0.lowercased()) }

                let spanStart = tokens[i].range.location
                let spanEnd = tokens[j].range.location + tokens[j].range.length
                let spanRange = NSRange(location: spanStart, length: spanEnd - spanStart)
                let rawSlice = ns.substring(with: spanRange)

                for entry in entries {
                    let isExact = (wCompact == entry.compact)
                    if k == 1 && entry.words.count == 1 {
                        guard hasLowConf else { continue }
                        guard wCompact.count >= 4 || !isKnownEnglishWord(wCompact) else { continue }
                        let sim = NameFixer.similarity(entry.compact, wCompact)
                        guard (wKey == entry.key && sim >= 0.65) || sim >= 0.72 else { continue }
                        if rawSlice != entry.raw {
                            candidates.append(SpanReplacement(startIdx: i, endIdx: j, range: spanRange,
                                                              replacement: entry.raw, entryLen: entry.raw.count,
                                                              wordCountDelta: 0, similarity: sim))
                        }
                        break
                    } else {
                        if k == 1 && entry.words.count > 1 && wCompact.count < 6 { continue }
                        if k > entry.words.count && !hasHyphen && entry.words.count >= 2 { continue }
                        if k > 1 && entry.words.count == 1 && !(hasHyphen || wTokens.count <= 2) { continue }
                        guard isExact || hasNonEnglish || hasLowConf || hasHyphen else { continue }
                        let sim = NameFixer.similarity(entry.compact, wCompact)
                        guard (wKey == entry.key && sim >= 0.65) || sim >= 0.72 else { continue }
                        if rawSlice != entry.raw {
                            candidates.append(SpanReplacement(startIdx: i, endIdx: j, range: spanRange,
                                                              replacement: entry.raw, entryLen: entry.raw.count,
                                                              wordCountDelta: abs(k - entry.words.count), similarity: sim))
                        }
                        break
                    }
                }
            }
        }

        guard !candidates.isEmpty else { return (text, []) }
        candidates.sort {
            if $0.entryLen != $1.entryLen { return $0.entryLen > $1.entryLen }
            if $0.wordCountDelta != $1.wordCountDelta { return $0.wordCountDelta < $1.wordCountDelta }
            if $0.similarity != $1.similarity { return $0.similarity > $1.similarity }
            return $0.startIdx < $1.startIdx
        }
        var claimed = IndexSet()
        var chosen: [SpanReplacement] = []
        for c in candidates {
            let idxRange = c.startIdx...c.endIdx
            if idxRange.contains(where: { claimed.contains($0) }) { continue }
            claimed.insert(integersIn: idxRange)
            chosen.append(c)
        }
        var out = text
        var newProtected = Set<String>()
        for c in chosen.sorted(by: { $0.range.location > $1.range.location }) {
            out = (out as NSString).replacingCharacters(in: c.range, with: c.replacement)
            for w in Eval.words(c.replacement) { newProtected.insert(w) }
        }
        return (out, newProtected)
    }

    /// Cleans meeting segments: strips fillers, applies exact user replacements, and repairs vocabulary/low-confidence words.
    public static func cleanSegments(_ segments: [TimedSegment], vocabulary: [String],
                                     replacements: [Vocabulary.Replacement]) -> [TimedSegment] {
        let sortedReps = replacements.sorted { $0.wrong.count > $1.wrong.count }
        let baseProtected = Set(sortedReps.flatMap { Eval.words($0.right) })
        return segments.compactMap { seg in
            var t = cleanSpacing(Rules.removeFillers(seg.text))
            guard t.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
            t = Rules.applyReplacements(t, replacements: sortedReps)
            let (phraseFixed, spanProtected) = repairPhrasesAndHomophones(
                t,
                vocabulary: vocabulary,
                excluding: baseProtected,
                lowConfidence: seg.lowConfidence
            )
            let named = NameFixer.apply(phraseFixed, names: vocabulary, excluding: baseProtected.union(spanProtected))
            let final = cleanSpacing(named.text)
            guard final.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
            return TimedSegment(start: seg.start, end: seg.end, text: final,
                                alternatives: seg.alternatives, speaker: seg.speaker,
                                lowConfidence: seg.lowConfidence)
        }
    }

    private static let backchannels: Set<String> = [
        "um", "uh", "uhm", "erm", "hmm", "mm", "mhm", "mmhmm", "mm hmm", "uh huh",
        "yeah", "yeah yeah", "yep", "yup", "ok", "okay", "ok ok", "okay okay",
        "okay cool", "ok cool", "cool", "right", "right right", "sure",
        "got it", "gotcha", "i see", "makes sense", "sounds good", "alright", "all right",
        "thank you", "thanks", "thanks everyone", "no worries", "no problem",
        "can you hear me", "can everyone hear me", "hello can you hear me",
        "am i muted", "you're muted", "you're on mute", "you are muted", "you are on mute",
        "go ahead", "sorry go ahead", "please go ahead",
        "one second", "one sec", "just a second", "just a sec", "hold on", "hang on",
        "bye", "bye bye"
    ]

    private static func normalizeBackchannel(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "[-—–]", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[.,?!;:\"()\\[\\]]", with: "", options: .regularExpression)
        return cleanSpacing(lowered)
    }

    /// Strips exact whole-utterance backchannels and re-coalesces same-speaker turns separated by < 15s for summarization.
    public static func renderSummarizerLines(_ segments: [TimedSegment]) -> [String] {
        var coalesced: [(start: TimeInterval, end: TimeInterval, who: String, text: String)] = []
        for seg in segments {
            let cleaned = cleanSpacing(Rules.removeFillers(seg.text))
            guard cleaned.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
            guard !backchannels.contains(normalizeBackchannel(cleaned)) else { continue }
            let who = seg.speaker.isEmpty ? "Speaker" : seg.speaker
            if var prev = coalesced.last, prev.who == who, seg.start - prev.end < 15.0 {
                prev.end = max(prev.end, seg.end)
                prev.text = SpeechEngine.join(prev.text, cleaned)
                coalesced[coalesced.count - 1] = prev
            } else {
                coalesced.append((seg.start, seg.end, who, cleaned))
            }
        }
        return coalesced.map { "[\(MeetingSummarizer.formatTimestamp($0.start))] \($0.who): \($0.text)" }
    }

    /// Ask macOS to release retained offline speech assets after batch meeting transcription finishes.
    public static func releaseModels() async {
        await SpeechModels.endRetention()
    }
}
