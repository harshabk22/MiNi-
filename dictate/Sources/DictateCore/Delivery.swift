import Foundation

/// What the pop-up says after a dictation, so no result is ever silent or invisible.
public enum Delivery {
    /// Nothing heard: a very short press usually means speech started after the key came up.
    public static func emptyNote(heldSeconds: Double, key: String) -> String {
        heldSeconds < 1.0 ? "Hold \(key) while you speak" : "Didn't catch that"
    }

    /// ⌘V was sent but the app didn't let us confirm the text arrived: show the text and leave it on the clipboard.
    public static func unconfirmedTitle(app: String) -> String {
        "\(app) didn't confirm the paste — it's on your clipboard: press ⌘V"
    }

    /// Privacy-safe recognizer stop summary containing only word counts and millisecond timings.
    public static func stoppedLog(wordCount: Int, finalizeMs: Int, releaseToTranscriptMs: Int) -> String {
        "stopped: heard \(wordCount) words · finalize \(finalizeMs) ms · release-to-transcript \(releaseToTranscriptMs) ms"
    }
}
