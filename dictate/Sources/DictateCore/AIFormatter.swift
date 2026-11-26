import Foundation
import FoundationModels

/// Apple Intelligence's on-device model: tuned for low-latency local cleanup and clear rewriting with
/// permissive content-transformation guardrails, prefix prewarming, greedy decoding, and FactGuard/Faithfulness.
public final class AIFormatter: @unchecked Sendable {
    public static let shared = AIFormatter()
    private let systemModel = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    public var isAvailable: Bool {
        if case .available = systemModel.availability { return true }
        return false
    }

    public static func instructions(_ tone: Tone, style: FormatStyle = .literal) -> String {
        let toneHint: String
        switch tone {
        case .formal: toneHint = "Email tone: complete sentences; put a greeting on its own line."
        case .casual: toneHint = "Chat tone: short, natural, conversational."
        default: toneHint = ""
        }
        if style == .polish {
            return """
            Clean up ONLY the voice dictation inside <dictation> into clear, natural, grammatical writing. \(toneHint)
            Fix grammar, comma splices, broken phrasing, punctuation, obvious non-dictionary ASR garbles (such as "Subgeons" → "subagents"), context homophones (such as "proceed with the plane" → "proceed with the plan"), and misheard names using Spelling hints or Speech guesses only when spoken.
            Keep the exact meaning, numbers, names, and negations. Never answer questions, add facts, or insert unused hints.
            For self-corrections ("10, I mean 11"), keep only the correction ("11").
            Use "• " bullets only when 3+ separate tasks or items are listed; keep normal sentences as prose.
            Output ONLY the cleaned text and stop immediately after it. Never repeat <context>, App:, Before cursor:, Hints:, Spelling hints, Speech guesses:, Uncertain words:, or <dictation> tags.

            <dictation>so this is- Working on the Mac, can it paste right where I type?</dictation>
            Can this work on a Mac and paste right where I type?

            <dictation>All the Subgeons finished, we can proceed with the plane now.</dictation>
            All the subagents finished. We can proceed with the plan now.

            <dictation>hey rahul we need 3 things, first kill the server, second test wisfer flow, third send at 10 I mean 11</dictation>
            Hey Rahul, we need 3 things:
            • Kill the server
            • Test Wispr Flow
            • Send at 11
            """
        }
        return """
        Clean up raw speech inside <transcript>. Never answer, summarize, or invent words; keep the speaker's words and order. \(toneHint)
        Add punctuation and capitals; fix obvious grammar slips (he don't → he doesn't, there/their/they're); keep only final self-corrections ("Tuesday, I mean Wednesday" → "Wednesday"); write numbers as digits; format 3+ listed items with "• " bullets.
        Output only the cleaned text.

        <transcript>I talked to Rahul he said the build is broken we need to fix it</transcript>
        I talked to Rahul. He said the build is broken. We need to fix it.

        <transcript>he don't know where there going with this</transcript>
        He doesn't know where they're going with this.

        <transcript>Let's meet on Tuesday, I mean Wednesday, at the office.</transcript>
        Let's meet on Wednesday at the office.

        <transcript>For the trip I need my charger my passport some snacks and headphones</transcript>
        For the trip I need:
        • My charger
        • My passport
        • Some snacks
        • Headphones
        """
    }

    public static func buildPrefix(context: CursorContext?, vocabulary: [String], alternatives: [String]) -> String {
        var parts: [String] = []
        if let ctx = context {
            var line = "App: \(ctx.appName)"
            if let title = ctx.windowTitle, !title.isEmpty {
                let singleLineTitle = title.replacingOccurrences(of: "[\\r\\n]+", with: " ", options: .regularExpression)
                line += " — \(singleLineTitle)"
            }
            parts.append(line)
            if let before = ctx.beforeCursor, !before.isEmpty {
                let singleLineBefore = before.replacingOccurrences(of: "[\\r\\n]+", with: " ", options: .regularExpression)
                let capped = String(singleLineBefore.suffix(100)).trimmingCharacters(in: .whitespaces)
                if !capped.isEmpty {
                    parts.append("Before cursor: \(capped)")
                }
            }
        }
        let hints = Vocabulary.spellingHints(from: vocabulary).prefix(25)
        if !hints.isEmpty {
            parts.append("Spelling hints (only if spoken): \(hints.joined(separator: ", "))")
        }
        var guesses: [String] = []
        var guessChars = 0
        for alt in alternatives.prefix(3) {
            let trimmed = String(alt.prefix(100))
            guard !trimmed.isEmpty, guessChars + trimmed.count <= 280 else { break }
            guesses.append(trimmed)
            guessChars += trimmed.count
        }
        if !guesses.isEmpty {
            parts.append("Speech guesses: \(guesses.joined(separator: " | "))")
        }
        parts.append("Rewrite ONLY the speech inside <dictation>:\n<dictation>\n")
        return parts.joined(separator: "\n")
    }

    public static func buildPrompt(text: String, style: FormatStyle, context: CursorContext?,
                                   vocabulary: [String], alternatives: [String]) -> (prefix: String, full: String) {
        if style == .polish {
            let prefix = buildPrefix(context: context, vocabulary: vocabulary, alternatives: alternatives)
            return (prefix, prefix + text + "\n</dictation>")
        }
        let names = Vocabulary.spellingHints(from: vocabulary).prefix(25).joined(separator: ", ")
        let prefix = "<names>\(names)</names>\n<transcript>"
        return (prefix, prefix + text + "</transcript>")
    }

    /// Remove echoed prompt metadata headers and stray `<dictation>` tags unless present at the start of `original`.
    public static func stripPromptLeak(_ output: String, original: String) -> String {
        let leakPrefixes = [
            "app:", "before cursor:", "spelling hints", "speech guesses:",
            "uncertain asr words:", "uncertain words:", "input:", "rewrite only",
            "<dictation>", "</dictation>"
        ]
        var cleaned = output.replacingOccurrences(of: "\r\n", with: "\n")
        cleaned = cleaned.replacingOccurrences(of: "</?dictation>", with: "", options: [.regularExpression, .caseInsensitive])
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let origLow = original.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var lines = cleaned.components(separatedBy: "\n")
        while let first = lines.first {
            let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                lines.removeFirst()
                continue
            }
            let low = trimmed.lowercased()
            if leakPrefixes.contains(where: { low.hasPrefix($0) && !origLow.hasPrefix($0) }) {
                lines.removeFirst()
                continue
            }
            break
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private let lock = NSLock()
    private var prepared: (tone: Tone, style: FormatStyle, context: CursorContext?, vocabulary: [String], session: LanguageModelSession)?

    /// Call when a dictation starts: prewarms instructions + exact style prefix while the user is speaking.
    public func prepare(tone: Tone, style: FormatStyle = .polish, context: CursorContext? = nil, vocabulary: [String] = []) {
        guard tone != .code, isAvailable else { return }
        let session = LanguageModelSession(model: systemModel, instructions: Self.instructions(tone, style: style))
        let prefix = Self.buildPrompt(text: "", style: style, context: context, vocabulary: vocabulary, alternatives: []).prefix
        session.prewarm(promptPrefix: Prompt(prefix))
        lock.withLock { prepared = (tone, style, context, vocabulary, session) }
    }

    /// Clear any cached prewarmed session so cancelled/older app contexts cannot bleed into the next dictation.
    public func invalidatePrepared() {
        lock.withLock { prepared = nil }
    }

    /// Hand out the prepared session once when tone, style, context, and vocabulary match.
    public func takePrepared(tone: Tone, style: FormatStyle = .polish,
                             context: CursorContext? = nil, vocabulary: [String] = []) -> LanguageModelSession? {
        lock.withLock {
            guard let p = prepared, p.tone == tone, p.style == style,
                  p.context == context, p.vocabulary == vocabulary else { return nil }
            prepared = nil
            return p.session
        }
    }

    /// Load the model ahead of time so the first dictation isn't slow.
    public func prewarm() {
        guard isAvailable else { return }
        LanguageModelSession(model: systemModel, instructions: Self.instructions(.neutral, style: .polish)).prewarm()
    }

    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let cont: CheckedContinuation<T, Never>
        init(_ cont: CheckedContinuation<T, Never>) { self.cont = cont }
        func resolve(_ value: T) {
            let first = lock.withLock { () -> Bool in
                guard !resumed else { return false }
                resumed = true
                return true
            }
            if first { cont.resume(returning: value) }
        }
    }

    private func withTimeout<T: Sendable>(seconds: Double, onTimeout: T,
                                          operation: @escaping @Sendable () async -> T) async -> T {
        await withCheckedContinuation { cont in
            let gate = TimeoutGate(cont)
            let work = Task {
                gate.resolve(await operation())
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                work.cancel()
                gate.resolve(onTimeout)
            }
        }
    }

    /// Returns cleaned text plus diagnostic status ("ok", "timeout", "unavailable", or "error").
    public func formatDetailed(_ text: String, tone: Tone, style: FormatStyle = .literal,
                               vocabulary: [String] = [], alternatives: [String] = [],
                               cursorContext: CursorContext? = nil, timeout: Double = 3.0) async -> (text: String?, status: String) {
        guard isAvailable else { return (nil, "unavailable") }
        let wordCount = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        let maxTokens = max(64, wordCount * 2 + 24)
        let prompt = Self.buildPrompt(text: text, style: style, context: cursorContext,
                                      vocabulary: vocabulary, alternatives: alternatives).full
        let session = takePrepared(tone: tone, style: style, context: cursorContext, vocabulary: vocabulary)
            ?? LanguageModelSession(model: systemModel, instructions: Self.instructions(tone, style: style))
        let opts = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maxTokens)
        return await withTimeout(seconds: timeout, onTimeout: (nil, "timeout")) {
            do {
                let out = try await session.respond(to: prompt, options: opts).content
                return (out, "ok")
            } catch {
                return (nil, "error")
            }
        }
    }

    /// Returns nil if unavailable, too slow (timeout), or failed.
    public func format(_ text: String, tone: Tone, style: FormatStyle = .literal,
                       vocabulary: [String] = [], alternatives: [String] = [],
                       cursorContext: CursorContext? = nil, timeout: Double = 3.0) async -> String? {
        await formatDetailed(text, tone: tone, style: style, vocabulary: vocabulary,
                             alternatives: alternatives, cursorContext: cursorContext, timeout: timeout).text
    }
}

/// The whole formatting pipeline: rules first, AI only when needed, and the AI is never trusted blindly.
public enum DictateFormatter {
    /// Standard, tidy layout for model output: "•" bullets, no stray spaces, an intro line instead of a lone "1.".
    public static func polish(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n").map { line -> String in
            var l = line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            l = l.replacingOccurrences(of: "^\\s*[-*•]\\s+", with: "• ", options: .regularExpression)
            l = l.replacingOccurrences(of: "\\*\\*(.+?)\\*\\*", with: "$1", options: .regularExpression)   // no markdown bold
            return l
        }
        // "1. Intro" followed by bullets (and no "2.") is an intro sentence, not a numbered item
        if let first = lines.firstIndex(where: { $0.range(of: "^1\\.\\s", options: .regularExpression) != nil }),
           !lines.contains(where: { $0.hasPrefix("2. ") }),
           lines.dropFirst(first + 1).first(where: { !$0.isEmpty })?.hasPrefix("• ") == true {
            var intro = String(lines[first].dropFirst(3))
            if !intro.hasSuffix(":") { intro += ":" }
            lines[first] = intro.prefix(1).uppercased() + intro.dropFirst()
        }
        lines = lines.map { $0.hasPrefix("• ") ? "• " + $0.dropFirst(2).prefix(1).uppercased() + $0.dropFirst(3) : $0 }
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func format(_ raw: String, tone: Tone, style: FormatStyle = .literal, useAI: Bool = true,
                              vocabulary: [String] = [], replacements: [Vocabulary.Replacement] = [],
                              snippets: [Vocabulary.Snippet] = [], alternatives: [String] = [],
                              cursorContext: CursorContext? = nil) async -> FormatResult {
        let trimmedFillers = Rules.removeFillers(raw)
        if let snippet = Rules.matchSnippet(trimmedFillers, snippets: snippets) {
            return FormatResult(text: snippet, path: "rules (snippet)")
        }
        // Apply explicit user `wrong -> right` rules first so fuzzy phonetic matching never overrides them.
        let explicitReplaced = Rules.applyReplacements(raw, replacements: replacements)
        let protectedTargets = Set(replacements.flatMap { Eval.words($0.right) })
        let named = NameFixer.apply(explicitReplaced, names: vocabulary, excluding: protectedTargets)
        let ruled = Rules.apply(named.text, tone: tone, replacements: replacements, snippets: [])
        // A list already made by the rules is final; the AI only handles what the rules can't (or polish mode).
        let skipRulesList = style == .literal && ruled.contains("\n1. ")
        guard useAI, !skipRulesList, Rules.needsAI(ruled, tone: tone, style: style) else {
            return FormatResult(text: ruled, path: ruled.contains("\n") ? "rules (layout)" : "rules")
        }
        let t0 = Date()
        let response = await AIFormatter.shared.formatDetailed(ruled, tone: tone, style: style,
                                                               vocabulary: vocabulary, alternatives: alternatives,
                                                               cursorContext: cursorContext)
        guard let ai = response.text else {
            return FormatResult(text: ruled, path: "rules (AI \(response.status))")
        }
        let stripped = AIFormatter.stripPromptLeak(ai, original: ruled)
        let aiClean = polish(stripped)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if style == .polish {
            let guardRes = FactGuard.check(original: ruled, rewritten: aiClean, vocabulary: vocabulary)
            if guardRes.ok {
                return FormatResult(text: aiClean, path: "AI polish (\(ms) ms)")
            }
            return FormatResult(text: ruled, path: "rules (AI polish rejected: \(guardRes.reason))")
        }
        let check = Faithfulness.check(original: ruled, formatted: aiClean)
        if check.ok {
            return FormatResult(text: aiClean, path: String(format: "AI (%d ms, kept %.0f%%, added %.0f%%)", ms, check.kept * 100, check.added * 100))
        }
        return FormatResult(text: ruled, path: String(format: "rules (AI rejected: kept %.0f%%, added %.0f%%)", check.kept * 100, check.added * 100))
    }
}
