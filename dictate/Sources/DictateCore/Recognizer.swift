@preconcurrency import AVFoundation
import AudioToolbox
import ObjCGuard
import Foundation
import Speech

private protocol TranscriberResult {
    var isFinal: Bool { get }
    var text: AttributedString { get }
    var alternatives: [AttributedString] { get }
}
extension DictationTranscriber.Result: TranscriberResult {}
extension SpeechTranscriber.Result: TranscriberResult {}

/// Apple's on-device speech-to-text (SpeechAnalyzer). The model is part of macOS; nothing is downloaded by this app.
public enum SpeechEngine {
    public static let locale = Locale(identifier: "en-US")

    /// live: also report partial ("volatile") text while you're still speaking, for the pop-up preview.
    /// Not `.progressiveTranscription`: that preset adds `fastResults`, which Apple documents as less accurate,
    /// and the final text would come from it too. Live partials + full-accuracy finals + N-best alternatives instead.
    static func makeTranscriber(live: Bool = false) -> SpeechTranscriber {
        live ? SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                 reportingOptions: [.volatileResults, .alternativeTranscriptions],
                                 attributeOptions: [.transcriptionConfidence, .audioTimeRange])
             : SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                 reportingOptions: [.alternativeTranscriptions],
                                 attributeOptions: [.transcriptionConfidence, .audioTimeRange])
    }

    /// Keep the speech model lingering in OS memory between dictations so subsequent presses start faster.
    public static func analyzerOptions() -> SpeechAnalyzer.Options {
        SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
    }

    /// Extract unique low-confidence tokens from recognizer runs, trimming whitespace/punctuation and ignoring short noise.
    public static func extractLowConfidenceWords(runs: [(String, Double?)], threshold: Double = 0.78, limit: Int = 6) -> [String] {
        guard limit > 0 else { return [] }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,?!"))
        var seen = Set<String>()
        var out: [String] = []
        for (raw, conf) in runs {
            guard let conf, conf < threshold else { continue }
            let trimmed = raw.trimmingCharacters(in: trimSet)
            guard trimmed.count >= 2, trimmed.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            out.append(trimmed)
            if out.count >= limit { break }
        }
        return out
    }

    /// Preset for Apple's DictationTranscriber with N-best alternatives, confidence scores, and time ranges.
    public static func makeDictationPreset(longForm: Bool = false) -> DictationTranscriber.Preset {
        DictationTranscriber.Preset(
            contentHints: longForm ? [] : [.shortForm],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .alternativeTranscriptions],
            attributeOptions: [.transcriptionConfidence, .audioTimeRange]
        )
    }

    /// Deduplicate N-best alternatives against the primary transcript while keeping helpful capitalization/spelling variants.
    public static func mergeAlternatives(_ candidates: [String], primary: String, limit: Int = 3) -> [String] {
        let primaryTrimmed = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryCaps = primaryTrimmed.filter(\.isUppercase).count
        var seen = Set<String>([primaryTrimmed])
        var out: [String] = []
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            if trimmed.caseInsensitiveCompare(primaryTrimmed) == .orderedSame,
               trimmed.filter(\.isUppercase).count <= primaryCaps { continue }
            out.append(trimmed)
            if out.count >= limit { break }
        }
        return out
    }

    /// Hidden switch for comparing engines on your own voice: `defaults write local.mini.dictate engine dictation`
    /// uses Apple's DictationTranscriber (same models as macOS Dictation); anything else uses SpeechTranscriber.
    public static var useDictation: Bool { UserDefaults.standard.string(forKey: "engine") == "dictation" }

    /// Resolve a supported, installed English locale for DictationTranscriber without throwing on unsupported locales.
    public static func resolvedDictationLocale() async -> Locale {
        var candidates: [Locale] = []
        if Locale.current.language.languageCode?.identifier == "en" {
            candidates.append(Locale.current)
            if let region = Locale.current.region?.identifier {
                candidates.append(Locale(identifier: "en-\(region)"))
            }
        }
        candidates.append(locale)
        let preset = makeDictationPreset(longForm: false)
        for candidate in candidates {
            guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: candidate) else { continue }
            let probe = DictationTranscriber(locale: supported, preset: preset)
            if await AssetInventory.status(forModules: [probe]) == .installed {
                return supported
            }
        }
        return await DictationTranscriber.supportedLocale(equivalentTo: locale) ?? locale
    }

    private static func makeDictationModuleIfInstalled() async -> DictationTranscriber? {
        let resolved = await resolvedDictationLocale()
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: resolved) else { return nil }
        let t = DictationTranscriber(locale: supported, preset: makeDictationPreset(longForm: false))
        guard await AssetInventory.status(forModules: [t]) == .installed else { return nil }
        return t
    }

    private static func confidenceRuns(in text: AttributedString) -> [(String, Double?)] {
        text.runs.map { run in
            (String(text[run.range].characters), run.transcriptionConfidence)
        }
    }

    private static func resultStream<S: AsyncSequence & Sendable>(
        from results: S
    ) -> AsyncThrowingStream<(text: String, isFinal: Bool, alternatives: [String], runs: [(String, Double?)]), Error> where S.Element: TranscriberResult {
        AsyncThrowingStream { c in
            Task {
                do {
                    for try await r in results {
                        let runs = r.isFinal ? confidenceRuns(in: r.text) : []
                        c.yield((String(r.text.characters), r.isFinal, r.alternatives.map { String($0.characters) }, runs))
                    }
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
        }
    }

    /// The live recognizer module and its results as (text, isFinal, alternatives, confidenceRuns), for whichever engine is selected.
    /// Falls back to SpeechTranscriber if the dictation model isn't installed (never downloads anything).
    static func liveModule() async -> (any SpeechModule, AsyncThrowingStream<(text: String, isFinal: Bool, alternatives: [String], runs: [(String, Double?)]), Error>) {
        if useDictation, let t = await makeDictationModuleIfInstalled() {
            return (t, resultStream(from: t.results))
        }
        let t = makeTranscriber(live: true)
        return (t, resultStream(from: t.results))
    }

    /// Warm the selected speech model and VAD graph at launch so first dictation has minimal startup delay.
    public static func prewarmAudioAssets() async {
        let module: any SpeechModule
        if useDictation, let t = await makeDictationModuleIfInstalled() {
            module = t
        } else {
            module = makeTranscriber(live: true)
        }
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: false)
        let modules: [any SpeechModule] = [module, detector]
        let analyzer = SpeechAnalyzer(modules: modules, options: analyzerOptions())
        if let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) {
            try? await analyzer.prepareToAnalyze(in: format)
        }
        await analyzer.cancelAndFinishNow()
    }

    /// Joins recognizer segments so sentences never fuse ("week.Next").
    public static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        if last.isWhitespace || first.isWhitespace || ",.?!;:".contains(first) { return a + b }
        return a + " " + b
    }

    static func context(_ vocab: [String]) -> AnalysisContext {
        let ctx = AnalysisContext()
        if !vocab.isEmpty { ctx.contextualStrings[.general] = vocab }
        return ctx
    }

    /// Transcribe an audio file (used by tests and the command-line tool).
    public static func transcribe(file url: URL, vocab: [String] = []) async throws -> String {
        let file = try AVAudioFile(forReading: url)
        let transcriber = makeTranscriber()
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: false)
        let analyzer = SpeechAnalyzer(modules: [transcriber, detector], options: analyzerOptions())
        try await analyzer.setContext(context(vocab))
        if let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber, detector],
                                                                      considering: file.processingFormat) {
            try await analyzer.prepareToAnalyze(in: format)
        }
        async let text: String = {
            var s = ""
            for try await r in transcriber.results where r.isFinal { s = SpeechEngine.join(s, String(r.text.characters)) }
            return s
        }()
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One dictation: audio in, text out. Each Fn press gets its own session, so a late cancel or stop of an old
/// press can never touch a new one.
public final class LiveSession: @unchecked Sendable {
    private let lock = NSLock()                         // the mic callback runs on another thread
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var _inputConverter: AnyObject?
    private var lastInputFormat: AVAudioFormat?
    private var target: AVAudioFormat?
    private var closed = false
    private var backlog: [AVAudioPCMBuffer] = []        // audio heard before the speech model was ready
    private var analyzer: SpeechAnalyzer?
    private var results: Task<(text: String, alternatives: [String], lowConfidence: [String]), Error>?
    fileprivate var setup: Task<Void, Error>?

    fileprivate func attachModel(vocab: [String], partial: (@Sendable (String) -> Void)?) async throws {
        let (module, texts) = await SpeechEngine.liveModule()
        // SpeechDetector stays: without it, word accuracy on real recordings was the same (within run-to-run noise)
        // but sentence punctuation got clearly worse (eval/BASELINE.md, 2026-12-06).
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: false)
        let modules: [any SpeechModule] = [module, detector]
        let analyzer = SpeechAnalyzer(modules: modules, options: SpeechEngine.analyzerOptions())
        try await analyzer.setContext(SpeechEngine.context(vocab))
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw NSError(domain: "MiniDictate", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio format for speech model"])
        }
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        results = Task {
            var s = ""
            var alts: [String] = []
            var lowConfRuns: [(String, Double?)] = []
            for try await (text, isFinal, segAlts, runs) in texts {
                if isFinal {
                    s = SpeechEngine.join(s, text)
                    let merged = SpeechEngine.mergeAlternatives(segAlts, primary: text, limit: 2)
                    for a in merged where !alts.contains(a) && alts.count < 6 { alts.append(a) }
                    lowConfRuns.append(contentsOf: runs)
                } else {
                    partial?(SpeechEngine.join(s, text))
                }
            }
            return (s, alts, SpeechEngine.extractLowConfidenceWords(runs: lowConfRuns))
        }
        self.analyzer = analyzer
        try await analyzer.start(inputSequence: stream)
        // From now on audio goes straight to the model; first send what was heard while it loaded.
        let shouldFinish = lock.withLock { () -> Bool in
            if closed {
                backlog = []
                return true
            }
            target = format
            self.continuation = continuation
            let waiting = backlog; backlog = []
            for b in waiting {
                for input in convertInputsLocked(b) { continuation.yield(input) }
            }
            return false
        }
        if shouldFinish { continuation.finish() }
    }

    /// Opt-in (`defaults write local.mini.dictate saveClips -bool true`): your recording, kept on this Mac only, so
    /// `dictatetest --eval-dir` can measure accuracy on your own voice. Off by default.
    private let clipLock = NSLock()
    fileprivate var _clip: AVAudioFile?
    fileprivate var _clipURL: URL?
    public var clipURL: URL? { clipLock.withLock { _clipURL } }

    fileprivate func startClip(format: AVAudioFormat) {
        let dir = Vocabulary.folder.appendingPathComponent("clips")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent("\(stamp).caf")
        let opened = try? AVAudioFile(forWriting: url, settings: format.settings)
        clipLock.withLock {
            _clip = opened
            _clipURL = opened == nil ? nil : url
        }
        // keep the newest 50 unlabeled recordings. A clip with a <clip>.txt (what you actually said) is part of your
        // test set and is never deleted here.
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "caf" }
            .filter { !fm.fileExists(atPath: $0.deletingPathExtension().appendingPathExtension("txt").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in files.dropFirst(50) {
            let base = old.deletingPathExtension()
            for ext in ["caf", "heard.txt", "txt"] { try? FileManager.default.removeItem(at: base.appendingPathExtension(ext)) }
        }
    }

    /// Saves what the recognizer heard next to the recording (`<clip>.heard.txt`). Copy it to `<clip>.txt` and correct
    /// it to what you said to add the clip to your test set.
    fileprivate func finishClip(heard: String) {
        let url = clipLock.withLock { () -> URL? in
            _clip = nil
            return _clipURL
        }
        guard let url else { return }
        try? heard.write(to: url.deletingPathExtension().appendingPathExtension("heard.txt"), atomically: true, encoding: .utf8)
    }

    /// Audio frames received so far (the no-audio watchdog and tests read it).
    public var framesReceived: Int { lock.withLock { frames } }
    private var frames = 0

    /// Audio in. Kept in the backlog until the speech model is ready.
    public func feed(_ buffer: AVAudioPCMBuffer) {
        clipLock.withLock { if let c = _clip { try? c.write(from: buffer) } }
        lock.withLock {
            frames += Int(buffer.frameLength)
            guard !closed else { return }
            guard let continuation else {
                if let copy = Self.copy(buffer) { backlog.append(copy) }   // the mic reuses its buffers
                return
            }
            for input in convertInputsLocked(buffer) { continuation.yield(input) }
        }
    }

    static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        out.frameLength = b.frameLength
        let n = Int(b.frameLength), channels = Int(b.format.channelCount)
        if let src = b.floatChannelData, let dst = out.floatChannelData {
            for c in 0..<channels { dst[c].update(from: src[c], count: n) }
        } else if let src = b.int16ChannelData, let dst = out.int16ChannelData {
            for c in 0..<channels { dst[c].update(from: src[c], count: n) }
        } else if let src = b.int32ChannelData, let dst = out.int32ChannelData {
            for c in 0..<channels { dst[c].update(from: src[c], count: n) }
        } else { return nil }
        return out
    }

    private func convertInputsLocked(_ buffer: AVAudioPCMBuffer) -> [AnalyzerInput] {
        guard let target else { return [] }
        if #available(macOS 27.0, *), target.commonFormat == .pcmFormatInt16 {
            var out: [AnalyzerInput] = []
            if let last = lastInputFormat, last != buffer.format {
                out.append(contentsOf: flushInputsLocked())
            }
            lastInputFormat = buffer.format
            guard buffer.frameLength > 0 else { return out }
            if buffer.format == target {
                out.append(AnalyzerInput(buffer: buffer))
                return out
            }
            let conv: AnalyzerInputConverter
            if let existing = _inputConverter as? AnalyzerInputConverter {
                conv = existing
            } else {
                conv = AnalyzerInputConverter(analyzerFormat: target) { $0.downmix = true }
                _inputConverter = conv
            }
            if let converted = try? conv.convert(buffer, at: nil) {
                out.append(contentsOf: converted)
            }
            return out
        }
        return convertWithAVAudioLocked(buffer, to: target).map { AnalyzerInput(buffer: $0) }
    }

    private func flushInputsLocked() -> [AnalyzerInput] {
        if #available(macOS 27.0, *), let conv = _inputConverter as? AnalyzerInputConverter {
            _inputConverter = nil
            return (try? conv.flush()) ?? []
        }
        guard let target else {
            converter = nil
            return []
        }
        return flushAVAudioLocked(to: target).map { AnalyzerInput(buffer: $0) }
    }

    private func convertWithAVAudioLocked(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat) -> [AVAudioPCMBuffer] {
        var out: [AVAudioPCMBuffer] = []
        if let last = lastInputFormat, last != buffer.format {
            out.append(contentsOf: flushAVAudioLocked(to: target))
        }
        lastInputFormat = buffer.format
        guard buffer.frameLength > 0 else { return out }
        if buffer.format == target {
            out.append(buffer)
            return out
        }
        if converter == nil || converter?.inputFormat != buffer.format || converter?.outputFormat != target {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converter?.downmix = true
        }
        guard let converter else { return out }
        let ratio = target.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = max(64, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
        guard let buf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return out }
        var given = false
        var error: NSError?
        converter.convert(to: buf, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil && buf.frameLength > 0 { out.append(buf) }
        return out
    }

    private func flushAVAudioLocked(to target: AVAudioFormat) -> [AVAudioPCMBuffer] {
        guard let conv = converter else { return [] }
        converter = nil
        var out: [AVAudioPCMBuffer] = []
        for _ in 0..<128 {
            guard let buf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 1024) else { break }
            var error: NSError?
            let status = conv.convert(to: buf, error: &error) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if error != nil || buf.frameLength == 0 { break }
            out.append(buf)
            if status != .haveData { break }
        }
        return out
    }

    /// Test helper verifying stereo downmix, mid-stream format switches, and end-of-stream tail flushing.
    public static func convertAndFlushForTesting(_ buffers: [AVAudioPCMBuffer], to target: AVAudioFormat) -> [AVAudioPCMBuffer] {
        let session = LiveSession()
        return session.lock.withLock {
            session.target = target
            var out: [AVAudioPCMBuffer] = []
            if #available(macOS 27.0, *), target.commonFormat == .pcmFormatInt16 {
                for b in buffers { out.append(contentsOf: session.convertInputsLocked(b).map(\.buffer)) }
                out.append(contentsOf: session.flushInputsLocked().map(\.buffer))
            } else {
                for b in buffers { out.append(contentsOf: session.convertWithAVAudioLocked(b, to: target)) }
                out.append(contentsOf: session.flushAVAudioLocked(to: target))
            }
            return out
        }
    }

    /// Final transcript plus N-best alternatives and low-confidence words (waits for a model that is still loading, so quick presses keep audio).
    public func finishWithMetadata() async -> (text: String, alternatives: [String], lowConfidence: [String]) {
        guard (try? await setup?.value) != nil else {
            lock.withLock { closed = true; backlog = [] }
            results?.cancel()
            finishClip(heard: "")
            return ("", [], [])
        }
        let cont = lock.withLock { () -> AsyncStream<AnalyzerInput>.Continuation? in
            closed = true
            let c = self.continuation
            if let c {
                for input in flushInputsLocked() { c.yield(input) }
            }
            self.continuation = nil
            return c
        }
        cont?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        let res = (try? await results?.value) ?? (text: "", alternatives: [], lowConfidence: [])
        let text = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        finishClip(heard: text)
        return (text, res.alternatives, res.lowConfidence)
    }

    /// Final transcript plus N-best alternatives (waits for a model that is still loading, so quick presses keep audio).
    public func finishWithAlternatives() async -> (text: String, alternatives: [String]) {
        let meta = await finishWithMetadata()
        return (meta.text, meta.alternatives)
    }

    /// Final transcript (waits for a model that is still loading, so audio from a quick press is still used).
    public func finish() async -> String {
        await finishWithMetadata().text
    }

    /// Throw it away.
    public func cancel() async {
        let url = clipLock.withLock { () -> URL? in
            _clip = nil
            let u = _clipURL
            _clipURL = nil
            return u
        }
        if let url { try? FileManager.default.removeItem(at: url) }          // cancelled audio is never kept
        let earlyCont = lock.withLock { () -> AsyncStream<AnalyzerInput>.Continuation? in
            closed = true
            backlog = []
            _inputConverter = nil
            converter = nil
            let c = self.continuation
            self.continuation = nil
            return c
        }
        earlyCont?.finish()
        _ = try? await setup?.value
        let lateCont = lock.withLock { () -> AsyncStream<AnalyzerInput>.Continuation? in
            let c = self.continuation
            self.continuation = nil
            return c
        }
        lateCont?.finish()
        await analyzer?.cancelAndFinishNow()
        results?.cancel()
    }
}

/// Live microphone dictation. begin() when Fn goes down (the microphone starts on a high-priority serial queue so the
/// main run loop / CGEventTap never stalls, and audio is kept while the speech model loads), detach() when it comes up,
/// then finish() or cancel() that session.
public final class LiveRecognizer: @unchecked Sendable {
    private let stateLock = NSLock()
    private let audioQueue = DispatchQueue(label: "local.mini.dictate.audio", qos: .userInteractive)
    private var engine: AVAudioEngine?               // a fresh one per press: it reads the microphone's CURRENT format
    private var configObserver: NSObjectProtocol?
    private var _current: LiveSession?
    private var _microphone = "none"
    private var _lastStartMs = 0
    public var isRunning: Bool { currentSession != nil }
    /// Called with partial text while you speak (for a live preview).
    public var onPartial: (@Sendable (String) -> Void)?
    /// Microphone loudness 0…1, about 20 times a second (for the level bars in the pop-up).
    public var onLevel: (@Sendable (Float) -> Void)?
    /// The microphone changed while recording (headset unplugged, another app took it, sample rate changed).
    public var onMicrophoneChanged: (@Sendable () -> Void)?
    /// Asynchronous microphone startup/restart error.
    public var onAudioError: (@Sendable (Error) -> Void)?

    public init() {}

    /// Starts listening right away without blocking the main thread. Serialized with detach() on audioQueue so a quick
    /// release can never leave the microphone running.
    public func begin(vocab: [String], useMicrophone: Bool = true) throws {
        if let old = detach() { Task { await old.cancel() } }
        let session = LiveSession()
        stateLock.withLock { _current = session }
        let partial = onPartial
        session.setup = Task { try await session.attachModel(vocab: vocab, partial: partial) }
        if useMicrophone {
            let onErr = onAudioError
            audioQueue.async { [weak self] in
                guard let self, self.currentSession === session else { return }
                let t0 = Date()
                do {
                    try self.startMicrophone(into: session, preferBuiltIn: true)
                } catch {
                    self.stopMicrophone()
                    do {
                        guard self.currentSession === session else { return }
                        try self.startMicrophone(into: session, preferBuiltIn: false)
                    } catch {
                        self.stateLock.withLock { self._lastStartMs = Int(Date().timeIntervalSince(t0) * 1000) }
                        onErr?(error)
                        return
                    }
                }
                self.stateLock.withLock { self._lastStartMs = Int(Date().timeIntervalSince(t0) * 1000) }
            }
        }
    }

    /// Ends the current press: stops the microphone on audioQueue and hands back its session (nil if none).
    public func detach() -> LiveSession? {
        let old: LiveSession? = stateLock.withLock {
            let s = _current
            _current = nil
            return s
        }
        audioQueue.async { [weak self] in
            self?.stopMicrophone()
        }
        return old
    }

    /// The session being recorded (tests and the watchdog read its frame count).
    public var currentSession: LiveSession? { stateLock.withLock { _current } }

    /// Test hook: audio for the current session, through the same path as the microphone.
    public func feed(_ buffer: AVAudioPCMBuffer) { currentSession?.feed(buffer) }

    /// begin() and wait until the speech model is ready (tests, command-line tool).
    public func start(vocab: [String], useMicrophone: Bool = true) async throws {
        try begin(vocab: vocab, useMicrophone: useMicrophone)
        if useMicrophone {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                audioQueue.async { cont.resume() }
            }
        }
        try await currentSession?.setup?.value
    }

    /// Stop listening and return the final transcript plus N-best alternatives.
    public func stopWithAlternatives() async -> (text: String, alternatives: [String]) {
        await detach()?.finishWithAlternatives() ?? ("", [])
    }

    /// Stop listening and return the final transcript.
    public func stop() async -> String { await detach()?.finish() ?? "" }

    /// Throw away what was recorded.
    public func cancel() async { await detach()?.cancel() }

    /// Restart the microphone for the current session, keeping what was already heard. The no-audio watchdog passes
    /// false (plain system microphone as the fallback); a device change passes true (follow the headset setting).
    public func restartMicrophone(preferBuiltIn: Bool) throws {
        guard let session = currentSession else { return }
        let onErr = onAudioError
        audioQueue.async { [weak self] in
            guard let self, self.currentSession === session else { return }
            self.stopMicrophone()
            do { try self.startMicrophone(into: session, preferBuiltIn: preferBuiltIn) }
            catch { onErr?(error) }
        }
    }

    /// Which microphone the last session used ("built-in", "bluetooth", "other"), for the diagnostics log.
    public var microphone: String { stateLock.withLock { _microphone } }
    /// How many ms the last asynchronous mic startup took on audioQueue.
    public var lastStartMs: Int { stateLock.withLock { _lastStartMs } }

    /// Why these steps, in this order (each one fixed a crash or a silent recording seen in the field):
    /// 1. A NEW AVAudioEngine every press. A reused engine keeps the format from when it was created; after another app,
    ///    a call or a headset changes the microphone's sample rate, the stale format either records nothing or makes
    ///    installTap raise "format mismatch", which aborts the app.
    /// 2. Choose the device first, then read the format from the hardware side of the input node.
    /// 3. installTap and start run inside an Objective-C exception guard, so a remaining mismatch is an error, not a crash.
    private func startMicrophone(into session: LiveSession, preferBuiltIn: Bool) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let system = AudioDevices.defaultInput
        var device = system
        let prefer = preferBuiltIn && (UserDefaults.standard.object(forKey: "preferBuiltInMic") as? Bool ?? true)
        if prefer, let builtIn = AudioDevices.builtInInput,
           MicPolicy.useBuiltIn(defaultTransport: system.flatMap(AudioDevices.transport), prefer: true, builtInAvailable: true),
           var id = Optional(builtIn), let unit = input.audioUnit,
           AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                                UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr {
            device = builtIn
        }
        stateLock.withLock { _microphone = AudioDevices.describe(device) }
        let format = input.inputFormat(forBus: 0)              // what the hardware delivers right now
        // No microphone access or no input device: macOS reports 0 Hz / 0 channels. Refuse cleanly.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "MiniDictate", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "No microphone input (\(Int(format.sampleRate)) Hz, \(format.channelCount) ch). Allow Microphone for Mini Dictate."])
        }
        // One clip per dictation (a retry or a mid-dictation restart keeps writing to it).
        if UserDefaults.standard.bool(forKey: "saveClips"), session.clipURL == nil { session.startClip(format: format) }
        let level = onLevel
        var tapError: NSError?
        let installed = MDCatchException({
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                if let level, let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                    var sum: Float = 0
                    for i in 0..<Int(buffer.frameLength) { sum += ch[i] * ch[i] }
                    let rms = (sum / Float(buffer.frameLength)).squareRoot()
                    level(min(1, max(0, (20 * log10(max(rms, 1e-6)) + 50) / 40)))   // ~-50 dB…-10 dB -> 0…1
                }
                session.feed(buffer)
            }
        }, &tapError)
        guard installed else { throw tapError ?? NSError(domain: "MiniDictate", code: 3) }
        var startError: Error?
        var guardError: NSError?
        let ok = MDCatchException({
            engine.prepare()
            do { try engine.start() } catch { startError = error }
        }, &guardError)
        if !ok || startError != nil {
            _ = MDCatchException({ input.removeTap(onBus: 0) }, nil)
            throw startError ?? guardError ?? NSError(domain: "MiniDictate", code: 4)
        }
        self.engine = engine
        let changed = onMicrophoneChanged
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                                queue: nil) { _ in changed?() }
    }

    private func stopMicrophone() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard let engine else { return }       // never touch an input node unless the mic was used (it can block)
        self.engine = nil
        _ = MDCatchException({
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
        }, nil)
    }
}
