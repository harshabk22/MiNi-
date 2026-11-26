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

    /// Splits a single time-indexed SpeechTranscriber result into pause-delimited segments.
    public static func extractTimedSegments(from result: SpeechTranscriber.Result,
                                            pauseThreshold: TimeInterval = 0.45,
                                            trackSpeaker: String = "") -> [TimedSegment] {
        let alts = SpeechEngine.mergeAlternatives(result.alternatives.map { String($0.characters) },
                                                primary: String(result.text.characters), limit: 3)
        let fallbackRange = finiteRange(result.range.start, result.range.end) ?? (0, 0)
        var pieces: [(start: TimeInterval, end: TimeInterval, text: String)] = []
        for run in result.text.runs {
            let chunk = String(result.text[run.range].characters)
            guard !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let tr = run.audioTimeRange, let fin = finiteRange(tr.start, tr.end) {
                pieces.append((fin.0, fin.1, chunk))
            } else {
                pieces.append((fallbackRange.0, fallbackRange.1, chunk))
            }
        }
        guard !pieces.isEmpty else {
            let clean = cleanSpacing(String(result.text.characters))
            guard !clean.isEmpty else { return [] }
            return [TimedSegment(start: fallbackRange.0, end: fallbackRange.1,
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

    /// Ask macOS to release retained offline speech assets after batch meeting transcription finishes.
    public static func releaseModels() async {
        await SpeechModels.endRetention()
    }
}
