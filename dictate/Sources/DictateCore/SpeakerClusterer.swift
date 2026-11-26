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

    // MARK: - Audio Loading & Echo Bleed Suppression

    public static func loadMono16k(_ url: URL) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return [] }
        let target = MeetingRecorder.targetFormat
        let srcFmt = file.processingFormat
        let needsConvert = srcFmt.sampleRate != target.sampleRate || srcFmt.channelCount != 1
        let converter = needsConvert ? AVAudioConverter(from: srcFmt, to: target) : nil
        let chunkFrames: AVAudioFrameCount = 32_768
        var samples: [Float] = []

        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(file.length - file.framePosition)
            let toRead = min(chunkFrames, remaining)
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: toRead) else { break }
            do { try file.read(into: inBuf, frameCount: toRead) } catch { break }
            guard inBuf.frameLength > 0 else { break }

            if let converter {
                let ratio = target.sampleRate / max(1, srcFmt.sampleRate)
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
                    samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(outBuf.frameLength)))
                }
            } else if let ch = inBuf.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(inBuf.frameLength)))
            }
        }
        return samples
    }

    /// Suppresses Track A ("You") segments caused by speaker output bleeding back into the Mac mic.
    public static func suppressEchoBleed(youSegments: [TimedSegment], otherSegments: [TimedSegment],
                                         youSamples: [Float], otherSamples: [Float]) -> [TimedSegment] {
        guard !youSegments.isEmpty else { return [] }
        guard !youSamples.isEmpty, !otherSamples.isEmpty else { return youSegments }
        return youSegments.filter { seg in
            !isBleedSegment(seg, youSamples: youSamples, otherSamples: otherSamples, otherSegments: otherSegments)
        }
    }

    private static func isBleedSegment(_ seg: TimedSegment, youSamples: [Float], otherSamples: [Float],
                                       otherSegments: [TimedSegment]) -> Bool {
        let s0 = max(0, Int(seg.start * sampleRate))
        let s1 = min(youSamples.count, otherSamples.count, Int(seg.end * sampleRate))
        let windowLen = min(4800, s1 - s0)
        guard windowLen >= 400 else { return false }

        let aSlice = Array(youSamples[s0..<(s0 + windowLen)])
        let bStart = max(0, s0 - 160)
        let bEnd = min(otherSamples.count, s0 + windowLen + 1280)
        guard bEnd - bStart >= windowLen else { return false }
        let bSlice = Array(otherSamples[bStart..<bEnd])

        let rmsA = rms(aSlice)
        let rmsB = rms(Array(otherSamples[s0..<(s0 + windowLen)]))
        guard rmsB > rmsA * 0.45, rmsB > 0.005 else { return false }

        let maxCorr = maxLagCorrelation(sigA: aSlice, refB: bSlice, step: 16)
        if rmsB > rmsA * 0.85 && maxCorr >= 0.45 { return true }

        let overlappingOther = otherSegments.filter { o in
            o.end >= seg.start - 0.8 && o.start <= seg.end + 0.8
        }.map(\.text).joined(separator: " ")
        return tokenJaccard(seg.text, overlappingOther) >= 0.65
    }

    private static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var ss: Float = 0
        vDSP_svesq(x, 1, &ss, vDSP_Length(x.count))
        return (ss / Float(x.count)).squareRoot()
    }

    private static func maxLagCorrelation(sigA: [Float], refB: [Float], step: Int) -> Float {
        let len = min(sigA.count, 3200)
        guard len > 0 else { return 0 }
        var ssA: Float = 0
        vDSP_svesq(sigA, 1, &ssA, vDSP_Length(len))
        guard ssA > 1e-8 else { return 0 }

        var best: Float = 0
        let maxLag = max(0, refB.count - len)
        sigA.withUnsafeBufferPointer { aPtr in
            refB.withUnsafeBufferPointer { bPtr in
                for lag in stride(from: 0, through: maxLag, by: max(1, step)) {
                    var dot: Float = 0
                    var ssB: Float = 0
                    vDSP_dotpr(aPtr.baseAddress!, 1, bPtr.baseAddress! + lag, 1, &dot, vDSP_Length(len))
                    vDSP_svesq(bPtr.baseAddress! + lag, 1, &ssB, vDSP_Length(len))
                    let denom = (ssA * ssB).squareRoot()
                    if denom > 1e-8 { best = max(best, abs(dot) / denom) }
                }
            }
        }
        return best
    }

    private static func tokenJaccard(_ a: String, _ b: String) -> Double {
        let sa = Set(Eval.words(a)), sb = Set(Eval.words(b))
        guard !sa.isEmpty, !sb.isEmpty else { return 0 }
        return Double(sa.intersection(sb).count) / Double(sa.union(sb).count)
    }

    // MARK: - Accelerate MFCC + Pitch F0 Extraction & Clustering

    struct TurnFeatures {
        let frames: [[Float]]
        let rawCentroid: [Float]
        var cmvnCentroid: [Float] = []
        var hintName: String?
    }

    private final class FilterbankCache {
        let fb: [[Float]]
        let dct: [[Float]]
        let win: [Float]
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
        }
    }

    private static let dspCache = FilterbankCache()

    public static func extractVector(samples: [Float], startSec: TimeInterval, endSec: TimeInterval) -> [Float] {
        extractFrames(samples: samples, startSec: startSec, endSec: endSec).first.map { _ in
            let frames = extractFrames(samples: samples, startSec: startSec, endSec: endSec)
            return meanNormalized(frames)
        } ?? []
    }

    private static func extractFrames(samples: [Float], startSec: TimeInterval, endSec: TimeInterval) -> [[Float]] {
        let s0 = max(0, Int(startSec * sampleRate))
        let s1 = min(samples.count, Int(endSec * sampleRate))
        guard s1 - s0 >= nfft, let dft = vDSP_DFT_zop_CreateSetup(nil, UInt(nfft), .FORWARD) else { return [] }
        defer { vDSP_DFT_DestroySetup(dft) }

        let im = [Float](repeating: 0, count: nfft)
        let cache = dspCache
        var frames: [[Float]] = []
        var x = [Float](repeating: 0, count: nfft)
        var outR = [Float](repeating: 0, count: nfft)
        var outI = [Float](repeating: 0, count: nfft)
        var powSpec = [Float](repeating: 0, count: nfft / 2 + 1)
        var melE = [Float](repeating: 0, count: nMels)

        samples.withUnsafeBufferPointer { bufPtr in
            let base = bufPtr.baseAddress!
            for start in stride(from: s0, to: s1 - nfft, by: hop) {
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
                var ceps = [Float](repeating: 0, count: nCeps + 1)
                for c in 0..<nCeps {
                    vDSP_dotpr(melE, 1, cache.dct[c], 1, &ceps[c], vDSP_Length(nMels))
                }
                // Normalized autocorrelation F0 estimate (70..350 Hz at 16 kHz)
                var bestLag = 100
                var bestR: Float = -1
                x.withUnsafeBufferPointer { xp in
                    let p = xp.baseAddress!
                    for lag in 45...228 {
                        var r: Float = 0
                        vDSP_dotpr(p, 1, p + lag, 1, &r, vDSP_Length(nfft - lag))
                        if r > bestR { bestR = r; bestLag = lag }
                    }
                }
                let f0Scaled = (16_000.0 / Float(bestLag) - 150.0) / 50.0
                ceps[nCeps] = bestR > 0.25 * ss ? f0Scaled * 4.0 : 0
                frames.append(ceps)
            }
        }
        return frames
    }

    static func normalizeL2(_ v: inout [Float]) {
        guard !v.isEmpty else { return }
        var ss: Float = 0
        vDSP_svesq(v, 1, &ss, vDSP_Length(v.count))
        var norm = ss.squareRoot()
        if norm > 1e-6 { vDSP_vsdiv(v, 1, &norm, &v, 1, vDSP_Length(v.count)) }
    }

    private static func meanNormalized(_ frames: [[Float]]) -> [Float] {
        guard let first = frames.first else { return [] }
        let dims = first.count
        var mean = [Float](repeating: 0, count: dims)
        for f in frames { vDSP_vadd(mean, 1, f, 1, &mean, 1, vDSP_Length(dims)) }
        var n = Float(frames.count)
        vDSP_vsdiv(mean, 1, &n, &mean, 1, vDSP_Length(dims))
        normalizeL2(&mean)
        return mean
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
        guard !segments.isEmpty else { return [] }
        var features: [TurnFeatures] = segments.map { seg in
            let frames = extractFrames(samples: samples, startSec: seg.start, endSec: seg.end)
            let raw = meanNormalized(frames)
            let matchedHints = Set(hints.filter { $0.offsetSeconds >= seg.start - 1.5 && $0.offsetSeconds <= seg.end + 0.5 }.map(\.name))
            return TurnFeatures(frames: frames, rawCentroid: raw, hintName: matchedHints.count == 1 ? matchedHints.first : nil)
        }

        let voicedIndices = features.indices.filter { features[$0].frames.count >= 25 }
        let allFrames = voicedIndices.flatMap { features[$0].frames }
        guard voicedIndices.count >= 2, let firstFrame = allFrames.first else {
            return segments.enumerated().map { idx, seg in
                var copy = seg
                copy.speaker = features[idx].hintName ?? matchVoiceprint(features[idx].rawCentroid, in: savedProfiles) ?? defaultLabel
                return copy
            }
        }

        // Compute CMVN global mean across voiced turns on this track to strip room/device EQ bias.
        let dims = firstFrame.count
        var globalMean = [Float](repeating: 0, count: dims)
        for f in allFrames { vDSP_vadd(globalMean, 1, f, 1, &globalMean, 1, vDSP_Length(dims)) }
        var total = Float(allFrames.count)
        vDSP_vsdiv(globalMean, 1, &total, &globalMean, 1, vDSP_Length(dims))

        for i in features.indices where !features[i].frames.isEmpty {
            var m = [Float](repeating: 0, count: dims)
            var centered = [Float](repeating: 0, count: dims)
            for f in features[i].frames {
                vDSP_vsub(globalMean, 1, f, 1, &centered, 1, vDSP_Length(dims))
                vDSP_vadd(m, 1, centered, 1, &m, 1, vDSP_Length(dims))
            }
            var n = Float(features[i].frames.count)
            vDSP_vsdiv(m, 1, &n, &m, 1, vDSP_Length(dims))
            normalizeL2(&m)
            features[i].cmvnCentroid = m
        }

        // Guard against over-splitting 1-on-1 calls when all voiced turns sound homogeneous.
        var minPairCos: Float = 1.0
        for a in voicedIndices {
            for b in voicedIndices where b > a {
                minPairCos = min(minPairCos, cosine(features[a].cmvnCentroid, features[b].cmvnCentroid))
            }
        }
        guard minPairCos < 0.0 else {
            let sharedName = features.compactMap(\.hintName).first
                ?? features.compactMap { matchVoiceprint($0.rawCentroid, in: savedProfiles) }.first
                ?? defaultLabel
            return segments.enumerated().map { i, seg in
                var copy = seg
                copy.speaker = features[i].hintName ?? sharedName
                return copy
            }
        }

        // Agglomerative cosine clustering over voiced turns (merge closest while similarity >= 0.10).
        var clusters: [[Int]] = voicedIndices.map { [$0] }
        while clusters.count > 1 {
            var bestI = 0, bestJ = 1
            var bestSim: Float = -2
            for i in 0..<clusters.count {
                let cA = clusterCentroid(clusters[i], features: features, useCMVN: true)
                for j in (i + 1)..<clusters.count {
                    let cB = clusterCentroid(clusters[j], features: features, useCMVN: true)
                    let sim = cosine(cA, cB)
                    if sim > bestSim { bestSim = sim; bestI = i; bestJ = j }
                }
            }
            guard bestSim >= 0.10 else { break }
            clusters[bestI].append(contentsOf: clusters[bestJ])
            clusters.remove(at: bestJ)
        }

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

        // Attach short (< 0.25s) unclustered segments to nearest CMVN cluster centroid or neighboring turn.
        return segments.indices.map { i in
            var seg = segments[i]
            if let explicit = features[i].hintName {
                seg.speaker = explicit
            } else if let lbl = assigned[i] {
                seg.speaker = lbl
            } else if !features[i].cmvnCentroid.isEmpty {
                let bestCluster = clusters.indices.max {
                    cosine(features[i].cmvnCentroid, clusterCentroid(clusters[$0], features: features, useCMVN: true))
                        < cosine(features[i].cmvnCentroid, clusterCentroid(clusters[$1], features: features, useCMVN: true))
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
                prev = TimedSegment(start: prev.start, end: max(prev.end, seg.end),
                                    text: SpeechEngine.join(prev.text, seg.text),
                                    alternatives: prev.alternatives + seg.alternatives,
                                    speaker: prev.speaker)
                out[out.count - 1] = prev
            } else {
                out.append(seg)
            }
        }
        return out
    }
}
