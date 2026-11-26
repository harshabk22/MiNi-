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

    public init(start: TimeInterval, end: TimeInterval, text: String, alternatives: [String] = [], speaker: String = "") {
        self.start = start
        self.end = end
        self.text = text
        self.alternatives = alternatives
        self.speaker = speaker
    }
}

/// Post-call offline transcriber built on Apple's OS-managed SpeechTranscriber (zero app RAM).
public enum MeetingTranscriber {
    public static func cleanSpacing(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func resolveMeetingLocale() async -> Locale {
        if let override = UserDefaults.standard.string(forKey: "meetingLocale"), !override.isEmpty {
            let loc = Locale(identifier: override)
            if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: loc) { return supported }
        }
        let installed = await SpeechTranscriber.installedLocales
        let regionCode = Locale.current.region?.identifier
        if let regionCode, let regional = installed.first(where: { $0.region?.identifier == regionCode && $0.language.languageCode?.identifier == "en" }) {
            return regional
        }
        return SpeechEngine.locale
    }

    /// Splits a single time-indexed SpeechTranscriber result into pause-delimited segments.
    public static func extractTimedSegments(from result: SpeechTranscriber.Result,
                                            pauseThreshold: TimeInterval = 0.45,
                                            trackSpeaker: String = "") -> [TimedSegment] {
        let alts = SpeechEngine.mergeAlternatives(result.alternatives.map { String($0.characters) },
                                                primary: String(result.text.characters), limit: 3)
        var pieces: [(start: TimeInterval, end: TimeInterval, text: String)] = []
        for run in result.text.runs {
            let chunk = String(result.text[run.range].characters)
            guard !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let tr = run.audioTimeRange {
                pieces.append((tr.start.seconds, tr.end.seconds, chunk))
            } else {
                pieces.append((result.range.start.seconds, result.range.end.seconds, chunk))
            }
        }
        guard !pieces.isEmpty else {
            let clean = cleanSpacing(String(result.text.characters))
            guard !clean.isEmpty else { return [] }
            return [TimedSegment(start: result.range.start.seconds, end: result.range.end.seconds,
                                 text: clean, alternatives: alts, speaker: trackSpeaker)]
        }

        var grouped: [TimedSegment] = []
        var curStart = pieces[0].start
        var curEnd = pieces[0].end
        var curText = pieces[0].text
        for p in pieces.dropFirst() {
            if p.start - curEnd >= pauseThreshold {
                let cleaned = cleanSpacing(curText)
                if !cleaned.isEmpty {
                    grouped.append(TimedSegment(start: curStart, end: max(curStart, curEnd),
                                                text: cleaned, alternatives: alts, speaker: trackSpeaker))
                }
                curStart = p.start
                curEnd = p.end
                curText = p.text
            } else {
                curEnd = max(curEnd, p.end)
                curText = SpeechEngine.join(curText, p.text)
            }
        }
        let tail = cleanSpacing(curText)
        if !tail.isEmpty {
            grouped.append(TimedSegment(start: curStart, end: max(curStart, curEnd),
                                        text: tail, alternatives: alts, speaker: trackSpeaker))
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
        let transcriber = SpeechTranscriber(locale: loc, preset: .timeIndexedTranscriptionWithAlternatives)
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
        let hints = Vocabulary.spellingHints(from: vocab)
        if !hints.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = hints
            try await analyzer.setContext(ctx)
        }

        async let collector: [TimedSegment] = {
            var all: [TimedSegment] = []
            for try await res in transcriber.results where res.isFinal {
                all.append(contentsOf: extractTimedSegments(from: res, pauseThreshold: pauseThreshold, trackSpeaker: trackSpeaker))
            }
            return all
        }()

        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await collector
    }
}
