import AppKit
import ApplicationServices

/// Non-sensitive context near the cursor (window title + up to 200 chars before the caret), never persisted or logged.
public struct CursorContext: Equatable, Sendable {
    public let appName: String
    public let windowTitle: String?
    public let beforeCursor: String?

    public init(appName: String, windowTitle: String? = nil, beforeCursor: String? = nil) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.beforeCursor = beforeCursor
    }
}

/// Is there a text cursor (an editable text field) in the app right now? Uses the Accessibility API, read-only.
public enum FocusProbe {
    public struct Info: Sendable, Equatable {
        public let editable: Bool     // a text field / text area / editable web or chat box has focus (confirmed)
        public let secure: Bool       // a password field
        public let role: String
        /// Focus is on something that clearly can't take text (button, image, menu…). Many apps — WhatsApp,
        /// browsers, Electron apps — don't report their text boxes at all ("none" / "AXWebArea"), so an
        /// UNKNOWN focus is NOT treated as "no text box": we paste there (many chat and web text boxes report no role).
        public var knownNonText: Bool { FocusProbe.nonTextRoles.contains(role) }

        public init(editable: Bool, secure: Bool, role: String) {
            self.editable = editable
            self.secure = secure
            self.role = role
        }
    }

    static let nonTextRoles: Set<String> = ["AXButton", "AXImage", "AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem",
        "AXCheckBox", "AXRadioButton", "AXSlider", "AXPopUpButton", "AXDisclosureTriangle", "AXToolbar", "AXTabGroup",
        "AXColorWell", "AXIncrementor", "AXDockItem"]

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private static let axLock = NSLock()
    private static var manualAXPids: Set<pid_t> = []

    /// Enable Electron/Chromium accessibility at most once per process and report whether this call just enabled it.
    private static func prepareAppElementWithStatus(_ pid: pid_t) -> (element: AXUIElement, newlyEnabledManualAX: Bool) {
        let appElement = AXUIElementCreateApplication(pid)
        guard pid > 0 else { return (appElement, false) }
        AXUIElementSetMessagingTimeout(appElement, 0.20)
        let needsEnable = axLock.withLock { manualAXPids.insert(pid).inserted }
        if needsEnable {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return (appElement, needsEnable)
    }

    /// Enable Electron/Chromium accessibility at most once per process instead of poking it on every dictation.
    private static func prepareAppElement(_ pid: pid_t) -> AXUIElement {
        prepareAppElementWithStatus(pid).element
    }

    /// True if an Accessibility element identifies as a password / secure field by role or subrole.
    public static func isSecureRole(_ role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == (kAXSecureTextFieldSubrole as String)
    }

    private static func isEditableElement(_ element: AXUIElement) -> (editable: Bool, secure: Bool, role: String) {
        AXUIElementSetMessagingTimeout(element, 0.20)
        let role = string(element, kAXRoleAttribute) ?? "?"
        let subrole = string(element, kAXSubroleAttribute) ?? ""
        if isSecureRole(role, subrole: subrole) {
            return (false, true, role)   // Never query value or selected text range on password fields
        }
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        var range: CFTypeRef?
        let hasCursor = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success
        let editable = textRoles.contains(role) || (hasCursor && settable.boolValue)
        return (editable, false, role)
    }

    public static func focused(in app: NSRunningApplication?) -> Info {
        let pid = app?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let appElement = prepareAppElement(pid)
        var ref: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &ref)
        if err != .success {
            let sys = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sys, 0.20)
            err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &ref)
        }
        guard err == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return Info(editable: false, secure: false, role: "none")
        }
        let state = isEditableElement(ref as! AXUIElement)
        return Info(editable: state.editable, secure: state.secure, role: state.role)
    }

    /// Snapshot the currently focused editable element before Fn or a focus glitch moves the cursor off it.
    public static func captureEditableElement(in app: NSRunningApplication?) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let pid = app?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard pid > 0 else { return nil }
        let appElement = prepareAppElement(pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let element = ref as! AXUIElement
        let state = isEditableElement(element)
        return state.editable && !state.secure ? element : nil
    }

    /// Restore keyboard focus to a previously captured typing bar if it dropped onto a container/web area.
    public static func restoreFocus(to element: AXUIElement, in app: NSRunningApplication?) -> Bool {
        guard AXIsProcessTrusted(), let app else { return false }
        var elPid: pid_t = 0
        AXUIElementGetPid(element, &elPid)
        guard elPid == app.processIdentifier else { return false }
        AXUIElementSetMessagingTimeout(element, 0.20)
        let state = isEditableElement(element)
        guard state.editable && !state.secure else { return false }
        return AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// A box you can type into: text area/field (not search, not password) whose text can be changed.
    public static func isTextBox(role: String, subrole: String, valueSettable: Bool) -> Bool {
        guard !isSecureRole(role, subrole: subrole) else { return false }
        guard ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) else { return false }
        if subrole == "AXSearchField" { return false }
        return valueSettable
    }

    /// Web browsers. Their page text boxes are often hidden from Accessibility, so the only text box a window search
    /// finds is the browser's own address bar. Keyboard focus is still in the page, so ⌘V must go there untouched.
    static let browserBundlePrefixes = [
        "com.google.chrome", "org.chromium.", "com.brave.browser", "com.microsoft.edgemac", "com.vivaldi.",
        "com.operasoftware.", "company.thebrowser.", "com.apple.safari", "org.mozilla.", "com.kagi.kagimacos",
        "ai.perplexity.comet", "app.zen-browser.", "org.torproject.",
    ]

    public static func isWebBrowser(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        return browserBundlePrefixes.contains { id.hasPrefix($0) }
    }

    /// A text box found by the window search, and whether it sits inside web content (an AXWebArea).
    public struct TextBoxCandidate {
        public let inWebArea: Bool
        public init(inWebArea: Bool) { self.inWebArea = inWebArea }
    }

    /// Which found text box (index) may receive the cursor, or nil to leave focus alone (no guessing).
    /// When the window has web content, only boxes inside it count: a box outside it is app chrome (an address or
    /// search bar), never where the user was typing. Exactly one eligible box, or nothing.
    public static func pickSingleTextBox(_ boxes: [TextBoxCandidate], sawWebArea: Bool) -> Int? {
        let eligible = boxes.indices.filter { !sawWebArea || boxes[$0].inWebArea }
        return eligible.count == 1 ? eligible[0] : nil
    }

    /// When the app's focus is on a container (WhatsApp after clicking a chat), find the one text box in it — or else
    /// in the focused window — and put the cursor there. Returns false if there is none or more than one (no guessing).
    /// Never in web browsers, and never onto a box outside a window's web content (see pickSingleTextBox).
    /// Bounded: at most 600 elements and 0.4 s in total, so a huge or frozen window can't stall dictation.
    public static func focusSingleTextBox(in app: NSRunningApplication?) -> Bool {
        let target = app ?? NSWorkspace.shared.frontmostApplication
        guard !isWebBrowser(bundleID: target?.bundleIdentifier) else { return false }
        let pid = target?.processIdentifier ?? 0
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        var roots: [AXUIElement] = []
        if let f = element(appElement, kAXFocusedUIElementAttribute) { roots.append(f) }
        if let w = element(appElement, kAXFocusedWindowAttribute) { roots.append(w) }
        for root in roots {
            let scan = textBoxes(under: root, limit: 600)
            if let i = pickSingleTextBox(scan.boxes.map { TextBoxCandidate(inWebArea: $0.inWebArea) }, sawWebArea: scan.sawWebArea) {
                return AXUIElementSetAttributeValue(scan.boxes[i].element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
            }
            if !scan.boxes.isEmpty { return false }   // several boxes, or only app chrome: the user must pick one
        }
        return false
    }

    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Reads window titles for a specific app PID (bounded `0.10 s` timeout, used to identify browser meeting tabs).
    public static func windowTitles(pid: pid_t) -> [String] {
        guard AXIsProcessTrusted(), pid > 0 else { return [] }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.10)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { return [] }
        var titles: [String] = []
        for w in wins.prefix(6) {
            AXUIElementSetMessagingTimeout(w, 0.10)
            if let t = string(w, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                titles.append(t)
            }
        }
        return titles
    }

    /// Bounded read-only sample of non-secure visible strings in an active call window (captions / speaker tiles).
    public static func sampleCallSpeakerTexts(pid: pid_t, limit: Int = 80) -> [String] {
        sampleCallSpeakerElements(pid: pid, limit: limit).map(\.text)
    }

    private static func readElementTexts(_ el: AXUIElement) -> (valid: Bool, texts: [String]) {
        AXUIElementSetMessagingTimeout(el, 0.08)
        var roleVal: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleVal)
        guard status == .success else { return (false, []) }
        let role = (roleVal as? String) ?? ""
        let subrole = string(el, kAXSubroleAttribute) ?? ""
        if isSecureRole(role, subrole: subrole) { return (true, []) }
        var texts: [String] = []
        for attr in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = string(el, attr)?.trimmingCharacters(in: .whitespacesAndNewlines),
               s.count >= 2, s.count <= 160 {
                texts.append(s)
            }
        }
        return (true, texts)
    }

    private static func sampleCallSpeakerElements(pid: pid_t, limit: Int = 80) -> [(element: AXUIElement, text: String)] {
        guard AXIsProcessTrusted(), pid > 0, !Paster.isSecureInputActive else { return [] }
        let appEl = prepareAppElement(pid)
        var root: AXUIElement?
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winRef) == .success,
           let wins = winRef as? [AXUIElement] {
            for w in wins.prefix(8) {
                AXUIElementSetMessagingTimeout(w, 0.08)
                if let t = string(w, kAXTitleAttribute), CallDetector.isMeetingWindowTitle(t) {
                    root = w; break
                }
            }
        }
        guard let root = root ?? element(appEl, kAXFocusedWindowAttribute) else { return [] }
        var queue = [root]
        var seen = 0
        var out: [(AXUIElement, String)] = []
        let deadline = Date().addingTimeInterval(0.09)
        while !queue.isEmpty, seen < limit, Date() < deadline {
            let el = queue.removeFirst()
            seen += 1
            let res = readElementTexts(el)
            guard res.valid else { continue }
            for s in res.texts { out.append((el, s)) }
            if res.texts.isEmpty, let role = string(el, kAXRoleAttribute), isSecureRole(role, subrole: string(el, kAXSubroleAttribute) ?? "") {
                continue
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success,
               let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr.prefix(24))
            }
        }
        return out
    }

    /// Caches the caption/speaker AXUIElement across `0.4 s` timer ticks so steady-state polls avoid walking 80 nodes.
    public final class CallSpeakerSampler: @unchecked Sendable {
        private static let maxConsecutiveHits = 15
        private let lock = NSLock()
        private var cachedPID: pid_t = 0
        private var cachedElement: AXUIElement?
        private var missedTicks = 0
        private var hitStreak = 0
        public private(set) var cacheHits = 0
        public private(set) var fullWalks = 0

        public init() {}

        public func reset() {
            lock.withLock {
                cachedPID = 0
                cachedElement = nil
                missedTicks = 0
                hitStreak = 0
            }
        }

        /// Reads the cached caption/speaker element directly when valid; falls back to bounded BFS on cache miss or periodic refresh.
        public func sampleSpeakerHint(pid: pid_t, ownName: String,
                                      directReader: ((AXUIElement) -> (valid: Bool, texts: [String]))? = nil,
                                      treeWalker: ((pid_t) -> [(element: AXUIElement, text: String)])? = nil) -> String? {
            let cached = lock.withLock { () -> AXUIElement? in
                guard cachedPID == pid else {
                    cachedPID = pid; cachedElement = nil; missedTicks = 0; hitStreak = 0
                    return nil
                }
                if hitStreak >= Self.maxConsecutiveHits {
                    cachedElement = nil; hitStreak = 0; missedTicks = 0
                    return nil
                }
                return cachedElement
            }

            if let el = cached {
                let reader = directReader ?? { FocusProbe.readElementTexts($0) }
                var collected: [String] = []
                let res = reader(el)
                if res.valid {
                    collected.append(contentsOf: res.texts)
                    if directReader == nil {
                        var kids: CFTypeRef?
                        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success,
                           let arr = kids as? [AXUIElement] {
                            for k in arr.prefix(8) {
                                collected.append(contentsOf: reader(k).texts)
                            }
                        }
                    }
                    if let hint = CallDetector.extractSpeakerHint(from: collected, ownName: ownName) {
                        lock.withLock { missedTicks = 0; hitStreak += 1; cacheHits += 1 }
                        return hint
                    }
                }
                let shouldInvalidate = lock.withLock { () -> Bool in
                    missedTicks += 1
                    hitStreak = 0
                    if !res.valid || missedTicks >= 2 {
                        cachedElement = nil
                        missedTicks = 0
                        return true
                    }
                    cacheHits += 1
                    return false
                }
                if !shouldInvalidate { return nil }
            }

            let walk = treeWalker ?? { FocusProbe.sampleCallSpeakerElements(pid: $0) }
            let pairs = walk(pid)
            lock.withLock { fullWalks += 1 }
            for pair in pairs {
                if let hint = CallDetector.extractSpeakerHint(from: [pair.text], ownName: ownName) {
                    lock.withLock {
                        cachedPID = pid
                        cachedElement = pair.element
                        missedTicks = 0
                        hitStreak = 0
                    }
                    return hint
                }
            }
            return CallDetector.extractSpeakerHint(from: pairs.map(\.text), ownName: ownName)
        }
    }

    /// Text boxes under `root` (breadth-first), each marked if it sits inside web content, and whether any web content
    /// (AXWebArea) was seen. Stops early once the answer can only be "more than one" (see pickSingleTextBox).
    static func textBoxes(under root: AXUIElement, limit: Int)
        -> (boxes: [(element: AXUIElement, inWebArea: Bool)], sawWebArea: Bool) {
        var queue: [(AXUIElement, Bool)] = [(root, false)], found: [(element: AXUIElement, inWebArea: Bool)] = []
        var seen = 0, sawWebArea = false
        let deadline = Date().addingTimeInterval(0.4)          // never hold up a paste for long
        while !queue.isEmpty, seen < limit, Date() < deadline {
            let (el, insideWeb) = queue.removeFirst(); seen += 1
            AXUIElementSetMessagingTimeout(el, 0.25)          // per element: the default is 6 s per call
            let role = string(el, kAXRoleAttribute) ?? ""
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
            if isTextBox(role: role, subrole: string(el, kAXSubroleAttribute) ?? "", valueSettable: settable.boolValue) {
                found.append((el, insideWeb))
                // Already ambiguous whatever comes next: two boxes in web content, or two with no web content seen.
                if found.filter(\.inWebArea).count > 1 || (!sawWebArea && found.count > 1) { break }
                continue
            }
            let isWeb = role == "AXWebArea"
            if isWeb { sawWebArea = true }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr.map { ($0, insideWeb || isWeb) })
            }
        }
        return (found, sawWebArea)
    }

    /// Extract up to `maxChars` strictly before `locationUtf16` (returns nil when empty or at position 0).
    public static func sliceBeforeCursor(_ value: String, locationUtf16: Int, maxChars: Int = 200) -> String? {
        guard locationUtf16 > 0, !value.isEmpty, maxChars > 0 else { return nil }
        let clamped = min(locationUtf16, value.utf16.count)
        guard let endUtf16 = value.utf16.index(value.utf16.startIndex, offsetBy: clamped, limitedBy: value.utf16.endIndex) else {
            return nil
        }
        var pos = endUtf16
        var idx = String.Index(pos, within: value)
        while idx == nil && pos > value.utf16.startIndex {
            pos = value.utf16.index(before: pos)
            idx = String.Index(pos, within: value)
        }
        guard let endIdx = idx else { return nil }
        let prefix = value[..<endIdx]
        let tail = String(prefix.suffix(maxChars))
        return tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : tail
    }

    /// Build a sanitized `CursorContext` from Accessibility fields, refusing secure inputs and read-only text.
    public static func contextFromAXData(appName: String, windowTitle: String?, role: String, subrole: String,
                                         editable: Bool, value: String?, cursorLocationUtf16: Int?,
                                         secureInputActive: Bool, maxChars: Int = 200) -> CursorContext? {
        guard !secureInputActive, !isSecureRole(role, subrole: subrole) else { return nil }
        let cleanTitle = windowTitle.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap {
            $0.isEmpty ? nil : String($0.prefix(80))
        }
        var before: String?
        if editable, let val = value, !val.isEmpty {
            if let loc = cursorLocationUtf16, loc >= 0 {
                before = sliceBeforeCursor(val, locationUtf16: loc, maxChars: maxChars)
            } else if val.count <= 4000 {
                let tail = String(val.suffix(maxChars))
                before = tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : tail
            }
        }
        return CursorContext(appName: appName, windowTitle: cleanTitle, beforeCursor: before)
    }

    /// Single-pass Accessibility snapshot at key-down: captures the editable typing element and non-sensitive context.
    /// Invoked off the main thread (`Task.detached` in `MiniDictate`); waits 60 ms off the main thread when
    /// `AXManualAccessibility` was just enabled for a PID so Chromium/Electron populates its focused element on press 1.
    public static func capturePressSnapshot(in app: NSRunningApplication?, maxChars: Int = 200) -> (element: AXUIElement?, context: CursorContext?) {
        guard AXIsProcessTrusted(), !Paster.isSecureInputActive else { return (nil, nil) }
        let target = app ?? NSWorkspace.shared.frontmostApplication
        guard let target, target.processIdentifier > 0 else { return (nil, nil) }
        let appName = target.localizedName ?? "App"
        let (appElement, newlyEnabledManualAX) = prepareAppElementWithStatus(target.processIdentifier)
        if newlyEnabledManualAX && !Thread.isMainThread {
            usleep(60_000)
        }

        var capturedEl: AXUIElement?
        var role = "?"
        var subrole = ""
        var editable = false
        var val: String?
        var cursorLoc: Int?

        if let focusedEl = element(appElement, kAXFocusedUIElementAttribute) {
            AXUIElementSetMessagingTimeout(focusedEl, 0.20)
            role = string(focusedEl, kAXRoleAttribute) ?? "?"
            subrole = string(focusedEl, kAXSubroleAttribute) ?? ""
            if isSecureRole(role, subrole: subrole) {
                return (nil, nil)
            }
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(focusedEl, kAXValueAttribute as CFString, &settable)
            var rangeRef: CFTypeRef?
            var cfRange = CFRange(location: 0, length: 0)
            let hasRangeAttr = AXUIElementCopyAttributeValue(focusedEl, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success
            editable = textRoles.contains(role) || (hasRangeAttr && settable.boolValue)
            if editable {
                capturedEl = focusedEl
                if let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID(),
                   AXValueGetValue(rangeRef as! AXValue, .cfRange, &cfRange), cfRange.location >= 0 {
                    cursorLoc = cfRange.location
                }
                val = string(focusedEl, kAXValueAttribute)
            }
        }

        let title = element(appElement, kAXFocusedWindowAttribute).flatMap { string($0, kAXTitleAttribute) }
        let ctx = contextFromAXData(appName: appName, windowTitle: title, role: role, subrole: subrole,
                                    editable: editable, value: val, cursorLocationUtf16: cursorLoc,
                                    secureInputActive: Paster.isSecureInputActive, maxChars: maxChars)
        return (capturedEl, ctx)
    }

    /// Read non-sensitive window title and up to `maxChars` before the cursor to guide capitalization and on-screen names.
    public static func cursorContext(in app: NSRunningApplication?, maxChars: Int = 200) -> CursorContext? {
        capturePressSnapshot(in: app, maxChars: maxChars).context
    }

    /// The text in the focused text box, if the app exposes it (used to confirm a paste really landed).
    public static func focusedValue(in app: NSRunningApplication?) -> String? {
        guard !Paster.isSecureInputActive else { return nil }
        let pid = app?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard pid > 0 else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.20)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let element = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.20)
        let role = string(element, kAXRoleAttribute) ?? ""
        let subrole = string(element, kAXSubroleAttribute) ?? ""
        if isSecureRole(role, subrole: subrole) { return nil }
        return string(element, kAXValueAttribute)
    }

    static func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    /// macOS's own action for the Fn/🌐 key (-1 = macOS default, never changed; 0 = do nothing; 1 = input source;
    /// 2 = emoji; 3 = dictation).
    public static var fnKeySystemAction: Int {
        CFPreferencesAppSynchronize("com.apple.HIToolbox" as CFString)          // read the live value, not a cached one
        return KeyPolicy.fnAction(from: CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString))
    }

    /// Apple's own Dictation is on (its shortcut is often "Press 🌐 twice", which clashes with tap ×3).
    public static var appleDictationEnabled: Bool {
        UserDefaults(suiteName: "com.apple.assistant.support")?.bool(forKey: "Dictation Enabled") ?? false
    }

    public static var fnConflict: Bool { KeyPolicy.fnConflict(fnAction: fnKeySystemAction) }

    /// When Apple Dictation last ran (seconds since 2001), read fresh from macOS's preferences each time.
    public static var appleDictationLastUsed: Double? {
        let domain = "com.apple.speech.recognition.AppleSpeechRecognition.prefs" as CFString
        CFPreferencesAppSynchronize(domain)
        let v = CFPreferencesCopyAppValue("DictationIMLastDictationDate" as CFString, domain)
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }
}
