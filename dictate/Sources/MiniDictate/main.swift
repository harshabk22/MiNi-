import AppKit
import ServiceManagement
@preconcurrency import AVFoundation
import DictateCore

// Mini Dictate — two ways to dictate with the Fn/🌐 key:
//  • Hold Fn, speak, release            → push-to-talk
//  • Tap Fn 3 times, speak hands-free   → tap Fn once to stop (stops by itself after 1 minute)
// The text is pasted where your cursor is; if no text box is selected it waits in a small card with Copy.
// Fn + any other key (arrows, F-keys…) keeps working normally. Mini Dictate only listens; it never blocks keys.

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = DictateController()
app.delegate = controller
app.run()

private let diagLock = NSLock()

/// Setup diagnostics: permission status and dictation outcomes (counts only — never your words or keys typed).
func diag(_ line: String) {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]   // ms: event order
    let entry = "\(f.string(from: Date())) \(line)\n"
    diagLock.withLock {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MiniDictate")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("diagnostics.log")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(entry.data(using: .utf8)!); try? h.close() }
        else { try? entry.write(to: url, atomically: true, encoding: .utf8) }
    }
}

final class DictateController: NSObject, NSApplicationDelegate, NSMenuDelegate, @unchecked Sendable {
    static let fnKeys: Set<Int64> = [63, 179]     // Fn (63) / Globe 🌐 (179)
    static let escapeKey: Int64 = 53
    static let holdDelay = 0.35                   // hold this long → push-to-talk
    static let tapMax = 0.30                      // shorter than this = a tap
    static let tripleWindow = 1.2                 // 3 taps within this many seconds → hands-free
    var handsFreeSeconds: Int {
        let raw = UserDefaults.standard.object(forKey: "handsFreeSeconds") as? Int ?? 180
        return min(600, max(30, raw))
    }

    var statusItem: NSStatusItem!
    let hud = DictateHUD()
    let recognizer = LiveRecognizer()
    let fnWatcher = FnKeyWatcher()
    var tap: CFMachPort?
    var vocab: [String] = []
    var replacements: [Vocabulary.Replacement] = []
    var snippets: [Vocabulary.Snippet] = []
    var useAI = UserDefaults.standard.object(forKey: "useAI") as? Bool ?? false   // off: rules keep your words best (eval/BASELINE.md)
    var cleanRewrite = UserDefaults.standard.object(forKey: "cleanRewrite") as? Bool ?? false   // off: keep your own words
    var formatStyle: DictateCore.FormatStyle { cleanRewrite ? .polish : .literal }
    var sounds = UserDefaults.standard.bool(forKey: "sounds")
    let historyStore = HistoryStore()
    var history: [HistoryEntry] = []
    var status = "Ready"

    // key + recording state
    var keyIsDown = false
    var otherKeyPressed = false
    var fnDownAt = Date.distantPast
    var taps: [Date] = []
    var pending: DispatchWorkItem?
    var recording = false { didSet { DispatchQueue.main.async { self.refreshIcon() } } }
    var handsFree = false
    var ignoreNextFnUp = false
    var countdown: Timer?
    var secondsLeft = 0
    var targetApp: NSRunningApplication?
    var pendingApp: NSRunningApplication?
    var savedFocusElement: AXUIElement?
    var pendingFocusElement: AXUIElement?
    var savedCursorContext: CursorContext?
    var pendingCursorContext: CursorContext?
    var pressSeq: UInt64 = 0
    var activeSessionSeq: UInt64 = 0
    var dictationSeq: UInt64 = 0
    var swallowPasteLastUp = false
    var pastingLast = false
    var startedAt = Date()
    /// Key held to dictate: Fn (default) or Right ⌥, for people who keep Fn/🌐 for macOS.
    var useRightOption: Bool { UserDefaults.standard.bool(forKey: "useRightOption") }
    var triggerName: String { useRightOption ? "Right ⌥" : "Fn" }
    var micOpen = false
    var micRestarts = 0               // microphone restarts in this dictation (device or rate changed)
    var appleDictationAtPress: Double?   // Apple Dictation's last-used time when the key went down
    var appleDictationFiredFromKey = false
    var fnUpAt = Date.distantPast      // when the dictation key came up (to spot Escapes macOS sends on release)
    var fnFlagAt = Date.distantPast    // 🌐 down as seen by the keyboard event tap
    var swallowEscapeUp = false        // the matching key-up of an Escape we swallowed

    // meeting note-taker state (0 AI RAM while recording)
    let meetingRecorder = MeetingRecorder()
    let callMonitor = CallMonitor()
    var autoDetectCalls: Bool { UserDefaults.standard.object(forKey: "autoDetectCalls") as? Bool ?? true }
    var keepMeetingAudio: Bool { UserDefaults.standard.bool(forKey: "keepMeetingAudio") }
    var meetingTimer: Timer?
    var meetingAXTimer: Timer?
    var meetingHints: [SpeakerHint] = []
    var activeMeetingCall: CallInfo?
    var meetingStartedAt: Date?
    var stoppingMeeting = false
    var renameWindow: RenameSpeakersWindow?

    // MARK: launch

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        refreshIcon()
        let menu = NSMenu(); menu.delegate = self; statusItem.menu = menu
        Vocabulary.ensureUserFile()
        reloadVocab()
        history = historyStore.load()
        AIFormatter.shared.prewarm()
        Task.detached(priority: .utility) { await SpeechEngine.prewarmAudioAssets() }
        recognizer.onPartial = { [weak self] t in DispatchQueue.main.async { self?.hud.updatePartial(t) } }
        recognizer.onLevel = { [weak self] l in DispatchQueue.main.async { self?.hud.updateLevel(l) } }
        recognizer.onMicrophoneChanged = { [weak self] in DispatchQueue.main.async { self?.microphoneChanged() } }
        recognizer.onAudioError = { [weak self] err in
            DispatchQueue.main.async {
                diag("listening failed: \(err.localizedDescription)")
                guard let self else { return }
                // A restart after the microphone changed failed: keep and deliver what was already heard.
                if self.recording, (self.recognizer.currentSession?.framesReceived ?? 0) > 0 {
                    self.finishRecording()
                    return
                }
                let wasRecording = self.recording
                self.micOpen = false
                self.meetingRecorder.setPausedForDictation(false)
                if let old = self.recognizer.detach() { Task { await old.cancel() } }
                if wasRecording {
                    self.recording = false; self.handsFree = false; self.countdown?.invalidate()
                    self.savedFocusElement = nil; self.savedCursorContext = nil
                    self.status = "Ready"
                    self.hud.showNote("Couldn't start the microphone", seconds: 3)
                }
            }
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if !CGPreflightListenEventAccess() { CGRequestListenEventAccess() }
        installTap()
        fnWatcher.onChange = { [weak self] down in if self?.useRightOption == false { self?.fnChanged(down: down) } }
        let hidOK = fnWatcher.start()
        diag("start accessibility=\(AXIsProcessTrusted()) inputMonitoring=\(CGPreflightListenEventAccess()) fnWatcher=\(hidOK) fnSetting=\(FocusProbe.fnKeySystemAction) appleDictation=\(FocusProbe.appleDictationEnabled)")
        configureMeetings()
        if !permissionsOK { startSetupGuide(); return }
        if UserDefaults.standard.bool(forKey: "justGranted") {
            UserDefaults.standard.set(false, forKey: "justGranted")
            hud.showNote("Ready — hold Fn to talk", seconds: 3)
        }
        if FocusProbe.fnConflict && !useRightOption { showFnSettingCard() }
        enableOpenAtLoginOnce()
    }

    /// Opened again while already running (Spotlight, Finder, Launchpad): say so, since the menu-bar icon
    /// can be hidden behind the notch on a full menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if permissionsOK { hud.showNote("Mini Dictate is running — hold Fn to talk", seconds: 3) }
        else { startSetupGuide() }
        return false
    }

    // MARK: open at login (on by default after setup; switch off in the menu or System Settings → Login Items)

    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func enableOpenAtLoginOnce() {
        guard !UserDefaults.standard.bool(forKey: "loginItemSet") else { return }
        UserDefaults.standard.set(true, forKey: "loginItemSet")
        do { try SMAppService.mainApp.register() } catch { diag("open at login failed: \(error)") }
    }

    @objc func toggleOpenAtLogin() {
        do {
            if opensAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            diag("open at login toggle failed: \(error)")
            open("x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        }
    }

    /// macOS also reacts to 🌐 (dictation / emoji / input source). Only you can change that setting; we explain once.
    /// Shown only for a conflict that is true right now: the 🌐 setting read live, or Apple Dictation seen starting
    /// during one of your key presses. Never because a setting merely exists.
    func showFnSettingCard(dictationFired: Bool = false) {
        var fixes: [String] = []
        let action = FocusProbe.fnKeySystemAction
        if action != 0 {
            let what = action < 0 ? "does macOS's default action (emoji or input switch)"
                : ["", "switches input source", "opens Emoji & Symbols", "starts Apple Dictation"][min(action, 3)]
            fixes.append("Pressing 🌐 also \(what). Keyboard → “Press 🌐 key to” → Do Nothing.")
        }
        if dictationFired {
            fixes.append("Apple Dictation just started from this key too. Keyboard → Dictation → Shortcut → pick one without 🌐, or turn Dictation off.")
        }
        guard !fixes.isEmpty else { return }
        hud.showSetup("macOS also uses the 🌐 key",
                      body: fixes.joined(separator: "\n"),
                      button: "Open Keyboard Settings", action: { [weak self] in
                          self?.openKeyboardSettings(); self?.hud.hide()
                      }, second: ("Not now", { [weak self] in self?.hud.hide() }))
    }

    // MARK: permissions (only you can grant these; Mini Dictate guides and restarts itself when they change)

    var permissionsOK: Bool { AXIsProcessTrusted() && CGPreflightListenEventAccess() }
    var setupTimer: Timer?

    func startSetupGuide() {
        var missing: [String] = []
        if !CGPreflightListenEventAccess() { missing.append("Input Monitoring") }
        if !AXIsProcessTrusted() { missing.append("Accessibility") }
        status = "Needs \(missing.joined(separator: " and "))"
        hud.showSetup("Mini Dictate needs permission",
                      body: "Switch on “Mini Dictate” in Privacy & Security → \(missing.joined(separator: " and ")). "
                          + "Mini Dictate restarts by itself when it's done.",
                      button: "Open Settings", action: { [weak self] in self?.openMissingPane() },
                      second: ("Restart", { [weak self] in self?.relaunch() }))
        openMissingPane()
        let axAtStart = AXIsProcessTrusted()
        setupTimer?.invalidate()
        setupTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Input Monitoring is only re-read when an app starts, so restart as soon as anything changes.
            guard AXIsProcessTrusted() != axAtStart || CGPreflightListenEventAccess() else { return }
            self.setupTimer?.invalidate()
            diag("permission change detected — restarting")
            self.relaunch()
        }
    }

    func openMissingPane() {
        let pane = !CGPreflightListenEventAccess() ? "Privacy_ListenEvent" : "Privacy_Accessibility"
        open("x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.createsNewApplicationInstance = true
        UserDefaults.standard.set(true, forKey: "justGranted")
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: menu bar

    func refreshIcon() {
        guard let button = statusItem?.button else { return }
        if recording {
            button.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Mini Dictate Recording")
            button.contentTintColor = .systemRed
        } else if meetingRecorder.isRecording {
            button.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Mini Dictate Meeting Notes")
            button.contentTintColor = .systemOrange
        } else {
            button.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Mini Dictate")
            button.contentTintColor = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: "Mini Dictate", action: nil, keyEquivalent: "")
        header.attributedTitle = NSAttributedString(string: "Mini Dictate", attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
        menu.addItem(header)
        menu.addItem(withTitle: "Hold \(triggerName) to talk · tap \(triggerName) ×3 for hands-free", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        if (FocusProbe.fnConflict || appleDictationFiredFromKey) && !useRightOption {
            add(menu, "Turn off macOS's own 🌐 action…", #selector(openKeyboardSettings))
        }
        menu.addItem(.separator())
        if meetingRecorder.isRecording {
            add(menu, "Stop & Summarize Meeting Notes", #selector(stopMeetingFromMenu))
        } else {
            add(menu, "Start Meeting Notes (Call)", #selector(startCallMeetingFromMenu))
            add(menu, "Start In-Person Room Notes", #selector(startInPersonMeetingFromMenu))
        }
        add(menu, "Open Meetings Folder…", #selector(openMeetingsFolder))
        menu.addItem(.separator())
        let recent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if history.isEmpty { sub.addItem(withTitle: "Nothing yet", action: nil, keyEquivalent: "") }
        for (i, h) in history.prefix(10).enumerated() {
            let t = h.text.replacingOccurrences(of: "\n", with: " ")
            let item = NSMenuItem(title: String(t.prefix(50)) + (t.count > 50 ? "…" : ""), action: #selector(copyHistory(_:)), keyEquivalent: "")
            item.target = self; item.tag = i; item.toolTip = "Click to copy · \(h.app) · \(h.path)\nHeard: \(h.heard)"   // shows which step changed a word
            sub.addItem(item)
        }
        recent.submenu = sub; menu.addItem(recent)
        if !history.isEmpty {
            let raw = NSMenuItem(title: "Paste Last As Heard (no cleanup)  ⌃⌥⌘V", action: #selector(pasteLastAsHeardFromMenu), keyEquivalent: "")
            raw.target = self; raw.toolTip = "Pastes exactly what the speech model heard. Undo the cleaned version first with ⌘Z."
            menu.addItem(raw)
        }
        menu.addItem(.separator())
        toggle(menu, "Smart formatting", useAI && AIFormatter.shared.isAvailable, #selector(toggleAI))
        if useAI && AIFormatter.shared.isAvailable {
            toggle(menu, "Clean rewrite (humanize)", cleanRewrite, #selector(toggleCleanRewrite))
        }
        toggle(menu, "Use Vocab-Biased Dictation Engine", SpeechEngine.useDictation, #selector(toggleEngine))
        toggle(menu, "Auto-detect calls for meeting notes", autoDetectCalls, #selector(toggleAutoDetectCalls))
        toggle(menu, "Keep temp meeting audio", keepMeetingAudio, #selector(toggleKeepMeetingAudio))
        toggle(menu, "Sounds", sounds, #selector(toggleSounds))
        toggle(menu, "Use Right ⌥ instead of Fn", useRightOption, #selector(toggleTriggerKey))
        toggle(menu, "Use Mac microphone with headsets", UserDefaults.standard.object(forKey: "preferBuiltInMic") as? Bool ?? true,
               #selector(toggleBuiltInMic))
        toggle(menu, "Open at login", opensAtLogin, #selector(toggleOpenAtLogin))
        add(menu, "Names & words…", #selector(editVocab))
        add(menu, "Permissions…", #selector(openPermissions))
        menu.addItem(.separator())
        add(menu, "Quit Mini Dictate", #selector(quit), "q")
    }

    func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; menu.addItem(item)
    }
    func toggle(_ menu: NSMenu, _ title: String, _ on: Bool, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; item.state = on ? .on : .off
        menu.addItem(item)
    }
    func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    @objc func copyHistory(_ sender: NSMenuItem) {
        guard history.indices.contains(sender.tag) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(history[sender.tag].text, forType: .string)
    }
    @objc func toggleAI() { useAI.toggle(); UserDefaults.standard.set(useAI, forKey: "useAI") }
    @objc func toggleCleanRewrite() { cleanRewrite.toggle(); UserDefaults.standard.set(cleanRewrite, forKey: "cleanRewrite") }
    @objc func toggleEngine() {
        UserDefaults.standard.set(SpeechEngine.useDictation ? "speech" : "dictation", forKey: "engine")
        Task.detached(priority: .utility) { await SpeechEngine.prewarmAudioAssets() }
    }
    @objc func toggleAutoDetectCalls() {
        let next = !autoDetectCalls
        UserDefaults.standard.set(next, forKey: "autoDetectCalls")
        if next { callMonitor.start() } else { callMonitor.stop() }
    }
    @objc func toggleKeepMeetingAudio() { UserDefaults.standard.set(!keepMeetingAudio, forKey: "keepMeetingAudio") }
    @objc func startCallMeetingFromMenu() { startMeeting(mode: .call, call: callMonitor.currentActiveCall()) }
    @objc func startInPersonMeetingFromMenu() { startMeeting(mode: .inPerson, call: nil) }
    @objc func stopMeetingFromMenu() { stopMeeting() }
    @objc func openMeetingsFolder() {
        try? FileManager.default.createDirectory(at: MeetingSummarizer.archiveDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(MeetingSummarizer.archiveDirectory)
    }
    func reloadVocab() {
        let rules = Vocabulary.loadRules()
        vocab = rules.words; replacements = rules.replacements; snippets = rules.snippets
        if SpeechEngine.useDictation && SpeechEngine.useCustomLanguageModel {
            SpeechEngine.refreshCustomLanguageModelInBackground()
        }
    }
    @objc func toggleTriggerKey() {
        UserDefaults.standard.set(!useRightOption, forKey: "useRightOption")
        if recording { cancelRecording() }            // e.g. a hands-free dictation was running
        keyIsDown = false; pending?.cancel(); pending = nil; closeMic()
        hud.showNote("Hold \(triggerName) to dictate", seconds: 2)
    }
    @objc func toggleBuiltInMic() {
        let now = UserDefaults.standard.object(forKey: "preferBuiltInMic") as? Bool ?? true
        UserDefaults.standard.set(!now, forKey: "preferBuiltInMic")
    }
    @objc func toggleSounds() { sounds.toggle(); UserDefaults.standard.set(sounds, forKey: "sounds") }
    @objc func editVocab() { NSWorkspace.shared.open(Vocabulary.userFile) }
    @objc func openKeyboardSettings() { open("x-apple.systempreferences:com.apple.Keyboard-Settings.extension") }
    @objc func openPermissions() {
        for p in ["Privacy_Accessibility", "Privacy_ListenEvent", "Privacy_Microphone"] { open("x-apple.systempreferences:com.apple.preference.security?\(p)") }
    }
    @objc func quit() { NSApp.terminate(nil) }

    func play(_ name: String) { if sounds { NSSound(named: name)?.play() } }

    // MARK: keys (listen-only event tap: other keys + Esc; the Fn key itself comes from the hardware watcher)

    func installTap() {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<DictateController>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if me.handle(type: type, event: event) {
                return nil                                  // swallowed: the app never sees this key
            }
            return Unmanaged.passUnretained(event)
        }
        // Active (not listen-only) so the Escape macOS sends with 🌐 can be kept away from apps. Everything else
        // passes through untouched; if this app ever stalls, macOS disables the tap and keys keep working.
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: userInfo)
        if tap == nil {   // no Accessibility yet: listen-only still works (Escape can't be blocked until it's allowed)
            tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                    eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: userInfo)
            if tap != nil { diag("key tap: listen-only (Accessibility off) — can't block 🌐's Escape") }
        }
        guard let tap else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in if self?.tap == nil { self?.installTap() } }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Returns true to swallow the key (only Escapes that belong to Mini Dictate).
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == KeyPolicy.syntheticEventTag {
            return false
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp {
            if code == Self.escapeKey && swallowEscapeUp { swallowEscapeUp = false; return true }
            if code == 9 && swallowPasteLastUp { swallowPasteLastUp = false; return true }
            return false
        }
        if type == .keyDown {
            if code == 9 && swallowPasteLastUp {
                // Held shortcut (autorepeat) keeps ⌘; a plain "v" means its key-up was missed — don't eat it.
                if event.flags.contains(.maskCommand) { return true }
                swallowPasteLastUp = false
            }
            if Self.fnKeys.contains(code) || event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return false }
            if !recording && KeyPolicy.isPasteLastShortcut(code: code, flags: event.flags.rawValue) && !history.isEmpty {
                swallowPasteLastUp = true
                DispatchQueue.main.async { self.pasteLast() }
                return true
            }
            if !recording && KeyPolicy.isPasteHeardShortcut(code: code, flags: event.flags.rawValue) && !history.isEmpty {
                swallowPasteLastUp = true
                DispatchQueue.main.async { self.pasteLast(asHeard: true) }
                return true
            }
            // macOS sends an Escape by itself the instant 🌐 goes down (or up to ~0.5 s later): keep it away from
            // the app (WhatsApp / browsers / Electron would close the chat or drop the text cursor).
            let sinceFnDown = Date().timeIntervalSince(lastFnSignal)
            if !useRightOption, KeyPolicy.isAutoEscape(code: code, sinceFnDown: sinceFnDown, keyIsDown: keyIsDown, recording: recording) {
                diag("blocked macOS's automatic Escape after 🌐 (\(Int(sinceFnDown * 1000)) ms)")
                swallowEscapeUp = true; return true
            }
            if recording && code == Self.escapeKey { cancelRecording(); swallowEscapeUp = true; return true }  // Esc = cancel, ours
            if code == Self.escapeKey, !useRightOption, sinceFnDown >= 0, sinceFnDown < 1.5 {
                diag("Escape \(Int(sinceFnDown * 1000)) ms after 🌐 down (passed to the app)")
            }
            if code == Self.escapeKey, Date().timeIntervalSince(fnUpAt) < 1 {
                diag("Escape \(Int(Date().timeIntervalSince(fnUpAt) * 1000)) ms after the key came up (passed to the app)")
            }
            guard keyIsDown, !handsFree else { return false }
            otherKeyPressed = true                     // Fn + another key = a normal shortcut, not dictation
            if recording { cancelRecording() } else { pending?.cancel(); pending = nil; closeMic() }
            return false
        }
        // flagsChanged: remember when 🌐 went down as the app saw it (the hardware watcher's signal can arrive later)
        if Self.fnKeys.contains(code), event.flags.contains(.maskSecondaryFn) { lastFnSignal = Date() }
        // fallback for keyboards the hardware watcher can't see
        if useRightOption {
            if code == KeyPolicy.rightOptionKey { fnChanged(down: KeyPolicy.isRightOptionDown(flags: event.flags.rawValue)) }
            return false
        }
        guard Self.fnKeys.contains(code), !fnWatcher.isRunning else { return false }
        fnChanged(down: event.flags.contains(.maskSecondaryFn))
        return false
    }

    /// The later of the two Fn-down signals (hardware watcher, keyboard event).
    var lastFnSignal: Date {
        get { max(fnDownAt, fnFlagAt) }
        set { fnFlagAt = newValue }
    }

    /// Fn went down/up: hold → push-to-talk; 3 quick taps → hands-free; one tap during hands-free → stop.
    func fnChanged(down: Bool) {
        if down {
            guard !keyIsDown else { return }
            keyIsDown = true; otherKeyPressed = false; fnDownAt = Date()
            if !useRightOption { appleDictationAtPress = FocusProbe.appleDictationLastUsed }
            if recording && handsFree {               // tap to stop hands-free
                ignoreNextFnUp = true
                finishRecording(); return
            }
            // Snapshot the active app, typing bar, and cursor context immediately at key-down before Fn/focus glitches.
            pressSeq &+= 1
            let seq = pressSeq
            let appAtPress = NSWorkspace.shared.frontmostApplication
            pendingApp = appAtPress
            pendingFocusElement = nil
            pendingCursorContext = nil
            Task.detached(priority: .userInitiated) { [weak self] in
                let snap = FocusProbe.capturePressSnapshot(in: appAtPress)
                DispatchQueue.main.async {
                    guard let me = self, me.pressSeq == seq else { return }
                    me.pendingFocusElement = snap.element
                    me.pendingCursorContext = snap.context
                    if let ctx = snap.context {
                        let tempIDs = SpeechEngine.contextualIdentifiers(from: ctx)
                        if !tempIDs.isEmpty && me.micOpen {
                            me.recognizer.updateContext(vocab: me.vocab + tempIDs)
                        }
                    }
                    if me.recording && me.activeSessionSeq == seq {
                        if me.savedFocusElement == nil { me.savedFocusElement = snap.element }
                        if me.savedCursorContext == nil, let ctx = snap.context {
                            me.savedCursorContext = ctx
                            if me.useAI {
                                let tone = Tone.forApp(bundleID: me.targetApp?.bundleIdentifier)
                                let style = me.formatStyle, v = me.vocab
                                Task.detached(priority: .userInitiated) {
                                    AIFormatter.shared.prepare(tone: tone, style: style, context: ctx, vocabulary: v)
                                }
                            }
                        }
                    }
                }
            }
            openMic()                                 // starts off the main thread; thrown away if this is a tap or shortcut
            let work = DispatchWorkItem { [weak self] in self?.startRecording(handsFree: false) }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDelay, execute: work)
        } else {
            guard keyIsDown else { return }
            keyIsDown = false; fnUpAt = Date()
            if !useRightOption { checkAppleDictation(before: appleDictationAtPress) }
            pending?.cancel(); pending = nil
            if ignoreNextFnUp { ignoreNextFnUp = false; return }
            if recording && !handsFree { finishRecording(); return }
            // count quick taps for hands-free mode before deciding whether to clear press snapshot
            let quickTap = !recording && !otherKeyPressed && Date().timeIntervalSince(fnDownAt) < Self.tapMax
            if quickTap {
                let now = Date()
                taps = taps.filter { now.timeIntervalSince($0) < Self.tripleWindow } + [now]
                if taps.count >= 3 {
                    taps.removeAll()
                    startRecording(handsFree: true)
                    return
                }
            } else {
                taps.removeAll()
            }
            if !recording { closeMic(); pendingApp = nil; pendingFocusElement = nil; pendingCursorContext = nil }
        }
    }

    // MARK: dictation

    func startRecording(handsFree hf: Bool) {
        if !hf { guard keyIsDown, !otherKeyPressed, !recording else { return } }
        guard !recording else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            hud.showNote("Allow the microphone, then try again", seconds: 4)
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        default:
            hud.showSetup("Microphone is off", body: "Privacy & Security → Microphone → switch on “Mini Dictate”.",
                          button: "Open Settings", action: { [weak self] in
                              self?.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") })
            return
        }
        reloadVocab()
        recording = true; handsFree = hf; startedAt = Date()
        if meetingRecorder.isRecording { meetingRecorder.setPausedForDictation(true) }
        dictationSeq &+= 1
        activeSessionSeq = pressSeq
        targetApp = pendingApp ?? NSWorkspace.shared.frontmostApplication
        savedFocusElement = pendingFocusElement
        savedCursorContext = pendingCursorContext
        status = hf ? "Listening (hands-free)" : "Listening"
        hud.showListening(handsFree: hf, limitSeconds: handsFreeSeconds)
        play("Tink")
        if hf { startCountdown() }
        // Load the AI model while the user speaks (it is unloaded after a pause and would cost ~3.5 s at release).
        if useAI {
            let tone = Tone.forApp(bundleID: targetApp?.bundleIdentifier)
            let style = formatStyle, v = vocab, ctx = savedCursorContext
            Task.detached(priority: .userInitiated) {
                AIFormatter.shared.prepare(tone: tone, style: style, context: ctx, vocabulary: v)
            }
        }
        if !openMic() {
            recording = false; handsFree = false; countdown?.invalidate()
            meetingRecorder.setPausedForDictation(false)
            savedFocusElement = nil; savedCursorContext = nil
            status = "Ready"
            hud.showNote("Couldn't start the microphone", seconds: 3)
            return
        }
        diag("listening started (\(hf ? "hands-free" : "hold")) · hold confirmed \(Int(Date().timeIntervalSince(fnDownAt) * 1000)) ms after key · mic=\(recognizer.microphone) (start \(recognizer.lastStartMs) ms) · savedFocus=\(savedFocusElement != nil)")
    }

    /// Starts the microphone right away on LiveRecognizer's serial audio queue (non-blocking on the main thread).
    /// Audio is kept while the speech model loads. Returns false only if Microphone permission is not granted.
    @discardableResult
    func openMic() -> Bool {
        if micOpen { return true }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return false }
        do {
            let contextualVocab = vocab + SpeechEngine.contextualIdentifiers(from: pendingCursorContext ?? savedCursorContext)
            try recognizer.begin(vocab: contextualVocab); micOpen = true; micRestarts = 0
            if meetingRecorder.isRecording { meetingRecorder.setPausedForDictation(true) }
            watchMicrophone(session: recognizer.currentSession, attempt: 1)
            return true
        }
        catch {
            meetingRecorder.setPausedForDictation(false)
            diag("listening failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Throws away whatever was heard (tap, shortcut, Esc).
    /// Did Apple Dictation start because of this press? Checked shortly after release (it records its start time).
    func checkAppleDictation(before: Double?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.appleDictationFiredFromKey,
                  KeyPolicy.appleDictationFired(before: before, after: FocusProbe.appleDictationLastUsed) else { return }
            self.appleDictationFiredFromKey = true
            diag("Apple Dictation started during a 🌐 press")
            self.showFnSettingCard(dictationFired: true)
        }
    }

    /// No-audio watchdog: if the microphone delivers nothing within 0.6 s, restart it once on the system microphone;
    /// if it still delivers nothing, say so instead of returning an empty dictation later.
    func watchMicrophone(session: LiveSession?, attempt: Int) {
        guard let session else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.micOpen, self.recognizer.currentSession === session, session.framesReceived == 0 else { return }
            if attempt == 1 {
                diag("no audio from the microphone after 0.6 s — restarting it")
                do { try self.recognizer.restartMicrophone(preferBuiltIn: false); self.watchMicrophone(session: session, attempt: 2) }
                catch { diag("microphone restart failed: \(error.localizedDescription)") }
            } else {
                diag("still no audio from the microphone")
                if self.recording { self.hud.showNote("No sound from the microphone — check System Settings → Sound → Input", seconds: 4) }
            }
        }
    }

    /// The microphone changed while listening (headset plugged/unplugged, another app changed its rate): keep the
    /// dictation and continue on the new microphone; only if that fails, finish with what was heard.
    func microphoneChanged() {
        guard micOpen, let session = recognizer.currentSession else { return }
        micRestarts += 1
        diag("microphone changed while listening (restart \(micRestarts))")
        if micRestarts <= 3, (try? recognizer.restartMicrophone(preferBuiltIn: true)) != nil {
            watchMicrophone(session: session, attempt: 2)
            return
        }
        if recording { finishRecording() } else { closeMic() }
    }

    func closeMic() {
        guard micOpen else { return }
        micOpen = false
        if !recording { meetingRecorder.setPausedForDictation(false) }
        let session = recognizer.detach()          // detached now, so a new press can't be cancelled by this
        Task { await session?.cancel() }
    }

    func startCountdown() {
        let limit = handsFreeSeconds
        secondsLeft = limit
        countdown?.invalidate()
        countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.recording else { self?.countdown?.invalidate(); return }
            self.secondsLeft -= 1
            self.hud.updateTimer(secondsLeft: max(0, self.secondsLeft))
            if self.secondsLeft <= 0 { diag("hands-free reached \(limit)s — stopping"); self.finishRecording() }
        }
    }

    func cancelRecording() {
        recording = false; handsFree = false; countdown?.invalidate()
        meetingRecorder.setPausedForDictation(false)
        dictationSeq &+= 1
        pendingApp = nil; pendingFocusElement = nil; savedFocusElement = nil
        pendingCursorContext = nil; savedCursorContext = nil
        AIFormatter.shared.invalidatePrepared()
        status = "Ready"
        hud.showNote("Cancelled")
        closeMic()
    }

    @MainActor @objc func pasteLastAsHeardFromMenu() { pasteLast(asHeard: true) }

    /// Paste the last dictation again. asHeard: the raw transcript, before any cleanup or rewrite (undo a bad rewrite
    /// with ⌘Z, then ⌃⌥⌘V).
    @MainActor
    func pasteLast(asHeard: Bool = false) {
        guard !pastingLast, let entry = history.first else { return }
        let heardText = entry.heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = asHeard && !heardText.isEmpty
            ? HistoryEntry(text: heardText, heard: entry.heard, path: "as heard", app: entry.app, date: entry.date)
            : entry
        pastingLast = true
        let app = NSWorkspace.shared.frontmostApplication
        Task { @MainActor in
            defer { self.pastingLast = false }
            let focus = FocusProbe.focused(in: app)
            guard !focus.secure, !Paster.isSecureInputActive else {
                hud.showText(last.text, title: "Password field — not pasted")
                return
            }
            let finderNoField = app?.bundleIdentifier == "com.apple.finder" && !focus.editable
            guard !focus.knownNonText && !finderNoField && app != nil else {
                hud.showText(last.text, title: "No text box selected")
                return
            }
            let outcome = await Paster.paste(last.text, into: app, focusEditable: focus.editable)
            switch outcome {
            case .verified, .typed: hud.showPasted(text: last.text); play("Pop")
            case .sent:
                play("Pop")
                hud.showText(last.text, title: Delivery.unconfirmedTitle(app: app?.localizedName ?? "The app"), seconds: 10)
            default:
                hud.showText(last.text, title: "Last dictation (⌘V to paste)")
            }
        }
    }

    func finishRecording() {
        guard recording else { return }
        recording = false; handsFree = false; countdown?.invalidate()
        meetingRecorder.setPausedForDictation(false)
        hud.showWorking()
        let mySeq = dictationSeq
        let runStartedAt = startedAt
        let app = targetApp
        let savedFocus = savedFocusElement
        let ctx = savedCursorContext
        let tone = Tone.forApp(bundleID: app?.bundleIdentifier)
        let ai = useAI, style = formatStyle, vocab = self.vocab
        let reps = self.replacements, snips = self.snippets
        micOpen = false
        let releaseStartedAt = Date()
        let session = recognizer.detach()          // stops the mic now; the next press gets a fresh session
        Task {
            let finalizeStart = Date()
            let heardRes = await session?.finishWithMetadata() ?? (text: "", alternatives: [], lowConfidence: [])
            let finalizeMs = Int(Date().timeIntervalSince(finalizeStart) * 1000)
            let releaseToTranscriptMs = Int(Date().timeIntervalSince(releaseStartedAt) * 1000)
            let raw = heardRes.text
            diag(Delivery.stoppedLog(wordCount: raw.split(separator: " ").count,
                                     finalizeMs: finalizeMs,
                                     releaseToTranscriptMs: releaseToTranscriptMs))      // counts and ms only, never words
            guard !raw.isEmpty else {
                AIFormatter.shared.invalidatePrepared()
                let held = Date().timeIntervalSince(runStartedAt)
                await MainActor.run {
                    guard self.dictationSeq == mySeq, !self.recording else { return }
                    self.status = "Ready"
                    self.hud.showNote(Delivery.emptyNote(heldSeconds: held, key: self.triggerName), seconds: 2.5)
                }
                return
            }
            let rawResult = await DictateFormatter.format(raw, tone: tone, style: style, useAI: ai, vocabulary: vocab,
                                                          replacements: reps, snippets: snips, alternatives: heardRes.alternatives,
                                                          cursorContext: ctx, lowConfidence: heardRes.lowConfidence)
            let finalText = tone == .code ? rawResult.text
                : DictateFormatter.continuationAdjust(rawResult.text, beforeCursor: ctx?.beforeCursor, vocabulary: vocab)
            await self.deliver(rawResult.withText(finalText), heard: raw, to: app, savedFocus: savedFocus, seq: mySeq, startedAt: runStartedAt)
        }
    }

    /// Paste only if a text box has the cursor; otherwise keep it in the card for Copy.
    @MainActor
    func deliver(_ result: FormatResult, heard: String, to app: NSRunningApplication?,
                 savedFocus: AXUIElement? = nil, seq: UInt64, startedAt runStartedAt: Date) async {
        // If a newer dictation started while AI formatting ran, save to history without hijacking focus/HUD.
        if recording || micOpen || dictationSeq != seq {
            historyStore.append(HistoryEntry(text: result.text, heard: heard, path: result.path, app: app?.localizedName ?? "?", date: Date()),
                                to: &history)
            diag("result: \(result.path) · superseded by newer dictation · saved to history · \(String(format: "%.1f", Date().timeIntervalSince(runStartedAt)))s")
            // Not silent: if no new dictation took over the pop-up (e.g. a quick 🌐 tap), say where the text went.
            if !recording { status = "Last: saved to Recent"; hud.showNote("Saved to Recent — ⌃⌘V to paste", seconds: 3) }
            return
        }
        var focus = FocusProbe.focused(in: app)
        var repaired = false
        // If focus dropped off the typing bar onto a container/web area while pressing Fn, put the cursor back first.
        if !focus.editable, !focus.secure, !focus.knownNonText, app != nil {
            if let savedFocus, FocusProbe.restoreFocus(to: savedFocus, in: app) {
                try? await Task.sleep(nanoseconds: 50_000_000)
                focus = FocusProbe.focused(in: app)
                repaired = true
            } else if FocusProbe.focusSingleTextBox(in: app) {
                try? await Task.sleep(nanoseconds: 80_000_000)
                focus = FocusProbe.focused(in: app)
                repaired = true
            }
        }
        let finderNoField = app?.bundleIdentifier == "com.apple.finder" && !focus.editable
        var pasted = false
        var pasteOutcome = "skipped"
        if focus.secure || Paster.isSecureInputActive {
            hud.showText(result.text, title: "Password field — not pasted")
        } else if focus.knownNonText || finderNoField || app == nil {
            hud.showText(result.text, title: "No text box selected")
        } else {
            // Confirmed text box, OR an app that doesn't report its text boxes (WhatsApp, browsers, Electron…):
            // paste where the cursor is, and offer Copy for a moment in case that app ignored it.
            let outcome = await Paster.paste(result.text, into: app, focusEditable: focus.editable)
            pasteOutcome = "\(outcome)"
            switch outcome {
            case .verified, .typed: pasted = true; hud.showPasted(text: result.text); play("Pop")
            case .sent:   // sent, but not confirmed: show the words, keep them on the clipboard
                pasted = true; play("Pop")
                hud.showText(result.text, title: Delivery.unconfirmedTitle(app: app?.localizedName ?? "The app"), seconds: 10)
            case .noPermission:
                hud.showSetup("Not pasted — Accessibility is off",
                              body: "Switch on “Mini Dictate” in Accessibility to paste. Your text is in the menu → Recent.",
                              button: "Open Settings", action: { [weak self] in
                                  self?.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") })
            case .wrongApp: hud.showText(result.text, title: "\(app?.localizedName ?? "The app") didn't come back — copy it")
            case .secure: hud.showText(result.text, title: "Password field — not pasted")
            }
        }
        historyStore.append(HistoryEntry(text: result.text, heard: heard, path: result.path, app: app?.localizedName ?? "?", date: Date()),
                            to: &history)
        status = pasted ? "Last: pasted into \(app?.localizedName ?? "app")" : "Last: kept in pop-up"
        diag("result: \(result.path) · app=\(app?.bundleIdentifier ?? "?") · role=\(focus.role) editable=\(focus.editable)\(repaired ? " (cursor moved to text box)" : "") · pasted=\(pasted) (\(pasteOutcome)) · \(String(format: "%.1f", Date().timeIntervalSince(runStartedAt)))s")
    }

    // MARK: - meetings

    func applicationWillTerminate(_ notification: Notification) {
        callMonitor.stop()
        meetingTimer?.invalidate(); meetingTimer = nil
        meetingAXTimer?.invalidate(); meetingAXTimer = nil
        if let active = meetingRecorder.currentSession, !keepMeetingAudio {
            try? FileManager.default.removeItem(at: active.folder)
        }
    }

    func restoreMeetingHUDIfNeeded() {
        guard !recording, meetingRecorder.isRecording, let session = meetingRecorder.currentSession else { return }
        let elapsed = Int(Date().timeIntervalSince(meetingStartedAt ?? session.startedAt))
        hud.showMeetingRecording(appName: session.appName, elapsedSeconds: elapsed) { [weak self] in self?.stopMeeting() }
    }

    func configureMeetings() {
        MeetingRecorder.pruneMeetingsFolder(keepAudio: keepMeetingAudio)
        hud.onDidHide = { [weak self] in self?.restoreMeetingHUDIfNeeded() }
        callMonitor.onCallOutputStateChanged = { [weak recorder = self.meetingRecorder] active in
            recorder?.setCallOutputActive(active)
        }
        callMonitor.onCallPrompt = { [weak self] call in
            DispatchQueue.main.async {
                guard let self, self.autoDetectCalls, !self.meetingRecorder.isRecording, !self.recording else { return }
                self.hud.showSetup(
                    "\(call.appName) call detected",
                    body: "Record local meeting notes on this Mac? No bots join the call.",
                    button: "Start Notes",
                    action: { [weak self] in self?.startMeeting(mode: .call, call: call) },
                    second: ("Dismiss", { [weak self] in self?.callMonitor.dismiss(call); self?.hud.hide() })
                )
            }
        }
        callMonitor.onCallEnded = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.meetingRecorder.isRecording, self.meetingRecorder.currentSession?.mode == .call else { return }
                self.stopMeeting()
            }
        }
        meetingRecorder.onTapSilenceDetected = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                diag("meeting: system audio tap returned silence while call output active")
                self.hud.showSetup(
                    "Others' audio is muted by macOS",
                    body: "Privacy & Security → Screen & System Audio Recording → allow “Mini Dictate” under System Audio Recording Only.",
                    button: "Open Settings",
                    action: { [weak self] in self?.open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") }
                )
            }
        }
        meetingRecorder.onError = { [weak self] msg in
            DispatchQueue.main.async {
                guard let self else { return }
                diag("meeting audio error: \(msg)")
                if self.meetingRecorder.isRecording { self.hud.showNote("Meeting mic warning — check input", seconds: 3) }
            }
        }
        meetingRecorder.onLevel = { [weak self] l in
            DispatchQueue.main.async {
                guard let self, self.meetingRecorder.isRecording, !self.recording else { return }
                self.hud.updateLevel(l)
            }
        }
        if autoDetectCalls { callMonitor.start() }
    }

    func startMeeting(mode: MeetingMode, call: CallInfo?) {
        guard !meetingRecorder.isRecording, !stoppingMeeting else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            hud.showSetup("Microphone is off", body: "Privacy & Security → Microphone → switch on “Mini Dictate”.",
                          button: "Open Settings", action: { [weak self] in
                              self?.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") })
            return
        }
        let appName = mode == .inPerson ? "In-Person" : (call?.appName ?? "Call")
        let activeOut = mode == .call ? callMonitor.isCallOutputRunning() : false
        do {
            _ = try meetingRecorder.start(mode: mode, appName: appName, bundleID: call?.bundleID,
                                          initialOutputActive: activeOut)
        } catch {
            diag("meeting start failed: \(error.localizedDescription)")
            hud.showNote("Couldn't start meeting recorder", seconds: 3)
            return
        }
        let started = Date()
        meetingStartedAt = started
        activeMeetingCall = call
        meetingHints = []
        status = "Meeting: \(appName)"
        refreshIcon()
        hud.showMeetingRecording(appName: appName, elapsedSeconds: 0) { [weak self] in self?.stopMeeting() }

        meetingTimer?.invalidate()
        meetingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.meetingRecorder.isRecording else { self?.meetingTimer?.invalidate(); return }
            let elapsed = Int(Date().timeIntervalSince(started))
            if !self.recording { self.hud.updateMeetingTimer(elapsedSeconds: elapsed) }
        }

        meetingAXTimer?.invalidate()
        if let call {
            let ownName = NSFullUserName()
            meetingAXTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                guard let self, self.meetingRecorder.isRecording else { self?.meetingAXTimer?.invalidate(); return }
                let pid = call.pid
                let offset = Date().timeIntervalSince(started)
                Task.detached(priority: .utility) { [weak self] in
                    let texts = FocusProbe.sampleCallSpeakerTexts(pid: pid)
                    guard let name = CallDetector.extractSpeakerHint(from: texts, ownName: ownName) else { return }
                    DispatchQueue.main.async {
                        guard let self, self.meetingRecorder.isRecording else { return }
                        if self.meetingHints.last?.name != name || (offset - (self.meetingHints.last?.offsetSeconds ?? -9)) >= 1.5 {
                            self.meetingHints.append(SpeakerHint(offsetSeconds: offset, name: name))
                        }
                    }
                }
            }
        }
        diag("meeting started mode=\(mode.rawValue) app=\(call?.bundleID ?? "in-person")")
    }

    func stopMeeting() {
        guard !stoppingMeeting else { return }
        stoppingMeeting = true
        meetingTimer?.invalidate(); meetingTimer = nil
        meetingAXTimer?.invalidate(); meetingAXTimer = nil
        let hints = meetingHints
        meetingHints = []
        activeMeetingCall = nil
        meetingStartedAt = nil
        hud.showMeetingWorking("Saving meeting audio…")
        status = "Processing meeting…"
        refreshIcon()
        Task { [weak self] in
            guard let self else { return }
            let files = await self.meetingRecorder.stop()
            await MainActor.run {
                self.stoppingMeeting = false
                self.refreshIcon()
                if let files {
                    self.handleFinishedMeeting(files: files, hints: hints)
                } else {
                    self.status = "Ready"
                    self.hud.hide()
                }
            }
        }
    }

    @MainActor
    func handleFinishedMeeting(files: MeetingSessionFiles, hints: [SpeakerHint]) {
        diag("meeting stopped duration=\(Int(files.durationSeconds))s hints=\(hints.count)")
        let vocabSnapshot = vocab
        let replacementsSnapshot = replacements
        let keepAudio = keepMeetingAudio
        let aiEnabled = useAI
        hud.showMeetingWorking("Transcribing meeting…")
        status = "Transcribing meeting…"
        Task { [weak self] in
            let locale = await MeetingTranscriber.resolveMeetingLocale()
            let youTranscribed = (try? await MeetingTranscriber.transcribeFile(files.youURL, trackSpeaker: "You",
                                                                               locale: locale, vocab: vocabSnapshot)) ?? []
            let youRaw = MeetingTranscriber.cleanSegments(youTranscribed, vocabulary: vocabSnapshot, replacements: replacementsSnapshot)
            let othersRaw: [TimedSegment] = if let oURL = files.othersURL {
                MeetingTranscriber.cleanSegments(
                    (try? await MeetingTranscriber.transcribeFile(oURL, trackSpeaker: "",
                                                                  locale: locale, vocab: vocabSnapshot)) ?? [],
                    vocabulary: vocabSnapshot,
                    replacements: replacementsSnapshot
                )
            } else { [] }
            let stillDictating = await MainActor.run { self?.recording ?? false }
            if !stillDictating { await MeetingTranscriber.releaseModels() }

            let profiles = VoiceprintStore().load()
            let remoteAttributed: [TimedSegment]
            let youClean: [TimedSegment]
            var labelVectors: [String: [Float]] = [:]

            if files.mode == .call, let oURL = files.othersURL {
                do {
                    let youSamples = SpeakerClusterer.loadMono16k(files.youURL)
                    let oSamples = SpeakerClusterer.loadMono16k(oURL)
                    youClean = SpeakerClusterer.suppressEchoBleed(youSegments: youRaw, otherSegments: othersRaw,
                                                                    youSamples: youSamples, otherSamples: oSamples)
                    remoteAttributed = SpeakerClusterer.attributeRemoteTurns(segments: othersRaw, samples: oSamples,
                                                                             hints: hints, savedProfiles: profiles)
                    for lbl in Set(remoteAttributed.map(\.speaker)) where !lbl.isEmpty {
                        if let longest = remoteAttributed.filter({ $0.speaker == lbl }).max(by: { ($0.end - $0.start) < ($1.end - $1.start) }) {
                            let vec = SpeakerClusterer.extractVector(samples: oSamples, startSec: longest.start, endSec: longest.end)
                            if !vec.isEmpty { labelVectors[lbl] = vec }
                        }
                    }
                }
            } else {
                let youSamples = SpeakerClusterer.loadMono16k(files.youURL)
                youClean = []
                remoteAttributed = SpeakerClusterer.attributeRemoteTurns(segments: youRaw, samples: youSamples,
                                                                         hints: hints, savedProfiles: profiles)
                for lbl in Set(remoteAttributed.map(\.speaker)) where !lbl.isEmpty {
                    if let longest = remoteAttributed.filter({ $0.speaker == lbl }).max(by: { ($0.end - $0.start) < ($1.end - $1.start) }) {
                        let vec = SpeakerClusterer.extractVector(samples: youSamples, startSec: longest.start, endSec: longest.end)
                        if !vec.isEmpty { labelVectors[lbl] = vec }
                    }
                }
            }

            let merged = SpeakerClusterer.mergeTimeline(you: youClean, remote: remoteAttributed)
            let centroids = labelVectors
            let genericLabels = Array(Set(remoteAttributed.map(\.speaker)))
                .filter { $0.hasPrefix("Speaker ") }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            // Prompt Rename Speakers card cleanly when 2+ unresolved speakers (or single non-empty Speaker 1) exist.
            let renameCandidates: [String] = !genericLabels.isEmpty && !merged.isEmpty ? genericLabels : []

            let finishPipeline: ([String: String], Bool) -> Void = { [weak self] renameMap, saveSamples in
                Task.detached(priority: .userInitiated) {
                    if saveSamples {
                        let vp = VoiceprintStore()
                        // Only real names: an unedited "Speaker 1" field would blend different people into one voiceprint.
                        for (oldLbl, newName) in renameMap
                        where !newName.isEmpty && newName != oldLbl && !newName.hasPrefix("Speaker ") {
                            if let vec = centroids[oldLbl] { vp.upsert(name: newName, vector: vec) }
                        }
                    }
                    let finalSegs = MeetingSummarizer.applySpeakerRenames(merged, mapping: renameMap)
                    let speakerSet = Array(NSOrderedSet(array: finalSegs.map(\.speaker).filter { !$0.isEmpty })) as? [String] ?? []
                    let meta = MeetingNoteMetadata(date: files.startedAt, durationSeconds: files.durationSeconds,
                                                   appName: files.appName, mode: files.mode, speakers: speakerSet)
                    await MainActor.run {
                        self?.hud.showMeetingWorking("Summarizing meeting…")
                        self?.status = "Summarizing meeting…"
                    }
                    let md = await MeetingSummarizer.summarizeToMarkdown(segments: finalSegs, metadata: meta, useAI: aiEnabled)
                    let savedURL = try? MeetingSummarizer.saveMarkdownNote(md, metadata: meta)
                    if !keepAudio {
                        try? FileManager.default.removeItem(at: files.folder)
                    } else {
                        MeetingRecorder.pruneMeetingsFolder(keepAudio: true, maxKeptFolders: 10)
                    }
                    await MainActor.run {
                        guard let self else { return }
                        self.renameWindow = nil
                        self.status = "Ready"
                        if let savedURL {
                            diag("meeting notes saved path=\(savedURL.lastPathComponent) turns=\(finalSegs.count) speakers=\(speakerSet.count)")
                            self.hud.showSetup(
                                "Meeting notes saved",
                                body: "\(savedURL.lastPathComponent)\n\(speakerSet.joined(separator: ", "))",
                                button: "Open Note",
                                action: { [weak self] in NSWorkspace.shared.open(savedURL); self?.hud.hide() },
                                second: ("Folder", { [weak self] in NSWorkspace.shared.open(MeetingSummarizer.archiveDirectory); self?.hud.hide() })
                            )
                        } else {
                            self.hud.showNote("Could not save meeting notes", seconds: 3)
                        }
                    }
                }
            }

            await MainActor.run {
                guard let self else { return }
                if !renameCandidates.isEmpty {
                    let win = RenameSpeakersWindow(speakers: renameCandidates, onComplete: finishPipeline)
                    self.renameWindow = win
                    self.hud.hide()
                    win.show()
                } else {
                    finishPipeline([:], false)
                }
            }
        }
    }
}
