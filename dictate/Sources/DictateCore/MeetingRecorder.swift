@preconcurrency import AVFoundation
import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import ObjCGuard

public enum MeetingMode: String, Sendable, Codable {
    case call
    case inPerson
}

public struct MeetingSessionFiles: Sendable, Equatable {
    public let id: String
    public let folder: URL
    public let youURL: URL
    public let othersURL: URL?
    public let mode: MeetingMode
    public let appName: String
    public let bundleID: String?
    public let startedAt: Date
    public var endedAt: Date?

    public var durationSeconds: TimeInterval {
        (endedAt ?? Date()).timeIntervalSince(startedAt)
    }

    public init(id: String, folder: URL, youURL: URL, othersURL: URL?, mode: MeetingMode,
                appName: String, bundleID: String?, startedAt: Date, endedAt: Date? = nil) {
        self.id = id
        self.folder = folder
        self.youURL = youURL
        self.othersURL = othersURL
        self.mode = mode
        self.appName = appName
        self.bundleID = bundleID
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

/// Captures aligned dual-track meeting audio directly to 16 kHz mono .caf files on disk (0 AI RAM during calls).
/// Track A ("you.caf") comes from the microphone; Track B ("others.caf") comes from Core Audio process tap.
public final class MeetingRecorder: @unchecked Sendable {
    public static let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    /// Compact 16-bit PCM .caf settings (~1.9 MB/min per track) while keeping Float32 processing in memory.
    public static let cafFileSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000.0,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]

    public static var meetingsRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MiniDictate/meetings", isDirectory: true)
    }

    public var onTapSilenceDetected: (@Sendable () -> Void)?
    public var onLevel: (@Sendable (Float) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "local.mini.dictate.meeting.io", qos: .utility)
    private var session: MeetingSessionFiles?
    private var engine: AVAudioEngine?
    private var micConverter: AVAudioConverter?
    private var tapConverter: AVAudioConverter?
    private var youFile: AVAudioFile?
    private var othersFile: AVAudioFile?
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var pausedForDictation = false
    private var tapPeaks: [Float] = []
    private var silenceWarned = false
    private var tapWarningArmed = true

    public init() {}

    public var isRecording: Bool { lock.withLock { session != nil } }
    public var currentSession: MeetingSessionFiles? { lock.withLock { session } }

    /// Mutes mic ingestion (writing time-aligned zeros instead) while the user holds Fn for quick dictation.
    public func setPausedForDictation(_ paused: Bool) {
        lock.withLock { pausedForDictation = paused }
    }

    // MARK: - Pure Testable Helpers

    public static func convertTo16kMono(_ buffer: AVAudioPCMBuffer, using existing: AVAudioConverter?) -> (AVAudioPCMBuffer?, AVAudioConverter?) {
        guard buffer.frameLength > 0 else { return (nil, existing) }
        if buffer.format.sampleRate == targetFormat.sampleRate,
           buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatFloat32 {
            return (copyFloatBuffer(buffer), existing)
        }
        let conv = (existing?.inputFormat == buffer.format)
            ? existing
            : AVAudioConverter(from: buffer.format, to: targetFormat)
        guard let conv else { return (nil, existing) }
        let ratio = targetFormat.sampleRate / max(1, buffer.format.sampleRate)
        let cap = max(64, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: cap) else { return (nil, conv) }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return err == nil && out.frameLength > 0 ? (out, conv) : (nil, conv)
    }

    static func copyFloatBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let src = buffer.floatChannelData?[0], let dst = copy.floatChannelData?[0] else { return nil }
        copy.frameLength = buffer.frameLength
        dst.update(from: src, count: Int(buffer.frameLength))
        return copy
    }

    public static func zeroedBuffer(matching buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let z = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        z.frameLength = buffer.frameLength
        if let ch = z.floatChannelData {
            for c in 0..<Int(z.format.channelCount) {
                memset(ch[c], 0, Int(z.frameLength) * MemoryLayout<Float>.size)
            }
        }
        return z
    }

    public static func peakAmplitude(_ buffer: AVAudioPCMBuffer) -> Float {
        let n = Int(buffer.frameLength)
        guard n > 0, let ch = buffer.floatChannelData?[0] else { return 0 }
        var peak: Float = 0
        vDSP_maxmgv(ch, 1, &peak, vDSP_Length(n))
        return peak
    }

    /// Detects denied System Audio Recording permission (which returns noErr and feeds exact digital silence).
    public static func isSustainedDigitalSilence(peaks: [Float], activeOutput: Bool, minSamples: Int = 60) -> Bool {
        activeOutput && peaks.count >= minSamples && peaks.allSatisfy { $0 == 0 }
    }

    public static func aggregateDeviceDescription(tapUUID: String, uid: String) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "MiniDictateTap",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUUID,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
    }

    public static func audioProcessObjects() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    public static func audioObjectIDs(forPIDs pids: [pid_t]) -> [AudioObjectID] {
        let wanted = Set(pids.filter { $0 > 0 })
        guard !wanted.isEmpty else { return [] }
        return audioProcessObjects().filter { obj in
            var pid: pid_t = 0
            var size = UInt32(MemoryLayout<pid_t>.size)
            var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid) == noErr && wanted.contains(pid)
        }
    }

    static func tapStreamFormat(_ tap: AudioObjectID) -> AVAudioFormat? {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd) == noErr else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }

    // MARK: - Recording Lifecycle

    public func start(mode: MeetingMode, appName: String, bundleID: String?,
                      rootDirectory: URL? = nil,
                      activeOutputCheck: (@Sendable () -> Bool)? = nil) throws -> MeetingSessionFiles {
        guard !isRecording else {
            throw NSError(domain: "MiniDictate.Meeting", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "A meeting recording is already in progress."])
        }
        let id = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = (rootDirectory ?? Self.meetingsRoot).appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let youURL = folder.appendingPathComponent("you.caf")
        let othersURL: URL? = mode == .call ? folder.appendingPathComponent("others.caf") : nil

        do {
            let yFile = try AVAudioFile(forWriting: youURL, settings: Self.cafFileSettings,
                                        commonFormat: .pcmFormatFloat32, interleaved: false)
            let oFile: AVAudioFile? = try othersURL.map {
                try AVAudioFile(forWriting: $0, settings: Self.cafFileSettings,
                                commonFormat: .pcmFormatFloat32, interleaved: false)
            }
            let files = MeetingSessionFiles(id: id, folder: folder, youURL: youURL, othersURL: othersURL,
                                            mode: mode, appName: appName, bundleID: bundleID, startedAt: Date())

            lock.withLock {
                self.session = files
                self.youFile = yFile
                self.othersFile = oFile
                self.micConverter = nil
                self.tapConverter = nil
                self.pausedForDictation = false
                self.tapPeaks = []
                self.silenceWarned = false
                self.tapWarningArmed = (mode == .call)
            }

            try startMicrophone()
            if mode == .call {
                try startSystemTap(bundleID: bundleID, activeOutputCheck: activeOutputCheck)
            }
            return files
        } catch {
            cleanupSync(deleteFolder: true)
            throw error
        }
    }

    public func stop() async -> MeetingSessionFiles? {
        var finished = lock.withLock { () -> MeetingSessionFiles? in
            guard var s = session else { return nil }
            s.endedAt = Date()
            return s
        }
        teardownAudioHardware()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writeQueue.async { cont.resume() }
        }
        lock.withLock {
            youFile = nil
            othersFile = nil
            micConverter = nil
            tapConverter = nil
            session = nil
        }
        let fallbackEnd = Date()
        if finished?.endedAt == nil { finished?.endedAt = fallbackEnd }
        return finished
    }

    public func cancel() async {
        let folder = lock.withLock { session?.folder }
        _ = await stop()
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func cleanupSync(deleteFolder: Bool) {
        let folder = lock.withLock { session?.folder }
        teardownAudioHardware()
        writeQueue.sync {
            lock.withLock {
                youFile = nil
                othersFile = nil
                micConverter = nil
                tapConverter = nil
                session = nil
            }
        }
        if deleteFolder, let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func startMicrophone() throws {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let system = AudioDevices.defaultInput
        let prefer = UserDefaults.standard.object(forKey: "preferBuiltInMic") as? Bool ?? true
        if prefer, let builtIn = AudioDevices.builtInInput,
           MicPolicy.useBuiltIn(defaultTransport: system.flatMap(AudioDevices.transport), prefer: true, builtInAvailable: true),
           var id = Optional(builtIn), let unit = input.audioUnit {
            _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
                                     UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "MiniDictate.Meeting", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone unavailable (\(Int(format.sampleRate)) Hz)."])
        }
        var tapErr: NSError?
        let installed = MDCatchException({
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.handleMicBuffer(buffer)
            }
        }, &tapErr)
        guard installed else {
            throw tapErr ?? NSError(domain: "MiniDictate.Meeting", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to install meeting mic tap."])
        }
        eng.prepare()
        var startErr: NSError?
        var swiftErr: Error?
        let started = MDCatchException({
            do { try eng.start() } catch { swiftErr = error }
        }, &startErr)
        guard started, swiftErr == nil else {
            input.removeTap(onBus: 0)
            throw swiftErr ?? startErr ?? NSError(domain: "MiniDictate.Meeting", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to start meeting mic engine."])
        }
        lock.withLock { engine = eng }
    }

    private func handleMicBuffer(_ buffer: AVAudioPCMBuffer) {
        if let onLevel, let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            vDSP_svesq(ch, 1, &sum, vDSP_Length(buffer.frameLength))
            let rms = (sum / Float(buffer.frameLength)).squareRoot()
            onLevel(min(1, max(0, (20 * log10(max(rms, 1e-6)) + 50) / 40)))
        }
        let paused = lock.withLock { pausedForDictation }
        let (converted, nextConv) = lock.withLock {
            Self.convertTo16kMono(buffer, using: micConverter)
        }
        lock.withLock { if let nextConv { micConverter = nextConv } }
        guard let converted else { return }
        let payload = paused ? (Self.zeroedBuffer(matching: converted) ?? converted) : converted
        writeQueue.async { [weak self] in
            guard let self else { return }
            let file = self.lock.withLock { self.youFile }
            try? file?.write(from: payload)
        }
    }

    private func startSystemTap(bundleID: String?, activeOutputCheck: (@Sendable () -> Bool)?) throws {
        let myPID = NSRunningApplication.current.processIdentifier
        let excluded = Self.audioObjectIDs(forPIDs: [myPID])
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        desc.name = "MiniDictateMeetingTap"

        var createdTap: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTap)
        guard tapStatus == noErr, createdTap != kAudioObjectUnknown else {
            throw NSError(domain: "MiniDictate.Meeting", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create system audio tap (\(tapStatus))."])
        }
        guard let format = Self.tapStreamFormat(createdTap) else {
            AudioHardwareDestroyProcessTap(createdTap)
            throw NSError(domain: "MiniDictate.Meeting", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read system tap audio format."])
        }

        let aggUID = UUID().uuidString
        let aggDesc = Self.aggregateDeviceDescription(tapUUID: desc.uuid.uuidString, uid: aggUID)
        var createdAgg: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAgg)
        guard aggStatus == noErr, createdAgg != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTap)
            throw NSError(domain: "MiniDictate.Meeting", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create tap aggregate device (\(aggStatus))."])
        }

        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAgg, nil) { [weak self] _, inInputData, _, _, _ in
            self?.handleTapAudioList(inInputData, format: format, activeOutputCheck: activeOutputCheck)
        }
        guard ioStatus == noErr, let procID else {
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            throw NSError(domain: "MiniDictate.Meeting", code: 8,
                          userInfo: [NSLocalizedDescriptionKey: "Could not register tap IOProc (\(ioStatus))."])
        }

        let startStatus = AudioDeviceStart(createdAgg, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(createdAgg, procID)
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            throw NSError(domain: "MiniDictate.Meeting", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "Could not start tap capture (\(startStatus))."])
        }

        lock.withLock {
            tapID = createdTap
            aggDeviceID = createdAgg
            ioProcID = procID
        }
    }

    private func handleTapAudioList(_ bufferListPtr: UnsafePointer<AudioBufferList>, format: AVAudioFormat,
                                    activeOutputCheck: (@Sendable () -> Bool)?) {
        let abList = bufferListPtr.pointee
        guard abList.mNumberBuffers > 0 else { return }
        let buf = abList.mBuffers
        let bytesPerFrame = max(1, Int(format.streamDescription.pointee.mBytesPerFrame))
        let frames = Int(buf.mDataByteSize) / bytesPerFrame
        guard frames > 0, let mData = buf.mData,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        if let dst = pcm.audioBufferList.pointee.mBuffers.mData {
            memcpy(dst, mData, Int(buf.mDataByteSize))
        }

        let peak = Self.peakAmplitude(pcm)
        var fireSilence = false
        lock.withLock {
            if tapWarningArmed && !silenceWarned {
                tapPeaks.append(peak)
                if peak > 0 {
                    tapWarningArmed = false
                    tapPeaks.removeAll(keepingCapacity: false)
                } else if tapPeaks.count >= 60 {
                    let outActive = activeOutputCheck?() ?? false
                    if Self.isSustainedDigitalSilence(peaks: tapPeaks, activeOutput: outActive, minSamples: 60) {
                        silenceWarned = true
                        fireSilence = true
                    } else {
                        tapPeaks.removeFirst(30)
                    }
                }
            }
        }
        if fireSilence { onTapSilenceDetected?() }

        let (converted, nextConv) = lock.withLock {
            Self.convertTo16kMono(pcm, using: tapConverter)
        }
        lock.withLock { if let nextConv { tapConverter = nextConv } }
        guard let converted else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            let file = self.lock.withLock { self.othersFile }
            try? file?.write(from: converted)
        }
    }

    private func teardownAudioHardware() {
        let (eng, agg, proc, tap) = lock.withLock { () -> (AVAudioEngine?, AudioObjectID, AudioDeviceIOProcID?, AudioObjectID) in
            let res = (engine, aggDeviceID, ioProcID, tapID)
            engine = nil
            aggDeviceID = kAudioObjectUnknown
            ioProcID = nil
            tapID = kAudioObjectUnknown
            return res
        }
        if let eng {
            var ignore: NSError?
            _ = MDCatchException({
                eng.inputNode.removeTap(onBus: 0)
                eng.stop()
            }, &ignore)
        }
        if agg != kAudioObjectUnknown, let proc {
            _ = AudioDeviceStop(agg, proc)
            _ = AudioDeviceDestroyIOProcID(agg, proc)
        }
        if agg != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(agg)
        }
        if tap != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tap)
        }
    }
}
