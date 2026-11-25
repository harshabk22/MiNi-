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
    public struct Info: Sendable {
        public let editable: Bool     // a text field / text area / editable web or chat box has focus (confirmed)
        public let secure: Bool       // a password field
        public let role: String
        /// Focus is on something that clearly can't take text (button, image, menu…). Many apps — WhatsApp,
        /// browsers, Electron apps — don't report their text boxes at all ("none" / "AXWebArea"), so an
        /// UNKNOWN focus is NOT treated as "no text box": we paste there (many chat and web text boxes report no role).
        public var knownNonText: Bool { FocusProbe.nonTextRoles.contains(role) }
    }

    static let nonTextRoles: Set<String> = ["AXButton", "AXImage", "AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem",
        "AXCheckBox", "AXRadioButton", "AXSlider", "AXPopUpButton", "AXDisclosureTriangle", "AXToolbar", "AXTabGroup",
        "AXColorWell", "AXIncrementor", "AXDockItem"]

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private static let axLock = NSLock()
    private static var manualAXPids: Set<pid_t> = []

    /// Enable Electron/Chromium accessibility at most once per process instead of poking it on every dictation.
    private static func prepareAppElement(_ pid: pid_t) -> AXUIElement {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.20)
        let needsEnable = axLock.withLock { manualAXPids.insert(pid).inserted }
        if needsEnable {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return appElement
    }

    private static func isEditableElement(_ element: AXUIElement) -> (editable: Bool, secure: Bool, role: String) {
        AXUIElementSetMessagingTimeout(element, 0.20)
        let role = string(element, kAXRoleAttribute) ?? "?"
        let subrole = string(element, kAXSubroleAttribute) ?? ""
        let secure = subrole == (kAXSecureTextFieldSubrole as String)
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        var range: CFTypeRef?
        let hasCursor = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success
        let editable = !secure && (textRoles.contains(role) || (hasCursor && settable.boolValue))
        return (editable, secure, role)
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
        guard ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) else { return false }
        if subrole == (kAXSecureTextFieldSubrole as String) || subrole == "AXSearchField" { return false }
        return valueSettable
    }

    /// When the app's focus is on a container (WhatsApp after clicking a chat), find the one text box in it — or else
    /// in the focused window — and put the cursor there. Returns false if there is none or more than one (no guessing).
    /// Bounded: at most 600 elements and 0.4 s in total, so a huge or frozen window can't stall dictation.
    public static func focusSingleTextBox(in app: NSRunningApplication?) -> Bool {
        let pid = app?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        var roots: [AXUIElement] = []
        if let f = element(appElement, kAXFocusedUIElementAttribute) { roots.append(f) }
        if let w = element(appElement, kAXFocusedWindowAttribute) { roots.append(w) }
        for root in roots {
            let boxes = textBoxes(under: root, limit: 600)
            if boxes.count == 1 {
                return AXUIElementSetAttributeValue(boxes[0], kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
            }
            if boxes.count > 1 { return false }   // several boxes: the user must pick one
        }
        return false
    }

    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func textBoxes(under root: AXUIElement, limit: Int) -> [AXUIElement] {
        var queue = [root], found: [AXUIElement] = [], seen = 0
        let deadline = Date().addingTimeInterval(0.4)          // never hold up a paste for long
        while !queue.isEmpty, seen < limit, Date() < deadline {
            let el = queue.removeFirst(); seen += 1
            AXUIElementSetMessagingTimeout(el, 0.25)          // per element: the default is 6 s per call
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
            if isTextBox(role: string(el, kAXRoleAttribute) ?? "", subrole: string(el, kAXSubroleAttribute) ?? "",
                         valueSettable: settable.boolValue) {
                found.append(el)
                if found.count > 1 { break }
                continue
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr)
            }
        }
        return found
    }

    /// Extract up to `maxChars` strictly before `locationUtf16` (returns nil when empty or at position 0).
    public static func sliceBeforeCursor(_ value: String, locationUtf16: Int, maxChars: Int = 200) -> String? {
        guard locationUtf16 > 0, !value.isEmpty, maxChars > 0 else { return nil }
        let clamped = min(locationUtf16, value.utf16.count)
        guard let endUtf16 = value.utf16.index(value.utf16.startIndex, offsetBy: clamped, limitedBy: value.utf16.endIndex),
              let endIdx = String.Index(endUtf16, within: value) ?? value.index(value.startIndex, offsetBy: min(clamped, value.count), limitedBy: value.endIndex) else {
            return nil
        }
        let prefix = value[..<endIdx]
        let tail = String(prefix.suffix(maxChars))
        return tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : tail
    }

    /// Read non-sensitive window title and up to `maxChars` before the cursor to guide capitalization and on-screen names.
    public static func cursorContext(in app: NSRunningApplication?, maxChars: Int = 200) -> CursorContext? {
        guard AXIsProcessTrusted(), !Paster.isSecureInputActive else { return nil }
        let target = app ?? NSWorkspace.shared.frontmostApplication
        guard let target else { return nil }
        let appName = target.localizedName ?? "App"
        let appElement = prepareAppElement(target.processIdentifier)
        var title: String?
        if let win = element(appElement, kAXFocusedWindowAttribute),
           let rawTitle = string(win, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            title = String(rawTitle.prefix(80))
        }
        var before: String?
        if let focusedEl = element(appElement, kAXFocusedUIElementAttribute) {
            AXUIElementSetMessagingTimeout(focusedEl, 0.20)
            let state = isEditableElement(focusedEl)
            if !state.secure, let val = string(focusedEl, kAXValueAttribute), !val.isEmpty {
                var rangeRef: CFTypeRef?
                var cfRange = CFRange(location: 0, length: 0)
                if AXUIElementCopyAttributeValue(focusedEl, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
                   let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID(),
                   AXValueGetValue(rangeRef as! AXValue, .cfRange, &cfRange),
                   cfRange.location >= 0 {
                    before = sliceBeforeCursor(val, locationUtf16: cfRange.location, maxChars: maxChars)
                } else if val.count <= 4000 {
                    before = String(val.suffix(maxChars))
                }
            }
        }
        return CursorContext(appName: appName, windowTitle: title, beforeCursor: before)
    }

    /// The text in the focused text box, if the app exposes it (used to confirm a paste really landed).
    public static func focusedValue(in app: NSRunningApplication?) -> String? {
        let pid = app?.processIdentifier ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.20)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let element = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.20)
        if string(element, kAXSubroleAttribute) == (kAXSecureTextFieldSubrole as String) { return nil }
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
