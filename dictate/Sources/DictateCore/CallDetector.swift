import AppKit
import CoreAudio
import Foundation

/// Active conferencing call info detected from Core Audio running input processes + window titles.
public struct CallInfo: Equatable, Sendable {
    public let bundleID: String
    public let appName: String
    public let pid: pid_t
    public let windowTitle: String?

    public var key: String { "\(bundleID):\(pid)" }

    public init(bundleID: String, appName: String, pid: pid_t, windowTitle: String? = nil) {
        self.bundleID = bundleID
        self.appName = appName
        self.pid = pid
        self.windowTitle = windowTitle
    }
}

public struct SpeakerHint: Equatable, Sendable, Codable {
    public let offsetSeconds: TimeInterval
    public let name: String

    public init(offsetSeconds: TimeInterval, name: String) {
        self.offsetSeconds = offsetSeconds
        self.name = name
    }
}

/// Passive detector for desktop and browser audio/video calls + visible active-speaker cues (0 downloads).
public enum CallDetector {
    public static let nativeCallApps: [String: String] = [
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams": "Microsoft Teams",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.apple.FaceTime": "FaceTime",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.cisco.webexmeetingsapp": "Webex",
        "com.hnc.Discord": "Discord",
    ]

    public static let browserPrefixes: [(prefix: String, parentBundleID: String, displayName: String)] = [
        ("com.google.Chrome", "com.google.Chrome", "Google Chrome"),
        ("com.apple.Safari", "com.apple.Safari", "Safari"),
        ("com.apple.WebKit", "com.apple.Safari", "Safari"),
        ("company.thebrowser.Browser", "company.thebrowser.Browser", "Arc"),
        ("com.brave.Browser", "com.brave.Browser", "Brave"),
        ("org.mozilla.firefox", "org.mozilla.firefox", "Firefox"),
        ("com.microsoft.edgemac", "com.microsoft.edgemac", "Microsoft Edge"),
    ]

    private static let meetingTitleTokens = [
        "meet -", "meet.google", "google meet", "zoom meeting", "zoom workplace",
        "huddle", "microsoft teams", "teams.live", "webex", "facetime", "call with", "discord",
    ]

    private static let nonSpeakerUIWords: Set<String> = [
        "you", "me", "host", "co-host", "guest", "speaker", "muted", "unmuted", "speaking",
        "turn", "audio", "video", "chat", "participants", "settings", "unknown", "everyone",
        "present", "presenting", "recording", "captions", "live", "more", "options",
        "status", "note", "notes", "subject", "time", "duration", "elapsed", "warning",
        "error", "info", "google", "meet", "zoom", "microsoft", "teams",
    ]

    public static func parentAppBundleID(forProcessBundle rawBundle: String) -> String? {
        browserPrefixes.first(where: { rawBundle.hasPrefix($0.prefix) })?.parentBundleID
    }

    public static func isMeetingWindowTitle(_ title: String?) -> Bool {
        guard let low = title?.lowercased(), !low.isEmpty else { return false }
        return meetingTitleTokens.contains { low.contains($0) }
    }

    public static func classify(bundleID: String?, appName: String?, pid: pid_t, ownPID: pid_t,
                                windowTitles: [String], isRunningInput: Bool) -> CallInfo? {
        guard isRunningInput, pid > 0, pid != ownPID, let bundleID, !bundleID.isEmpty else { return nil }
        if bundleID == "local.mini.dictate" { return nil }
        if let name = nativeCallApps[bundleID] {
            return CallInfo(bundleID: bundleID, appName: name, pid: pid, windowTitle: windowTitles.first)
        }
        if let browser = browserPrefixes.first(where: { bundleID.hasPrefix($0.prefix) }) {
            guard let matchTitle = windowTitles.first(where: { isMeetingWindowTitle($0) }) else { return nil }
            let cleanApp = (appName?.isEmpty == false ? appName! : browser.displayName)
            return CallInfo(bundleID: browser.parentBundleID, appName: cleanApp, pid: pid, windowTitle: matchTitle)
        }
        return nil
    }

    /// Requires sustained active mic input for `delay` seconds before emitting a prompt, and suppresses re-prompts if dismissed.
    public struct Debouncer: Sendable {
        public let delay: TimeInterval
        private var currentKey: String?
        private var startedAt: Date?
        private var promptedKeys: Set<String> = []
        private var dismissedKeys: Set<String> = []

        public init(delay: TimeInterval = 4.0) {
            self.delay = delay
        }

        public mutating func step(detected: CallInfo?, at now: Date) -> CallInfo? {
            guard let call = detected else {
                currentKey = nil
                startedAt = nil
                promptedKeys.removeAll()
                dismissedKeys.removeAll()
                return nil
            }
            if dismissedKeys.contains(call.key) || promptedKeys.contains(call.key) {
                return nil
            }
            if currentKey != call.key {
                currentKey = call.key
                startedAt = now
                return nil
            }
            guard let startedAt, now.timeIntervalSince(startedAt) >= delay else {
                return nil
            }
            promptedKeys.insert(call.key)
            return call
        }

        public mutating func dismiss(_ call: CallInfo) {
            dismissedKeys.insert(call.key)
        }

        public mutating func reset() {
            currentKey = nil
            startedAt = nil
            promptedKeys.removeAll()
            dismissedKeys.removeAll()
        }
    }

    /// Extracts an active speaker display name from Zoom/Meet/Teams accessibility captions or speaking badges.
    public static func extractSpeakerHint(from texts: [String], ownName: String?) -> String? {
        let ownLow = ownName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ownTokens = Set((ownLow ?? "").split(whereSeparator: { !$0.isLetter }).map(String.init))
        // Walk reversed so the newest bottom caption or focused active badge beats stale earlier caption lines.
        for raw in texts.reversed() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line.count <= 160 else { continue }
            if let badgeRange = line.range(of: " is speaking", options: .caseInsensitive) {
                if let valid = cleanCandidateName(String(line[..<badgeRange.lowerBound]), ownLow: ownLow, ownTokens: ownTokens) {
                    return valid
                }
            }
            if line.lowercased().hasPrefix("speaking:") {
                let tail = String(line.dropFirst("speaking:".count))
                if let valid = cleanCandidateName(tail, ownLow: ownLow, ownTokens: ownTokens) { return valid }
            }
            if let colon = line.firstIndex(of: ":") {
                let prefix = String(line[..<colon])
                let after = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !after.isEmpty, !prefix.contains("/"), !prefix.contains("http"),
                   let valid = cleanCandidateName(prefix, ownLow: ownLow, ownTokens: ownTokens) {
                    return valid
                }
            }
        }
        return nil
    }

    private static func cleanCandidateName(_ raw: String, ownLow: String?, ownTokens: Set<String>) -> String? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]()")))
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard (1...3).contains(parts.count), trimmed.count >= 2, trimmed.count <= 40 else { return nil }
        guard parts.allSatisfy({ $0.first?.isLetter == true && $0.first?.isUppercase == true }) else { return nil }
        let low = trimmed.lowercased()
        if let ownLow, !ownLow.isEmpty, low == ownLow { return nil }
        if parts.count == 1, ownTokens.contains(low) { return nil }
        if parts.contains(where: { nonSpeakerUIWords.contains($0.lowercased()) }) { return nil }
        return trimmed
    }
}

/// Core Audio listener + background scanner that alerts Mini Dictate when a desktop or browser call starts or ends.
public final class CallMonitor: @unchecked Sendable {
    public var onCallPrompt: (@Sendable (CallInfo) -> Void)? {
        get { lock.withLock { _onCallPrompt } }
        set { lock.withLock { _onCallPrompt = newValue } }
    }
    public var onCallEnded: (@Sendable () -> Void)? {
        get { lock.withLock { _onCallEnded } }
        set { lock.withLock { _onCallEnded = newValue } }
    }
    public var onCallOutputStateChanged: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { _onCallOutputStateChanged } }
        set { lock.withLock { _onCallOutputStateChanged = newValue } }
    }

    private let lock = NSLock()
    private let scanQueue = DispatchQueue(label: "local.mini.dictate.callscan", qos: .utility)
    private var _onCallPrompt: (@Sendable (CallInfo) -> Void)?
    private var _onCallEnded: (@Sendable () -> Void)?
    private var _onCallOutputStateChanged: (@Sendable (Bool) -> Void)?
    private var timer: DispatchSourceTimer?
    private var debouncer = CallDetector.Debouncer(delay: 4.0)
    private var seenActiveCall = false
    private var lastCallSeenAt: Date?
    private var running = false
    private var processListener: AudioObjectPropertyListenerBlock?
    private var watchedProcessListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]

    public init() {}
    deinit { stop() }

    public func start() {
        stop()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scanQueue.async {
                self?.syncProcessListeners()
                self?.poll()
            }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, scanQueue, block)
        lock.withLock {
            running = true
            processListener = block
        }
        scanQueue.async { [weak self] in
            self?.syncProcessListeners()
            self?.poll()
        }
    }

    public func stop() {
        let (t, listener, procListeners) = lock.withLock {
            () -> (DispatchSourceTimer?, AudioObjectPropertyListenerBlock?, [AudioObjectID: AudioObjectPropertyListenerBlock]) in
            running = false
            let oldT = timer; timer = nil
            let oldL = processListener; processListener = nil
            let oldP = watchedProcessListeners; watchedProcessListeners.removeAll()
            debouncer.reset()
            seenActiveCall = false
            lastCallSeenAt = nil
            return (oldT, oldL, oldP)
        }
        t?.cancel()
        if let listener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, scanQueue, listener)
        }
        for (obj, pBlock) in procListeners {
            for sel in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                var addr = AudioObjectPropertyAddress(
                    mSelector: sel,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectRemovePropertyListenerBlock(obj, &addr, scanQueue, pBlock)
            }
        }
    }

    /// Attaches CoreAudio input/output listeners to current audio processes so idle calls need zero timer polling.
    private func syncProcessListeners() {
        guard lock.withLock({ running }) else { return }
        let currentObjs = Set(MeetingRecorder.audioProcessObjects())
        let existing = lock.withLock { Set(watchedProcessListeners.keys) }
        for removed in existing.subtracting(currentObjs) {
            if let pBlock = lock.withLock({ watchedProcessListeners.removeValue(forKey: removed) }) {
                for sel in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                    var addr = AudioObjectPropertyAddress(
                        mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
                    )
                    AudioObjectRemovePropertyListenerBlock(removed, &addr, scanQueue, pBlock)
                }
            }
        }
        for added in currentObjs.subtracting(existing) {
            guard lock.withLock({ running }) else { break }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scanQueue.async { self?.poll() }
            }
            for sel in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                var addr = AudioObjectPropertyAddress(
                    mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectAddPropertyListenerBlock(added, &addr, scanQueue, block)
            }
            let kept = lock.withLock { () -> Bool in
                guard running else { return false }
                watchedProcessListeners[added] = block
                return true
            }
            if !kept {
                for sel in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                    var addr = AudioObjectPropertyAddress(
                        mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
                    )
                    AudioObjectRemovePropertyListenerBlock(added, &addr, scanQueue, block)
                }
            }
        }
    }

    private func setDebounceTimerActive(_ active: Bool) {
        if active {
            let needsCreate = lock.withLock { running && timer == nil }
            guard needsCreate else { return }
            let t = DispatchSource.makeTimerSource(queue: scanQueue)
            t.schedule(deadline: .now() + 1.0, repeating: 1.5)
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            let stored = lock.withLock { () -> Bool in
                guard running, timer == nil else { return false }
                timer = t
                return true
            }
            if !stored { t.cancel() }
        } else {
            let old = lock.withLock { () -> DispatchSourceTimer? in
                let t = timer; timer = nil; return t
            }
            old?.cancel()
        }
    }

    public func dismiss(_ call: CallInfo) {
        lock.withLock { debouncer.dismiss(call) }
    }

    public func currentActiveCall() -> CallInfo? {
        scanProcesses().first
    }

    public func isCallOutputRunning() -> Bool {
        let objs = MeetingRecorder.audioProcessObjects()
        let ownPID = NSRunningApplication.current.processIdentifier
        for obj in objs {
            guard uint32Prop(obj, kAudioProcessPropertyIsRunningOutput) == 1 else { continue }
            guard let pid = pidProp(obj), pid != ownPID else { continue }
            let bid = bundleIDProp(obj) ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            if let bid, bid != "local.mini.dictate",
               (CallDetector.nativeCallApps[bid] != nil || CallDetector.parentAppBundleID(forProcessBundle: bid) != nil) {
                return true
            }
        }
        return false
    }

    private func poll() {
        guard lock.withLock({ running }) else { return }
        let found = scanProcesses().first
        let outRunning = isCallOutputRunning()
        onCallOutputStateChanged?(outRunning)
        let now = Date()

        let (prompt, ended, keepTimer): (CallInfo?, Bool, Bool) = lock.withLock {
            if found != nil {
                seenActiveCall = true
                lastCallSeenAt = now
            }
            let emitPrompt = debouncer.step(detected: found, at: now)
            // Require >= 8s sustained absence of input AND output before declaring the call ended.
            var didEnd = false
            if found == nil, !outRunning, seenActiveCall, let last = lastCallSeenAt, now.timeIntervalSince(last) >= 8.0 {
                seenActiveCall = false
                lastCallSeenAt = nil
                didEnd = true
            }
            return (emitPrompt, didEnd, found != nil || seenActiveCall)
        }
        setDebounceTimerActive(keepTimer)
        if let prompt { onCallPrompt?(prompt) }
        if ended { onCallEnded?() }
    }

    private func scanProcesses() -> [CallInfo] {
        let objs = MeetingRecorder.audioProcessObjects()
        let ownPID = NSRunningApplication.current.processIdentifier
        var runningAppsByBID: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let b = app.bundleIdentifier { runningAppsByBID[b] = app }
        }
        var results: [CallInfo] = []
        for obj in objs {
            guard uint32Prop(obj, kAudioProcessPropertyIsRunningInput) == 1,
                  let pid = pidProp(obj) else { continue }
            let rawBundle = bundleIDProp(obj) ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            var inspectPID = pid
            var appName = NSRunningApplication(processIdentifier: pid)?.localizedName
            if let rawBundle, let parentBID = CallDetector.parentAppBundleID(forProcessBundle: rawBundle) {
                if let parent = runningAppsByBID[parentBID] {
                    inspectPID = parent.processIdentifier
                    appName = parent.localizedName ?? appName
                }
            }
            let titles: [String] = {
                guard let rawBundle, CallDetector.parentAppBundleID(forProcessBundle: rawBundle) != nil else { return [] }
                return FocusProbe.windowTitles(pid: inspectPID)
            }()
            if let info = CallDetector.classify(bundleID: rawBundle, appName: appName, pid: inspectPID,
                                                ownPID: ownPID, windowTitles: titles, isRunningInput: true) {
                results.append(info)
            }
        }
        return results
    }

    private func pidProp(_ obj: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid) == noErr ? pid : nil
    }

    private func uint32Prop(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val) == noErr ? val : nil
    }

    private func bundleIDProp(_ obj: AudioObjectID) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr) == noErr,
              let cfStr else { return nil }
        return cfStr.takeRetainedValue() as String
    }
}
