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

    /// Removes orphaned temporary folders on launch when keeping audio is off, or caps retained folders when on.
    public static func pruneMeetingsFolder(keepAudio: Bool, maxKeptFolders: Int = 10, rootDirectory: URL? = nil) {
        let root = rootDirectory ?? meetingsRoot
        guard let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let dirs = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        if !keepAudio {
            for d in dirs { try? FileManager.default.removeItem(at: d) }
        } else {
            for old in dirs.dropFirst(maxKeptFolders) { try? FileManager.default.removeItem(at: old) }
        }
    }

    public var onTapSilenceDetected: (@Sendable () -> Void)? {
        get { lock.withLock { _onTapSilenceDetected } }
        set { lock.withLock { _onTapSilenceDetected = newValue } }
    }
    public var onLevel: (@Sendable (Float) -> Void)? {
        get { lock.withLock { _onLevel } }
        set { lock.withLock { _onLevel = newValue } }
    }
    public var onError: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onError } }
        set { lock.withLock { _onError = newValue } }
    }

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "local.mini.dictate.meeting.io", qos: .userInitiated)
    private let tapQueue = DispatchQueue(label: "local.mini.dictate.meeting.tap", qos: .userInteractive)
    private var _onTapSilenceDetected: (@Sendable () -> Void)?
    private var _onLevel: (@Sendable (Float) -> Void)?
    private var _onError: (@Sendable (String) -> Void)?

    private var session: MeetingSessionFiles?
    private var stopping = false
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var pausedForDictation = false
    private var callOutputActive = false
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?

    // Owned strictly by `writeQueue` — zero lock contention in conversion or disk IO.
    private var qYouFile: AVAudioFile?
    private var qOthersFile: AVAudioFile?
    private var qMicConverter: AVAudioConverter?
    private var qTapConverter: AVAudioConverter?
    private var qSessionStartNs: UInt64 = 0
    private var qYouFramesWritten: Int = 0
    private var qOthersFramesWritten: Int = 0
    private var qZeroTapFrames: Int = 0
    private var qSilenceWarned = false
    private var qTapWarningArmed = true

    public init() {}

    public var isRecording: Bool { lock.withLock { session != nil && !stopping } }
    public var currentSession: MeetingSessionFiles? { lock.withLock { session } }

    /// Mutes mic ingestion (writing time-aligned zeros instead) while the user holds Fn for quick dictation.
    public func setPausedForDictation(_ paused: Bool) {
        lock.withLock { pausedForDictation = paused }
    }

    /// Updated off-thread by CallMonitor so tap silence detection never performs HAL IPC inside audio callbacks.
    public func setCallOutputActive(_ active: Bool) {
        lock.withLock { callOutputActive = active }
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
        conv.downmix = true   // mix multi-channel audio instead of dropping non-left channels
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
        zeroedBuffer(frameCount: Int(buffer.frameLength), format: buffer.format)
    }

    public static func zeroedBuffer(frameCount: Int, format: AVAudioFormat = targetFormat) -> AVAudioPCMBuffer? {
        guard frameCount > 0, let z = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return nil }
        z.frameLength = AVAudioFrameCount(frameCount)
        if let ch = z.floatChannelData {
            for c in 0..<Int(z.format.channelCount) {
                memset(ch[c], 0, frameCount * MemoryLayout<Float>.size)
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

    /// Detects denied System Audio Recording permission (>= 3.0s = 48,000 samples of exact zeros while call output plays).
    public static func isSustainedDigitalSilence(zeroFrames: Int, activeOutput: Bool, minFrames: Int = 48_000) -> Bool {
        activeOutput && zeroFrames >= minFrames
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

    private static func nanosecondsToSeconds(_ startNs: UInt64, _ endNs: UInt64) -> Double {
        guard endNs > startNs else { return 0 }
        return Double(endNs - startNs) / 1_000_000_000.0
    }

    // MARK: - Recording Lifecycle

    public func start(mode: MeetingMode, appName: String, bundleID: String?,
                      rootDirectory: URL? = nil,
                      initialOutputActive: Bool = false) throws -> MeetingSessionFiles {
        let canStart = lock.withLock { () -> Bool in
            guard session == nil, !stopping else { return false }
            return true
        }
        guard canStart else {
            throw NSError(domain: "MiniDictate.Meeting", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "A meeting recording is already in progress."])
        }

        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let id = df.string(from: Date()).replacingOccurrences(of: ":", with: "-")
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
            let t0Ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

            lock.withLock {
                self.session = files
                self.stopping = false
                self.pausedForDictation = false
                self.callOutputActive = initialOutputActive
            }
            writeQueue.sync {
                self.qYouFile = yFile
                self.qOthersFile = oFile
                self.qMicConverter = nil
                self.qTapConverter = nil
                self.qSessionStartNs = t0Ns
                self.qYouFramesWritten = 0
                self.qOthersFramesWritten = 0
                self.qZeroTapFrames = 0
                self.qSilenceWarned = false
                self.qTapWarningArmed = (mode == .call)
            }

            try startMicrophone()
            if mode == .call {
                try startSystemTap()
            }
            return files
        } catch {
            cleanupSync(deleteFolder: true)
            throw error
        }
    }

    public func stop() async -> MeetingSessionFiles? {
        // Atomically claim session upfront so concurrent stop() calls are strictly idempotent.
        let finished = lock.withLock { () -> MeetingSessionFiles? in
            guard !stopping, var s = session else { return nil }
            stopping = true
            s.endedAt = Date()
            session = nil
            return s
        }
        guard let finished else { return nil }
        teardownAudioHardware()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writeQueue.async {
                self.qYouFile = nil
                self.qOthersFile = nil
                self.qMicConverter = nil
                self.qTapConverter = nil
                cont.resume()
            }
        }
        lock.withLock { stopping = false }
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
        let folder = lock.withLock { () -> URL? in
            let f = session?.folder
            session = nil
            stopping = false
            return f
        }
        teardownAudioHardware()
        writeQueue.sync {
            qYouFile = nil
            qOthersFile = nil
            qMicConverter = nil
            qTapConverter = nil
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
                guard let self else { return }
                let capturedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let paused = self.lock.withLock { self.pausedForDictation }
                if let copy = Self.copyAnyPCMBuffer(buffer) {
                    if let levelCb = self.onLevel, let ch = copy.floatChannelData?[0], copy.frameLength > 0, !paused {
                        var sum: Float = 0
                        vDSP_svesq(ch, 1, &sum, vDSP_Length(copy.frameLength))
                        let rms = (sum / Float(copy.frameLength)).squareRoot()
                        levelCb(min(1, max(0, (20 * log10(max(rms, 1e-6)) + 50) / 40)))
                    }
                    self.writeQueue.async { [weak self] in
                        self?.processMicOnWriteQueue(copy, capturedNs: capturedNs, paused: paused)
                    }
                }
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

        let obs = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: eng, queue: nil) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.writeQueue.async { [weak self] in
                guard let self, self.isRecording else { return }
                self.restartMicEngine()
            }
        }
        lock.withLock {
            if let oldObs = configObserver { NotificationCenter.default.removeObserver(oldObs) }
            engine = eng
            configObserver = obs
        }
    }

    private func restartMicEngine() {
        let old = lock.withLock { () -> (AVAudioEngine?, NSObjectProtocol?) in
            let r = (engine, configObserver)
            engine = nil; configObserver = nil
            return r
        }
        if let obs = old.1 { NotificationCenter.default.removeObserver(obs) }
        if let eng = old.0 {
            var ignore: NSError?
            _ = MDCatchException({ eng.inputNode.removeTap(onBus: 0); eng.stop() }, &ignore)
        }
        do {
            try startMicrophone()
        } catch {
            onError?(error.localizedDescription)
        }
    }

    private func processMicOnWriteQueue(_ buffer: AVAudioPCMBuffer, capturedNs: UInt64, paused: Bool) {
        guard let file = qYouFile else { return }
        let (converted, nextConv) = Self.convertTo16kMono(buffer, using: qMicConverter)
        qMicConverter = nextConv
        guard let converted else { return }

        // Pad any elapsed gap (e.g. startup skew or mic device change) so You & Others stay sample-aligned.
        let elapsedSamples = Int(Self.nanosecondsToSeconds(qSessionStartNs, capturedNs) * 16_000)
        let missing = elapsedSamples - qYouFramesWritten - Int(converted.frameLength)
        if missing > 400 {
            writeZeroFrames(min(missing, 16_000 * 60), to: file, counter: &qYouFramesWritten)
        }
        let payload = paused ? (Self.zeroedBuffer(matching: converted) ?? converted) : converted
        if (try? file.write(from: payload)) != nil {
            qYouFramesWritten += Int(payload.frameLength)
        }
    }

    private func startSystemTap() throws {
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

        // Passing `tapQueue` executes the block off the real-time HAL IO thread.
        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAgg, tapQueue) { [weak self] _, inInputData, _, _, _ in
            self?.handleTapAudioList(inInputData, format: format, capturedNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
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

    private func handleTapAudioList(_ bufferListPtr: UnsafePointer<AudioBufferList>, format: AVAudioFormat, capturedNs: UInt64) {
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard let firstBuf = srcList.first, firstBuf.mDataByteSize > 0 else { return }
        let bytesPerFrame = max(1, Int(format.streamDescription.pointee.mBytesPerFrame))
        let frames = Int(firstBuf.mDataByteSize) / bytesPerFrame
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        let dstList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for i in 0..<min(srcList.count, dstList.count) {
            let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if let srcData = srcList[i].mData, let dstData = dstList[i].mData, bytes > 0 {
                memcpy(dstData, srcData, bytes)
            }
        }
        writeQueue.async { [weak self] in
            self?.processTapOnWriteQueue(pcm, capturedNs: capturedNs)
        }
    }

    private func processTapOnWriteQueue(_ pcm: AVAudioPCMBuffer, capturedNs: UInt64) {
        guard let file = qOthersFile else { return }
        let (converted, nextConv) = Self.convertTo16kMono(pcm, using: qTapConverter)
        qTapConverter = nextConv
        guard let converted else { return }

        // Pad any startup/auto-start silence before the first remote audio buffer arrives.
        let elapsedSamples = Int(Self.nanosecondsToSeconds(qSessionStartNs, capturedNs) * 16_000)
        let missing = elapsedSamples - qOthersFramesWritten - Int(converted.frameLength)
        if missing > 400 {
            writeZeroFrames(min(missing, 16_000 * 300), to: file, counter: &qOthersFramesWritten)
        }

        let peak = Self.peakAmplitude(converted)
        if qTapWarningArmed && !qSilenceWarned {
            if peak > 0 {
                qTapWarningArmed = false
                qZeroTapFrames = 0
            } else {
                qZeroTapFrames += Int(converted.frameLength)
                let outActive = lock.withLock { callOutputActive }
                if Self.isSustainedDigitalSilence(zeroFrames: qZeroTapFrames, activeOutput: outActive) {
                    qSilenceWarned = true
                    onTapSilenceDetected?()
                }
            }
        }

        if (try? file.write(from: converted)) != nil {
            qOthersFramesWritten += Int(converted.frameLength)
        }
    }

    private func writeZeroFrames(_ count: Int, to file: AVAudioFile, counter: inout Int) {
        var remaining = count
        while remaining > 0 {
            let chunk = min(remaining, 16_000)
            guard let z = Self.zeroedBuffer(frameCount: chunk, format: Self.targetFormat),
                  (try? file.write(from: z)) != nil else { break }
            counter += chunk
            remaining -= chunk
        }
    }

    private static func copyAnyPCMBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = buffer.frameLength
        guard frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: frames) else { return nil }
        copy.frameLength = frames
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for i in 0..<min(srcList.count, dstList.count) {
            let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if let s = srcList[i].mData, let d = dstList[i].mData, bytes > 0 {
                memcpy(d, s, bytes)
            }
        }
        return copy
    }

    private func teardownAudioHardware() {
        let (eng, obs, agg, proc, tap) = lock.withLock { () -> (AVAudioEngine?, NSObjectProtocol?, AudioObjectID, AudioDeviceIOProcID?, AudioObjectID) in
            let res = (engine, configObserver, aggDeviceID, ioProcID, tapID)
            engine = nil
            configObserver = nil
            aggDeviceID = kAudioObjectUnknown
            ioProcID = nil
            tapID = kAudioObjectUnknown
            return res
        }
        if let obs { NotificationCenter.default.removeObserver(obs) }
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
