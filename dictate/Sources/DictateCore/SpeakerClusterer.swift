@preconcurrency import AVFoundation
import Accelerate
import Foundation

public struct VoiceprintEntry: Equatable, Sendable, Codable {
    public var name: String
    public var vector: [Float]
    public var updatedAt: Date

    public init(name: String, vector: [Float], updatedAt: Date = Date()) {
        self.name = name
        self.vector = vector
        self.updatedAt = updatedAt
    }
}

/// Persistent local teammate voiceprints (pure numeric DSP descriptors, never raw audio).
public struct VoiceprintStore: Sendable {
    public let url: URL

    public init(url: URL? = nil) {
        if let url {
            self.url = url
        } else {
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.url = appSup.appendingPathComponent("MiniDictate/voiceprints.json")
        }
    }

    public func load() -> [VoiceprintEntry] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([VoiceprintEntry].self, from: data) else { return [] }
        return entries
    }

    public func save(profiles: [VoiceprintEntry]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(Array(profiles.prefix(40))) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func upsert(name: String, vector: [Float]) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !vector.isEmpty else { return }
        var entries = load()
        if let idx = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }),
           entries[idx].vector.count == vector.count {
            var blended = zip(entries[idx].vector, vector).map { $0 * 0.6 + $1 * 0.4 }
            SpeakerClusterer.normalizeL2(&blended)
            entries[idx] = VoiceprintEntry(name: clean, vector: blended, updatedAt: Date())
        } else {
            entries.insert(VoiceprintEntry(name: clean, vector: vector, updatedAt: Date()), at: 0)
        }
        save(profiles: entries)
    }
}

/// Pure Apple Accelerate (vDSP) bleed gate, MFCC+F0 speaker embedding extractor, and agglomerative clusterer.
public enum SpeakerClusterer {
    static let sampleRate: Double = 16_000
    private static let nfft = 512
    private static let hop = 160
    private static let nMels = 24
    private static let nCeps = 16

    // MARK: - Windowed Audio Loading & Causal Echo Bleed Suppression

    /// Streams bounded time windows from an audio file at 16 kHz mono Float32 using `AVAudioFile.framePosition`.
    final class WindowedAudioFile {
        private let file: AVAudioFile
        private let srcFmt: AVAudioFormat
        private let converter: AVAudioConverter?
        let durationSec: TimeInterval

        init?(url: URL) {
            guard let f = try? AVAudioFile(forReading: url), f.length > 0 else { return nil }
            self.file = f
            self.srcFmt = f.processingFormat
            let target = MeetingRecorder.targetFormat
            let needsConvert = srcFmt.sampleRate != target.sampleRate || srcFmt.channelCount != 1
            if needsConvert {
                let conv = AVAudioConverter(from: srcFmt, to: target)
                conv?.downmix = true
                self.converter = conv
            } else {
                self.converter = nil
            }
            self.durationSec = Double(f.length) / max(1.0, srcFmt.sampleRate)
        }

        /// Reads `[startSec, endSec]` as 16 kHz mono Float32 samples without loading the full recording into RAM.
        func readWindow(startSec: TimeInterval, endSec: TimeInterval) -> [Float] {
            guard startSec.isFinite, endSec.isFinite else { return [] }
            let srcRate = max(1.0, srcFmt.sampleRate)
            let startFrame = max(0, AVAudioFramePosition(floor(startSec * srcRate)))
            let endFrame = min(file.length, AVAudioFramePosition(ceil(endSec * srcRate)))
            guard endFrame > startFrame else { return [] }

            file.framePosition = startFrame
            converter?.reset()

            let totalFrames = endFrame - startFrame
            let chunkFrames: AVAudioFrameCount = 32_768
            let target = MeetingRecorder.targetFormat
            let ratio = target.sampleRate / srcRate
            var out: [Float] = []
            out.reserveCapacity(min(16_000 * 120, Int(Double(totalFrames) * ratio) + 64))

            var remaining = totalFrames
            while remaining > 0 {
                let toRead = min(chunkFrames, AVAudioFrameCount(remaining))
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: toRead) else { break }
                do { try file.read(into: inBuf, frameCount: toRead) } catch { break }
                guard inBuf.frameLength > 0 else { break }
                remaining -= AVAudioFramePosition(inBuf.frameLength)

                if let converter {
                    let cap = max(64, AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 32)
                    guard let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { continue }
                    var fed = false
                    var err: NSError?
                    converter.convert(to: outBuf, error: &err) { _, status in
                        if fed { status.pointee = .noDataNow; return nil }
                        fed = true
                        status.pointee = .haveData
                        return inBuf
                    }
                    if err == nil, outBuf.frameLength > 0, let ch = outBuf.floatChannelData?[0] {
                        out.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(outBuf.frameLength)))
                    }
                } else if let ch = inBuf.floatChannelData?[0] {
                    out.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(inBuf.frameLength)))
                }
            }
            if let converter {
                let tailCap: AVAudioFrameCount = 512
                while let tailBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: tailCap) {
                    var err: NSError?
                    let st = converter.convert(to: tailBuf, error: &err) { _, status in
                        status.pointee = .endOfStream
                        return nil
                    }
                    if err == nil, tailBuf.frameLength > 0, let ch = tailBuf.floatChannelData?[0] {
                        out.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(tailBuf.frameLength)))
                    }
                    if st == .endOfStream || st == .error || tailBuf.frameLength == 0 { break }
                }
            }
            return out
        }
    }

    /// Reads a single `[startSec, endSec]` window at 16 kHz mono Float32 via `AVAudioFile.framePosition`.
    public static func readMono16kWindow(url: URL, startSec: TimeInterval, endSec: TimeInterval) -> [Float] {
        WindowedAudioFile(url: url)?.readWindow(startSec: startSec, endSec: endSec) ?? []
    }

    public static func loadMono16k(_ url: URL) -> [Float] {
        guard let reader = WindowedAudioFile(url: url) else { return [] }
        return reader.readWindow(startSec: 0, endSec: reader.durationSec)
    }

    /// Suppresses Track A ("You") segments caused by remote playback reaching the mic later (+0..80 ms causal delay).
    public static func suppressEchoBleed(youSegments: [TimedSegment], otherSegments: [TimedSegment],
                                         youSamples: [Float], otherSamples: [Float]) -> [TimedSegment] {
        guard !youSegments.isEmpty else { return [] }
        guard !youSamples.isEmpty, !otherSamples.isEmpty else { return youSegments }
        return suppressBleedCore(
            youSegments: youSegments,
            otherSegments: otherSegments,
            readYou: { sliceSamples(youSamples, startSec: $0, endSec: $1) },
            readOther: { sliceSamples(otherSamples, startSec: $0, endSec: $1) }
        )
    }

    /// Streaming/windowed overload reading only turn slices from disk so long calls use flat RAM.
    public static func suppressEchoBleed(youSegments: [TimedSegment], otherSegments: [TimedSegment],
                                         youURL: URL, otherURL: URL) -> [TimedSegment] {
        guard !youSegments.isEmpty else { return [] }
        guard let youReader = WindowedAudioFile(url: youURL),
              let otherReader = WindowedAudioFile(url: otherURL) else { return youSegments }
        return suppressBleedCore(
            youSegments: youSegments,
            otherSegments: otherSegments,
            readYou: { youReader.readWindow(startSec: $0, endSec: $1) },
            readOther: { otherReader.readWindow(startSec: $0, endSec: $1) }
        )
    }

    private static func sliceSamples(_ samples: [Float], startSec: TimeInterval, endSec: TimeInterval) -> [Float] {
        guard startSec.isFinite, endSec.isFinite else { return [] }
        let s0 = max(0, Int(startSec * sampleRate))
        let s1 = min(samples.count, Int(endSec * sampleRate))
        guard s1 > s0 else { return [] }
        return Array(samples[s0..<s1])
    }

    private static func suppressBleedCore(youSegments: [TimedSegment], otherSegments: [TimedSegment],
                                          readYou: (TimeInterval, TimeInterval) -> [Float],
                                          readOther: (TimeInterval, TimeInterval) -> [Float]) -> [TimedSegment] {
        youSegments.filter { seg in
            !isBleedSegment(seg, otherSegments: otherSegments, readYou: readYou, readOther: readOther)
        }
    }

    private static func isBleedSegment(_ seg: TimedSegment, otherSegments: [TimedSegment],
                                       readYou: (TimeInterval, TimeInterval) -> [Float],
                                       readOther: (TimeInterval, TimeInterval) -> [Float]) -> Bool {
        guard seg.start.isFinite, seg.end.isFinite, seg.end - seg.start >= 0.05 else { return false }
        let turnSamples = readYou(seg.start, seg.end)
        guard turnSamples.count >= 800 else { return false }

        // Probe near the most energetic window inside the turn so leading silence/overlap doesn't hide real speech or bleed.
        let winLen = min(3200, turnSamples.count)
        var bestLocalStart = 0
        var bestEnergy: Float = 0
        for pos in stride(from: 0, through: max(0, turnSamples.count - winLen), by: 800) {
            let e = rms(Array(turnSamples[pos..<(pos + winLen)]))
            if e > bestEnergy { bestEnergy = e; bestLocalStart = pos }
        }
        let rmsA = bestEnergy
        guard rmsA > 0.002 else { return false }

        let absStartSec = seg.start + Double(bestLocalStart) / sampleRate
        let winSec = Double(winLen) / sampleRate
        // Causal speaker-to-mic propagation: `other` played 0..80 ms EARLIER than `you` recorded it.
        let bSlice = readOther(max(0, absStartSec - 0.08), absStartSec + winSec + 0.01)
        guard bSlice.count >= winLen else { return false }
        let aSlice = Array(turnSamples[bestLocalStart..<(bestLocalStart + winLen)])

        let (maxCorr, bestRmsB) = causalCorrelation(sigA: aSlice, refB: bSlice, step: 4)
        if bestRmsB > rmsA * 0.85 && maxCorr >= 0.45 { return true }

        let overlappingOther = otherSegments.filter { o in
            o.end >= seg.start - 0.8 && o.start <= seg.end + 0.8
        }.map(\.text).joined(separator: " ")
        return tokenJaccard(seg.text, overlappingOther) >= 0.65 && bestRmsB > rmsA * 0.45
    }

    private static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var ss: Float = 0
        vDSP_svesq(x, 1, &ss, vDSP_Length(x.count))
        return (ss / Float(x.count)).squareRoot()
    }

    private static func causalCorrelation(sigA: [Float], refB: [Float], step: Int) -> (corr: Float, alignedRmsB: Float) {
        let len = sigA.count
        guard len > 0 else { return (0, 0) }
        var ssA: Float = 0
        vDSP_svesq(sigA, 1, &ssA, vDSP_Length(len))
        guard ssA > 1e-8 else { return (0, 0) }

        var bestCorr: Float = 0
        var bestRmsB: Float = 0
        let maxOffset = max(0, refB.count - len)
        sigA.withUnsafeBufferPointer { aPtr in
            refB.withUnsafeBufferPointer { bPtr in
                for off in stride(from: 0, through: maxOffset, by: max(1, step)) {
                    var dot: Float = 0
                    var ssB: Float = 0
                    vDSP_dotpr(aPtr.baseAddress!, 1, bPtr.baseAddress! + off, 1, &dot, vDSP_Length(len))
                    vDSP_svesq(bPtr.baseAddress! + off, 1, &ssB, vDSP_Length(len))
                    let denom = (ssA * ssB).squareRoot()
                    if denom > 1e-8 {
                        let c = abs(dot) / denom
                        if c > bestCorr {
                            bestCorr = c
                            bestRmsB = (ssB / Float(len)).squareRoot()
                        }
                    }
                }
            }
        }
        return (bestCorr, bestRmsB)
    }

    private static func tokenJaccard(_ a: String, _ b: String) -> Double {
        let sa = Set(Eval.words(a)), sb = Set(Eval.words(b))
        guard !sa.isEmpty, !sb.isEmpty else { return 0 }
        return Double(sa.intersection(sb).count) / Double(sa.union(sb).count)
    }

    // MARK: - Accelerate MFCC + Pitch F0 Extraction & Clustering

    struct TurnFeatures {
        let frameCount: Int
        let frameSum: [Float]
        let rawCentroid: [Float]
        var cmvnCentroid: [Float] = []
        var hintName: String?
    }

    private final class FilterbankCache {
        let fb: [[Float]]
        let dct: [[Float]]
        let win: [Float]
        let dft: vDSP_DFT_Setup?
        init() {
            let sr = Float(SpeakerClusterer.sampleRate)
            func hzToMel(_ f: Float) -> Float { 2595 * log10f(1 + f / 700) }
            func melToHz(_ m: Float) -> Float { 700 * (powf(10, m / 2595) - 1) }
            let loM = hzToMel(80), hiM = hzToMel(7600)
            let pts = (0...(nMels + 1)).map { melToHz(loM + Float($0) * (hiM - loM) / Float(nMels + 1)) * Float(nfft) / sr }
            var builtFB = [[Float]](repeating: [Float](repeating: 0, count: nfft / 2 + 1), count: nMels)
            for m in 0..<nMels {
                for k in Int(floorf(pts[m]))...Int(ceilf(pts[m + 2])) where k >= 0 && k <= nfft / 2 {
                    let kf = Float(k)
                    if kf >= pts[m] && kf <= pts[m + 1] && pts[m + 1] > pts[m] {
                        builtFB[m][k] = (kf - pts[m]) / (pts[m + 1] - pts[m])
                    } else if kf >= pts[m + 1] && kf <= pts[m + 2] && pts[m + 2] > pts[m + 1] {
                        builtFB[m][k] = (pts[m + 2] - kf) / (pts[m + 2] - pts[m + 1])
                    }
                }
            }
            var builtDCT = [[Float]](repeating: [Float](repeating: 0, count: nMels), count: nCeps)
            for c in 1...nCeps {
                for m in 0..<nMels { builtDCT[c - 1][m] = cosf(Float.pi * Float(c) * (Float(m) + 0.5) / Float(nMels)) }
            }
            var w = [Float](repeating: 0, count: nfft)
            vDSP_hann_window(&w, vDSP_Length(nfft), Int32(vDSP_HANN_NORM))
            self.fb = builtFB; self.dct = builtDCT; self.win = w
            self.dft = vDSP_DFT_zop_CreateSetup(nil, UInt(nfft), .FORWARD)
        }
        deinit { if let dft { vDSP_DFT_DestroySetup(dft) } }
    }

    private static let dspCache = FilterbankCache()
    private static let dftQueue = DispatchQueue(label: "local.mini.dictate.dsp")

    public static func extractVector(samples: [Float], startSec: TimeInterval, endSec: TimeInterval) -> [Float] {
        let stats = extractStats(samples: samples, startSec: startSec, endSec: endSec)
        guard stats.count > 0 else { return [] }
        var v = stats.sum
        var c = Float(stats.count)
        vDSP_vsdiv(v, 1, &c, &v, 1, vDSP_Length(v.count))
        normalizeL2(&v)
        return v
    }

    /// Reads `[startSec, endSec]` in bounded chunks so long turns never spike RAM, accumulating MFCC+F0 stats.
    private static func extractStats(reader: WindowedAudioFile, startSec: TimeInterval, endSec: TimeInterval) -> (count: Int, sum: [Float]) {
        guard startSec.isFinite, endSec.isFinite, endSec > startSec else { return (0, []) }
        let chunkSec: TimeInterval = 15.0
        var totalCount = 0
        var totalSum: [Float] = []
        var cur = startSec
        while cur < endSec {
            let next = min(endSec, cur + chunkSec)
            let win = reader.readWindow(startSec: cur, endSec: next)
            let stats = extractStats(samples: win, startSec: 0, endSec: Double(win.count) / sampleRate)
            if stats.count > 0 {
                if totalSum.isEmpty {
                    totalSum = stats.sum
                } else {
                    vDSP_vadd(totalSum, 1, stats.sum, 1, &totalSum, 1, vDSP_Length(totalSum.count))
                }
                totalCount += stats.count
            }
            cur = next
        }
        return (totalCount, totalSum)
    }

    private static func extractStats(samples: [Float], startSec: TimeInterval, endSec: TimeInterval) -> (count: Int, sum: [Float]) {
        guard startSec.isFinite, endSec.isFinite else { return (0, []) }
        let s0 = max(0, Int(startSec * sampleRate))
        let s1 = min(samples.count, Int(endSec * sampleRate))
        let dims = nCeps + 1
        guard s1 - s0 >= nfft, let dft = dspCache.dft else { return (0, []) }

        return dftQueue.sync {
            let im = [Float](repeating: 0, count: nfft)
            let cache = dspCache
            var count = 0
            var sum = [Float](repeating: 0, count: dims)
            var x = [Float](repeating: 0, count: nfft)
            var outR = [Float](repeating: 0, count: nfft)
            var outI = [Float](repeating: 0, count: nfft)
            var powSpec = [Float](repeating: 0, count: nfft / 2 + 1)
            var melE = [Float](repeating: 0, count: nMels)
            var ceps = [Float](repeating: 0, count: dims)

            samples.withUnsafeBufferPointer { bufPtr in
                let base = bufPtr.baseAddress!
                for start in stride(from: s0, through: s1 - nfft, by: hop) {
                    vDSP_vmul(base + start, 1, cache.win, 1, &x, 1, vDSP_Length(nfft))
                    var ss: Float = 0
                    vDSP_svesq(x, 1, &ss, vDSP_Length(nfft))
                    guard (ss / Float(nfft)).squareRoot() >= 0.015 else { continue }

                    vDSP_DFT_Execute(dft, x, im, &outR, &outI)
                    for k in 0...(nfft / 2) { powSpec[k] = outR[k] * outR[k] + outI[k] * outI[k] }
                    for m in 0..<nMels {
                        var e: Float = 0
                        vDSP_dotpr(powSpec, 1, cache.fb[m], 1, &e, vDSP_Length(nfft / 2 + 1))
                        melE[m] = logf(max(e, 1e-6))
                    }
                    for c in 0..<nCeps {
                        vDSP_dotpr(melE, 1, cache.dct[c], 1, &ceps[c], vDSP_Length(nMels))
                    }

                    // Properly normalized autocorrelation for F0 (70..350 Hz at 16 kHz) without high-freq length bias.
                    var bestLag = 100
                    var bestNormR: Float = -1
                    x.withUnsafeBufferPointer { xp in
                        let p = xp.baseAddress!
                        for lag in 45...228 {
                            let overlap = vDSP_Length(nfft - lag)
                            var r: Float = 0, ssH: Float = 0, ssT: Float = 0
                            vDSP_dotpr(p, 1, p + lag, 1, &r, overlap)
                            vDSP_svesq(p, 1, &ssH, overlap)
                            vDSP_svesq(p + lag, 1, &ssT, overlap)
                            let normR = r / max((ssH * ssT).squareRoot(), 1e-8)
                            if normR > bestNormR { bestNormR = normR; bestLag = lag }
                        }
                    }
                    let f0Scaled = (16_000.0 / Float(bestLag) - 150.0) / 50.0
                    ceps[nCeps] = bestNormR > 0.35 ? f0Scaled * 4.0 : 0
                    vDSP_vadd(sum, 1, ceps, 1, &sum, 1, vDSP_Length(dims))
                    count += 1
                }
            }
            return (count, sum)
        }
    }

    static func normalizeL2(_ v: inout [Float]) {
        guard !v.isEmpty else { return }
        var ss: Float = 0
        vDSP_svesq(v, 1, &ss, vDSP_Length(v.count))
        var norm = ss.squareRoot()
        if norm > 1e-6 { vDSP_vsdiv(v, 1, &norm, &v, 1, vDSP_Length(v.count)) }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }

    /// Assigns `Speaker 1…N` (or AX/voiceprint names) to single-track segments using pure-Accelerate CMVN-MFCC + F0 clustering.
    public static func attributeRemoteTurns(segments: [TimedSegment], samples: [Float],
                                            hints: [SpeakerHint], savedProfiles: [VoiceprintEntry],
                                            defaultLabel: String = "Speaker 1") -> [TimedSegment] {
        attributeTurnsCore(segments: segments, hints: hints, savedProfiles: savedProfiles, defaultLabel: defaultLabel) { seg in
            extractStats(samples: samples, startSec: seg.start, endSec: seg.end)
        }
    }

    /// Streaming/windowed attribution that reads only one turn window at a time via `AVAudioFile.framePosition`.
    public static func attributeRemoteTurns(segments: [TimedSegment], audioURL: URL,
                                            hints: [SpeakerHint], savedProfiles: [VoiceprintEntry],
                                            defaultLabel: String = "Speaker 1") -> [TimedSegment] {
        let reader = WindowedAudioFile(url: audioURL)
        return attributeTurnsCore(segments: segments, hints: hints, savedProfiles: savedProfiles, defaultLabel: defaultLabel) { seg in
            guard let reader else { return (0, []) }
            return extractStats(reader: reader, startSec: seg.start, endSec: seg.end)
        }
    }

    /// Enrolls voiceprint centroids from the top clean turns (`>= minTurnSeconds`, default 1.5 s) per speaker.
    public static func enrollVoiceprints(segments: [TimedSegment], samples: [Float],
                                         minTurnSeconds: TimeInterval = 1.5, maxTurns: Int = 4) -> [String: [Float]] {
        enrollVoiceprintsCore(segments: segments, minTurnSeconds: minTurnSeconds, maxTurns: maxTurns) { seg in
            extractStats(samples: samples, startSec: seg.start, endSec: seg.end)
        }
    }

    /// Windowed voiceprint enrollment reading only selected clean turns (`>= minTurnSeconds`, default 1.5 s) from disk.
    public static func enrollVoiceprints(segments: [TimedSegment], audioURL: URL,
                                         minTurnSeconds: TimeInterval = 1.5, maxTurns: Int = 4) -> [String: [Float]] {
        guard let reader = WindowedAudioFile(url: audioURL) else { return [:] }
        return enrollVoiceprintsCore(segments: segments, minTurnSeconds: minTurnSeconds, maxTurns: maxTurns) { seg in
            extractStats(reader: reader, startSec: seg.start, endSec: seg.end)
        }
    }

    private static func enrollVoiceprintsCore(segments: [TimedSegment], minTurnSeconds: TimeInterval, maxTurns: Int,
                                              extract: (TimedSegment) -> (count: Int, sum: [Float])) -> [String: [Float]] {
        var out: [String: [Float]] = [:]
        for lbl in Set(segments.map(\.speaker)) where !lbl.isEmpty {
            let cleanTurns = segments.filter { seg in
                seg.speaker == lbl
                    && (seg.end - seg.start) >= minTurnSeconds
                    && !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.sorted { a, b in
                if a.lowConfidence.count != b.lowConfidence.count {
                    return a.lowConfidence.count < b.lowConfidence.count
                }
                return (a.end - a.start) > (b.end - b.start)
            }.prefix(maxTurns)

            var totalCount = 0
            var combinedSum: [Float] = []
            for turn in cleanTurns {
                let stats = extract(turn)
                guard stats.count >= 25 else { continue }
                if combinedSum.isEmpty {
                    combinedSum = stats.sum
                } else {
                    vDSP_vadd(combinedSum, 1, stats.sum, 1, &combinedSum, 1, vDSP_Length(combinedSum.count))
                }
                totalCount += stats.count
            }
            if totalCount > 0, !combinedSum.isEmpty {
                var c = Float(totalCount)
                vDSP_vsdiv(combinedSum, 1, &c, &combinedSum, 1, vDSP_Length(combinedSum.count))
                normalizeL2(&combinedSum)
                out[lbl] = combinedSum
            }
        }
        return out
    }

    private static func attributeTurnsCore(segments: [TimedSegment],
                                           hints: [SpeakerHint], savedProfiles: [VoiceprintEntry],
                                           defaultLabel: String,
                                           extract: (TimedSegment) -> (count: Int, sum: [Float])) -> [TimedSegment] {
        guard !segments.isEmpty else { return [] }
        var features: [TurnFeatures] = segments.map { seg in
            let stats = extract(seg)
            var raw = stats.sum
            if stats.count > 0 {
                var c = Float(stats.count)
                vDSP_vsdiv(raw, 1, &c, &raw, 1, vDSP_Length(raw.count))
                normalizeL2(&raw)
            }
            let matchedHints = Set(hints.filter { $0.offsetSeconds >= seg.start - 0.3 && $0.offsetSeconds <= seg.end + 0.2 }.map(\.name))
            return TurnFeatures(frameCount: stats.count, frameSum: stats.sum, rawCentroid: raw,
                                hintName: matchedHints.count == 1 ? matchedHints.first : nil)
        }

        let voicedIndices = features.indices.filter { features[$0].frameCount >= 25 }
        guard voicedIndices.count >= 2, let dims = features[voicedIndices[0]].frameSum.count as Int?, dims > 0 else {
            return segments.enumerated().map { idx, seg in
                var copy = seg
                copy.speaker = features[idx].hintName ?? matchVoiceprint(features[idx].rawCentroid, in: savedProfiles) ?? defaultLabel
                return copy
            }
        }

        // Guard against over-splitting 1-on-1 calls BEFORE CMVN mean subtraction (same speaker yields negative CMVN cosine).
        var minRawPairCos: Float = 1.0
        for a in voicedIndices {
            for b in voicedIndices where b > a {
                minRawPairCos = min(minRawPairCos, cosine(features[a].rawCentroid, features[b].rawCentroid))
            }
        }
        guard minRawPairCos < 0.85 else {
            let sharedName = features.compactMap(\.hintName).first
                ?? features.compactMap { matchVoiceprint($0.rawCentroid, in: savedProfiles) }.first
                ?? defaultLabel
            return segments.enumerated().map { i, seg in
                var copy = seg
                copy.speaker = features[i].hintName ?? sharedName
                return copy
            }
        }

        // Compute CMVN global mean directly from per-turn sums: O(turns) RAM instead of storing all frames.
        var totalFrames = 0
        var globalMean = [Float](repeating: 0, count: dims)
        for i in voicedIndices {
            totalFrames += features[i].frameCount
            vDSP_vadd(globalMean, 1, features[i].frameSum, 1, &globalMean, 1, vDSP_Length(dims))
        }
        var totalF = Float(max(1, totalFrames))
        vDSP_vsdiv(globalMean, 1, &totalF, &globalMean, 1, vDSP_Length(dims))

        for i in features.indices where features[i].frameCount > 0 {
            var turnMean = [Float](repeating: 0, count: dims)
            var nf = Float(features[i].frameCount)
            vDSP_vsdiv(features[i].frameSum, 1, &nf, &turnMean, 1, vDSP_Length(dims))
            var centered = [Float](repeating: 0, count: dims)
            vDSP_vsub(globalMean, 1, turnMean, 1, &centered, 1, vDSP_Length(dims))
            normalizeL2(&centered)
            features[i].cmvnCentroid = centered
        }

        // O(N^2) exact centroid-cosine clustering: maintain unnormalized dot-product sums P[i,j] = <S_i, S_j>
        // so cosine(normalizeL2(S_i), normalizeL2(S_j)) matches clusterCentroid() identically without O(N^3) scans.
        let mCount = voicedIndices.count
        var dotMatrix = [Float](repeating: 0, count: mCount * mCount)
        var simMatrix = [Float](repeating: -2, count: mCount * mCount)
        var sqNorm = [Float](repeating: 0, count: mCount)
        var invNorm = [Float](repeating: 0, count: mCount)
        for i in 0..<mCount {
            let cA = features[voicedIndices[i]].cmvnCentroid
            let selfDot = cosine(cA, cA)
            dotMatrix[i * mCount + i] = selfDot
            sqNorm[i] = selfDot
            invNorm[i] = selfDot > 1e-12 ? 1.0 / selfDot.squareRoot() : 0
        }
        for i in 0..<mCount {
            let cA = features[voicedIndices[i]].cmvnCentroid
            for j in (i + 1)..<mCount {
                let d = cosine(cA, features[voicedIndices[j]].cmvnCentroid)
                dotMatrix[i * mCount + j] = d
                dotMatrix[j * mCount + i] = d
                let s = d * invNorm[i] * invNorm[j]
                simMatrix[i * mCount + j] = s
                simMatrix[j * mCount + i] = s
            }
        }
        var memberLists: [[Int]] = voicedIndices.map { [$0] }
        var active = [Bool](repeating: true, count: mCount)
        var activeCount = mCount

        while activeCount > 1 {
            var bestI = 0, bestJ = 1
            var bestSim: Float = -2
            for i in 0..<mCount where active[i] {
                let rowOff = i * mCount
                for j in (i + 1)..<mCount where active[j] {
                    let s = simMatrix[rowOff + j]
                    if s > bestSim { bestSim = s; bestI = i; bestJ = j }
                }
            }
            guard bestSim >= 0.10 else { break }
            let rowI = bestI * mCount
            let rowJ = bestJ * mCount
            let newSq = sqNorm[bestI] + sqNorm[bestJ] + 2 * dotMatrix[rowI + bestJ]
            sqNorm[bestI] = newSq
            let invI: Float = newSq > 1e-12 ? 1.0 / newSq.squareRoot() : 0
            invNorm[bestI] = invI
            dotMatrix[rowI + bestI] = newSq
            for k in 0..<mCount where active[k] && k != bestI && k != bestJ {
                let d = dotMatrix[rowI + k] + dotMatrix[rowJ + k]
                dotMatrix[rowI + k] = d
                dotMatrix[k * mCount + bestI] = d
                let s = d * invI * invNorm[k]
                simMatrix[rowI + k] = s
                simMatrix[k * mCount + bestI] = s
            }
            memberLists[bestI].append(contentsOf: memberLists[bestJ])
            memberLists[bestJ].removeAll()
            active[bestJ] = false
            activeCount -= 1
        }

        var clusters = (0..<mCount).filter { active[$0] }.map { memberLists[$0] }
        clusters.sort { ($0.min() ?? 0) < ($1.min() ?? 0) }
        var clusterLabels: [Int: String] = [:]
        var nextSpeakerNum = 1
        for (cIdx, members) in clusters.enumerated() {
            if let axName = mostCommon(members.compactMap { features[$0].hintName }) {
                clusterLabels[cIdx] = axName
            } else if let vpName = matchVoiceprint(clusterCentroid(members, features: features, useCMVN: false), in: savedProfiles) {
                clusterLabels[cIdx] = vpName
            } else {
                clusterLabels[cIdx] = "Speaker \(nextSpeakerNum)"
                nextSpeakerNum += 1
            }
        }

        var assigned: [Int: String] = [:]
        for (cIdx, members) in clusters.enumerated() {
            for m in members { assigned[m] = clusterLabels[cIdx] }
        }

        let clusterCMYNCentroids = clusters.map { clusterCentroid($0, features: features, useCMVN: true) }
        return segments.indices.map { i in
            var seg = segments[i]
            if let explicit = features[i].hintName {
                seg.speaker = explicit
            } else if let lbl = assigned[i] {
                seg.speaker = lbl
            } else if !features[i].cmvnCentroid.isEmpty {
                let bestCluster = clusterCMYNCentroids.indices.max {
                    cosine(features[i].cmvnCentroid, clusterCMYNCentroids[$0])
                        < cosine(features[i].cmvnCentroid, clusterCMYNCentroids[$1])
                }
                seg.speaker = bestCluster.flatMap { clusterLabels[$0] } ?? defaultLabel
            } else {
                seg.speaker = defaultLabel
            }
            return seg
        }
    }

    private static func clusterCentroid(_ indices: [Int], features: [TurnFeatures], useCMVN: Bool) -> [Float] {
        let vecs = indices.map { useCMVN ? features[$0].cmvnCentroid : features[$0].rawCentroid }.filter { !$0.isEmpty }
        guard let first = vecs.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vecs { vDSP_vadd(sum, 1, v, 1, &sum, 1, vDSP_Length(first.count)) }
        normalizeL2(&sum)
        return sum
    }

    private static func matchVoiceprint(_ rawCentroid: [Float], in profiles: [VoiceprintEntry]) -> String? {
        guard !rawCentroid.isEmpty, !profiles.isEmpty else { return nil }
        let scored = profiles.map { ($0.name, cosine(rawCentroid, $0.vector)) }.sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= 0.86 else { return nil }
        if scored.count > 1 && best.1 - scored[1].1 < 0.06 { return nil }
        return best.0
    }

    private static func mostCommon(_ items: [String]) -> String? {
        guard !items.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for item in items { counts[item, default: 0] += 1 }
        return counts.max(by: { $0.value < $1.value })?.key
    }

    /// Merges Track A and Track B turns in chronological order, collapsing short gaps from the same speaker.
    public static func mergeTimeline(you: [TimedSegment], remote: [TimedSegment]) -> [TimedSegment] {
        let sorted = (you + remote).filter { !$0.text.isEmpty }.sorted {
            $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start
        }
        var out: [TimedSegment] = []
        for seg in sorted {
            if var prev = out.last, prev.speaker == seg.speaker, seg.start - prev.end < 1.2 {
                var mergedLow = prev.lowConfidence
                var seenLow = Set(mergedLow.map { $0.lowercased() })
                for w in seg.lowConfidence where mergedLow.count < 6 {
                    if seenLow.insert(w.lowercased()).inserted {
                        mergedLow.append(w)
                    }
                }
                prev = TimedSegment(start: prev.start, end: max(prev.end, seg.end),
                                    text: SpeechEngine.join(prev.text, seg.text),
                                    alternatives: Array((prev.alternatives + seg.alternatives).prefix(6)),
                                    speaker: prev.speaker,
                                    lowConfidence: mergedLow)
                out[out.count - 1] = prev
            } else {
                out.append(seg)
            }
        }
        return out
    }
}
