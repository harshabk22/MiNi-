import Foundation

/// Decisions about the Fn / 🌐 key, kept free of AppKit so they can be tested.
public enum KeyPolicy {
    public static let escapeKey: Int64 = 53

    /// macOS's "Press 🌐 key to" setting. The key is ABSENT until the user changes it, and absent means macOS's own
    /// default action (emoji picker / input source), not "Do Nothing". -1 = default, 0 = Do Nothing, 1–3 = an action.
    public static func fnAction(from value: Any?) -> Int {
        if let n = value as? NSNumber { return n.intValue }
        if let i = value as? Int { return i }
        return -1
    }

    /// macOS still runs its own 🌐 action (emoji, input source, dictation) on every press. Apple Dictation merely being
    /// switched on is NOT a conflict: its shortcut may not use 🌐 at all; that is detected from what actually happens.
    public static func fnConflict(fnAction: Int) -> Bool { fnAction != 0 }

    /// Apple Dictation started during this key press: its "last dictation" time changed between key down and up.
    public static func appleDictationFired(before: Double?, after: Double?) -> Bool {
        guard let after else { return false }
        guard let before else { return true }
        return after > before + 0.001
    }

    public static let rightOptionKey: Int64 = 61

    /// Right ⌥ held, from a flags-changed event (device-specific bit NX_DEVICERALTKEYMASK; left ⌥ is 0x20).
    public static func isRightOptionDown(flags: UInt64) -> Bool { flags & 0x40 != 0 }

    /// macOS sends an Escape by itself the instant 🌐 goes down (sometimes 250–500 ms later if the run loop was busy).
    /// Apps (WhatsApp, browsers, Electron) react to it — closing a chat or dropping the text cursor — so Mini Dictate
    /// swallows that one Escape before recording starts.
    public static func isAutoEscape(code: Int64, sinceFnDown: TimeInterval, keyIsDown: Bool = false, recording: Bool = false) -> Bool {
        guard code == escapeKey, sinceFnDown >= 0 else { return false }
        if sinceFnDown < 0.55 { return true }
        return keyIsDown && !recording && sinceFnDown < 1.0
    }

    /// Global ⌃⌘V shortcut ("Paste Last Dictation") when no extra modifiers (Option/Shift) are held.
    public static func isPasteLastShortcut(code: Int64, flags: UInt64) -> Bool {
        guard code == 9 else { return false }    // kVK_ANSI_V
        let modMask: UInt64 = 0x20000 | 0x40000 | 0x80000 | 0x100000   // Shift | Control | Option | Command
        let wanted: UInt64 = 0x40000 | 0x100000                        // Control + Command
        return (flags & modMask) == wanted
    }

    /// Global ⌃⌥⌘V shortcut ("Paste Last Dictation As Heard": the raw transcript, no cleanup or rewrite).
    public static func isPasteHeardShortcut(code: Int64, flags: UInt64) -> Bool {
        guard code == 9 else { return false }    // kVK_ANSI_V
        let modMask: UInt64 = 0x20000 | 0x40000 | 0x80000 | 0x100000   // Shift | Control | Option | Command
        let wanted: UInt64 = 0x40000 | 0x80000 | 0x100000              // Control + Option + Command
        return (flags & modMask) == wanted
    }

    /// Tag stamped onto synthetic CGEvent paste/typing events so Mini Dictate's own tap never treats them as user keys.
    public static let syntheticEventTag: Int64 = 0x4D44_4943
}
