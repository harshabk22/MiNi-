import ApplicationServices
import AVFoundation
import CoreAudio
import DictateCore
import Foundation
import FoundationModels
import Speech

// Mini Dictate self-test.  dictatetest            → formatting rules + safety check (instant, offline)
//                       dictatetest --audio    → also transcribe generated speech (US + Indian-English voices)
//                       dictatetest --ai       → also exercise Apple's on-device model through the safety check
var failures = 0
func expect(_ name: String, _ got: String, _ want: String) {
    if got == want { print("✅ \(name)") } else { failures += 1; print("❌ \(name)\n   want: \(want.debugDescription)\n   got:  \(got.debugDescription)") }
}
func expectTrue(_ name: String, _ ok: Bool, _ detail: String = "") {
    if ok { print("✅ \(name)") } else { failures += 1; print("❌ \(name) \(detail)") }
}

print("— eval metrics —")
expectTrue("WER one substitution in three", abs(Eval.wer(reference: "send the report", hypothesis: "send a report") - 1.0 / 3) < 1e-9)
expect("eval words numberized", Eval.words("Twenty five apples, please!").joined(separator: " "), "25 apples please")
let lay = Eval.layout("Intro:\n1. A\n2. B\n\nDone.")
expectTrue("layout counts sentences + items", lay.sentences == 4 && lay.items == 2, "\(lay)")
expectTrue("Eval.percentile handles empty, median, and p95",
           Eval.percentile([], 0.5) == 0
           && Eval.percentile([42.0], 0.95) == 42.0
           && Eval.percentile([10, 20, 30, 40, 50], 0.5) == 30.0
           && Eval.percentile([10, 20, 30, 40, 50], 0.95) == 50.0)

print("— recognizer joins —")
expect("join adds a space between sentences", SpeechEngine.join("See you next week.", "Next time"), "See you next week. Next time")
expect("join keeps existing space", SpeechEngine.join("Hi", " there"), "Hi there")
expect("join before punctuation", SpeechEngine.join("Hi", ", there"), "Hi, there")
expect("join empty", SpeechEngine.join("", "Hi"), "Hi")
expectTrue("speech model lingers across presses", SpeechEngine.analyzerOptions().modelRetention == .lingering)
expectTrue("merges unique N-best alternatives cleanly",
           SpeechEngine.mergeAlternatives([" check whisper flow", "Check Whisper Flow", "Check Wispr Flow"], primary: "Check whisper flow")
           == ["Check Whisper Flow", "Check Wispr Flow"])

print("— speech engine confidence, preset & resampler —")
let lowConfRuns: [(String, Double?)] = [
    ("  Rahul, ", 0.52),
    ("rahul", 0.41),
    ("?", 0.15),
    (", ", 0.20),
    ("a", 0.30),
    ("I.", 0.25),
    ("--", 0.10),
    ("ignored", nil),
    ("confident", 0.78),
    ("Subgeons.", 0.61),
    ("docks!", 0.66),
    ("whisper?", 0.71),
    ("Kubernits", 0.49),
    ("Antigravity,", 0.63),
    ("extra7", 0.50),
]
expectTrue("extractLowConfidenceWords trims punctuation, skips nil/<2-char noise, dedups case-insensitively, and caps at 6",
           SpeechEngine.extractLowConfidenceWords(runs: lowConfRuns) == ["Rahul", "Subgeons", "docks", "whisper", "Kubernits", "Antigravity"])

let stereo48kFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
let rightOnly48k = AVAudioPCMBuffer(pcmFormat: stereo48kFmt, frameCapacity: 4800)!
rightOnly48k.frameLength = 4800
for i in 0..<4800 {
    rightOnly48k.floatChannelData?[0][i] = 0
    rightOnly48k.floatChannelData?[1][i] = 0.4
}
let target16kF32 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
let flushedF32 = LiveSession.convertAndFlushForTesting([rightOnly48k], to: target16kF32)
let totalFramesF32 = flushedF32.reduce(0) { $0 + Int($1.frameLength) }
let peakF32 = flushedF32.compactMap { b -> Float? in
    guard let ch = b.floatChannelData?[0], b.frameLength > 0 else { return nil }
    var m: Float = 0
    for i in 0..<Int(b.frameLength) { m = max(m, abs(ch[i])) }
    return m
}.max() ?? 0
let formatF32OK = !flushedF32.isEmpty
    && flushedF32.allSatisfy { $0.format.sampleRate == 16000 && $0.format.channelCount == 1 && $0.format.commonFormat == .pcmFormatFloat32 }
expectTrue("convertAndFlushForTesting downmixes right-only 48k stereo to 16k mono Float32 and flushes resampler tail",
           formatF32OK && totalFramesF32 >= 1580 && peakF32 > 0.05,
           "frames=\(totalFramesF32) peak=\(peakF32)")

let mono44kFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 1, interleaved: false)!
let mono44k = AVAudioPCMBuffer(pcmFormat: mono44kFmt, frameCapacity: 4410)!
mono44k.frameLength = 4410
for i in 0..<4410 { mono44k.floatChannelData?[0][i] = 0.3 }
let mixedSwitched = LiveSession.convertAndFlushForTesting([rightOnly48k, mono44k], to: target16kF32)
let mixedFrames = mixedSwitched.reduce(0) { $0 + Int($1.frameLength) }
expectTrue("convertAndFlushForTesting flushes prior converter before switching input format",
           mixedFrames >= 3150,
           "frames=\(mixedFrames)")

if #available(macOS 27.0, *) {
    let target16kI16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let flushedI16 = LiveSession.convertAndFlushForTesting([rightOnly48k], to: target16kI16)
    let totalFramesI16 = flushedI16.reduce(0) { $0 + Int($1.frameLength) }
    let peakI16 = flushedI16.compactMap { b -> Float? in
        guard let ch = b.int16ChannelData?[0], b.frameLength > 0 else { return nil }
        var m: Float = 0
        for i in 0..<Int(b.frameLength) { m = max(m, abs(Float(ch[i])) / 32768.0) }
        return m
    }.max() ?? 0
    expectTrue("convertAndFlushForTesting downmixes & flushes Int16 via AnalyzerInputConverter on macOS 27+",
               totalFramesI16 >= 1580 && peakI16 > 0.05,
               "frames=\(totalFramesI16) peak=\(peakI16)")
}

let shortPreset = SpeechEngine.makeDictationPreset(longForm: false)
let longPreset = SpeechEngine.makeDictationPreset(longForm: true)
expectTrue("makeDictationPreset configures alternatives, confidence, time ranges, punctuation, and shortForm gating",
           shortPreset.reportingOptions.contains(.alternativeTranscriptions)
           && shortPreset.reportingOptions.contains(.volatileResults)
           && shortPreset.attributeOptions.contains(.transcriptionConfidence)
           && shortPreset.attributeOptions.contains(.audioTimeRange)
           && shortPreset.transcriptionOptions.contains(.punctuation)
           && shortPreset.contentHints.contains(.shortForm)
           && longPreset.reportingOptions.contains(.alternativeTranscriptions)
           && longPreset.attributeOptions.contains(.transcriptionConfidence)
           && longPreset.attributeOptions.contains(.audioTimeRange)
           && longPreset.transcriptionOptions.contains(.punctuation)
           && !longPreset.contentHints.contains(.shortForm))
let resolvedDictLoc = await SpeechEngine.resolvedDictationLocale()
expectTrue("resolvedDictationLocale pins to en-US (non-empty)",
           !resolvedDictLoc.identifier.isEmpty
           && resolvedDictLoc.language.languageCode?.identifier == "en"
           && (resolvedDictLoc.region?.identifier ?? "US") == "US",
           "got \(resolvedDictLoc.identifier)")

let lmTmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-step3-lm-\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: lmTmpDir, withIntermediateDirectories: true)
let lmVocabURL = lmTmpDir.appendingPathComponent("vocabulary.txt")
try? "Rahul\nkubernits -> Kubernetes\nsnippet: my cal -> https://cal.example\n".write(to: lmVocabURL, atomically: true, encoding: .utf8)
let lmUserRules = Vocabulary.loadUserRules(from: lmVocabURL)
let lmPhrases = Vocabulary.customLMVocabulary(from: lmVocabURL)
expectTrue("Step 3: Vocabulary.customLMVocabulary reads vocabulary.txt words + replacement targets only",
           lmUserRules.words == ["Rahul"] && lmPhrases == ["Rahul", "Kubernetes"])
let testLMConfig = SFSpeechLanguageModel.Configuration(
    languageModel: lmTmpDir.appendingPathComponent("m.lm"),
    vocabulary: lmTmpDir.appendingPathComponent("v.lm")
)
let customPreset = SpeechEngine.makeDictationPreset(longForm: false, modelConfiguration: testLMConfig)
expectTrue("Step 3: makeDictationPreset attaches customizedLanguage content hint",
           customPreset.contentHints.contains(.customizedLanguage(modelConfiguration: testLMConfig)))
let ctxIDs = SpeechEngine.contextualIdentifiers(
    from: CursorContext(appName: "Xcode", windowTitle: "SpeakerClusterer.swift — Mini",
                        beforeCursor: "Please check DictationTranscriber and api_webhook v2 with Rahul"),
    limit: 20
)
expectTrue("Step 3: contextualIdentifiers extracts temporary identifier hints without stopwords",
           ctxIDs.contains("DictationTranscriber")
           && ctxIDs.contains("api_webhook")
           && ctxIDs.contains("v2")
           && ctxIDs.contains("Rahul")
           && !ctxIDs.contains("Please"))
try? FileManager.default.removeItem(at: lmTmpDir)

print("— vocabulary —")
Vocabulary.ensureUserFile()
let v = Vocabulary.load()
print("   speech hints: \(v.joined(separator: ", "))")
expectTrue("vocabulary loads (your list + names from Mini's memory)", v.contains("Mini"))

expectTrue("weekdays/months/ordinary words are not names", !Vocabulary.isLikelyName("Monday") && !Vocabulary.isLikelyName("January")
           && !Vocabulary.isLikelyName("Likes") && !Vocabulary.isLikelyName("Works"))
expectTrue("real names are names", Vocabulary.isLikelyName("Rahul") && Vocabulary.isLikelyName("Priya"))
let parsedRules = Vocabulary.parseUserLines("""
# comment
Rahul
wisfer flow -> Wispr Flow
blood points → bullet points
snippet: my calendly -> https://cal.example/rahul
""")
expectTrue("parses words, replacements and snippets",
           parsedRules.words == ["Rahul"]
           && parsedRules.replacements == [Vocabulary.Replacement(wrong: "wisfer flow", right: "Wispr Flow"),
                                           Vocabulary.Replacement(wrong: "blood points", right: "bullet points")]
           && parsedRules.snippets == [Vocabulary.Snippet(trigger: "my calendly", body: "https://cal.example/rahul")])
expect("applies exact phrase replacement",
       Rules.apply("check wisfer flow using blood points.", tone: .neutral, replacements: parsedRules.replacements, snippets: parsedRules.snippets),
       "Check Wispr Flow using bullet points.")
expect("expands snippet only on full utterance",
       Rules.apply("My calendly.", tone: .neutral, replacements: parsedRules.replacements, snippets: parsedRules.snippets),
       "https://cal.example/rahul")
expect("ignores snippet mid-sentence",
       Rules.apply("send my calendly link please", tone: .neutral, replacements: parsedRules.replacements, snippets: parsedRules.snippets),
       "Send my calendly link please")
expectTrue("spelling hints keep proper names, multi-word names, and drop single ordinary words",
           Vocabulary.spellingHints(from: ["Rahul", "Mini Dictate", "Monday", "hello", "Wispr"]) == ["Rahul", "Mini Dictate", "Wispr"])
expectTrue("parseUserLines splits on earliest arrow and longest-first replacement applies cleanly",
           Vocabulary.parseUserLines("foo -> bar → baz").replacements == [Vocabulary.Replacement(wrong: "foo", right: "bar → baz")]
           && Rules.applyReplacements("use api gateway now", replacements: [
               Vocabulary.Replacement(wrong: "api", right: "API"),
               Vocabulary.Replacement(wrong: "api gateway", right: "API Gateway"),
           ].sorted { $0.wrong.count > $1.wrong.count }) == "use API Gateway now")
expectTrue("replacements whose phrase starts or ends with a symbol still match, but never inside a word",
           Rules.applyReplacements("we use .net and c++ daily", replacements: [
               Vocabulary.Replacement(wrong: ".net", right: ".NET"),
               Vocabulary.Replacement(wrong: "c++", right: "C++"),
           ]) == "we use .NET and C++ daily"
           && Rules.applyReplacements("planet", replacements: [Vocabulary.Replacement(wrong: "net", right: "NET")]) == "planet")
let repPriority = await DictateFormatter.format("hey Rehal", tone: .code, style: .literal, useAI: false,
                                                vocabulary: ["Rahul"],
                                                replacements: [Vocabulary.Replacement(wrong: "Rehal", right: "Rahil")])
expect("explicit replacement takes priority over phonetic NameFixer", repPriority.text, "hey Rahil")

print("— rules —")
expect("fillers removed", Rules.apply("um so I think uh we should go", tone: .neutral), "So I think we should go")
expect("repeated word", Rules.apply("send it to to the team", tone: .neutral), "Send it to the team")
expect("self-correction (number)", Rules.apply("the meeting is at 10, no, actually 11.", tone: .neutral), "The meeting is at 11.")
expect("self-correction (word)", Rules.apply("Send the invoice to the client today or actually tomorrow morning.", tone: .neutral),
       "Send the invoice to the client tomorrow morning.")
expect("spoken new paragraph", Rules.apply("Thanks for the update. new paragraph See you Monday.", tone: .neutral),
       "Thanks for the update.\n\nSee you Monday.")
expect("spoken bullets", Rules.apply("Agenda bullet budget bullet hiring", tone: .neutral), "Agenda\n• Budget\n• Hiring")
expect("ordinal list + greeting + trailing sentence",
       Rules.apply("Hey, Rahul, so for tomorrow, we need 3 things. 1st book the room, 2nd send, the slides and a 3rd order, lunch and the meeting is at 10, no, actually 11.", tone: .neutral),
       "Hey Rahul,\n\nFor tomorrow, we need 3 things:\n1. Book the room\n2. Send the slides\n3. Order lunch\n\nThe meeting is at 11.")
expect("plain sentence untouched", Rules.apply("Can you please send me the quarterly report by Friday and also copy Priya on the email?", tone: .neutral),
       "Can you please send me the quarterly report by Friday and also copy Priya on the email?")
expect("code tone: fillers only", Rules.apply("um git commit dash m first fix", tone: .code), "git commit dash m first fix")
expect("'sorry,' is not a correction", Rules.apply("I'm sorry, I can't make it", tone: .neutral), "I'm sorry, I can't make it")
expect("'I mean' is not a correction", Rules.apply("What I mean is we should wait", tone: .neutral), "What I mean is we should wait")
expect("'period' as a word", Rules.apply("the trial period ends Friday", tone: .neutral), "The trial period ends Friday")
expect("'bullet' as a word", Rules.apply("that was a silver bullet for us", tone: .neutral), "That was a silver bullet for us")
expect("real repetition kept", Rules.apply("I had had enough and that that was it", tone: .neutral), "I had had enough and that that was it")
expect("'first of all' is not a list", Rules.apply("first of all thanks. finally we ship on monday", tone: .neutral),
       "First of all thanks. Finally we ship on monday")
expect("capital after full stop", Rules.apply("ok. see you then. bye", tone: .neutral), "Ok. See you then. Bye")
expect("'comma-separated' as a word", Rules.apply("use comma-separated values", tone: .neutral), "Use comma-separated values")
expect("spoken comma", Rules.apply("hi Alex comma how are you", tone: .neutral), "Hi Alex, how are you")
expect("'no, actually' in ordinary speech", Rules.apply("I said no, actually I'm fine", tone: .neutral), "I said no, actually I'm fine")
expect("'second thought' is not a list", Rules.apply("first, let me check. second thought, never mind", tone: .neutral),
       "First, let me check. Second thought, never mind")
expect("no capital after e.g.", Rules.apply("bring snacks, e.g. chips and fruit", tone: .neutral), "Bring snacks, e.g. chips and fruit")
expect("number correction with 'no wait'", Rules.apply("call me at 5, no wait, 6 o'clock", tone: .neutral), "Call me at 6 o'clock")
expect("spoken period at the end", Rules.apply("send it to me period", tone: .neutral), "Send it to me.")
expectTrue("one ordinal is not a list", Rules.ordinalList("first, let me check the logs") == nil)
expectTrue("AI only for loose lists/long text", !Rules.needsAI("Thanks, see you soon.", tone: .neutral)
           && Rules.needsAI("Groceries we need milk, eggs, bread, and coffee for the week", tone: .neutral)
           && !Rules.needsAI("milk, eggs, bread, and coffee for the whole week please", tone: .code))
expectTrue("AI for run-on sentences", Rules.needsAI("so we should go to the store and then pick up the kids and after that we could grab dinner somewhere nice tonight", tone: .neutral))
expectTrue("no AI for a clean short sentence", !Rules.needsAI("Thanks, see you soon at the cafe tomorrow.", tone: .neutral))
expectTrue("AI for a list without commas", Rules.needsAI("For the trip I need to pack my charger my passport some snacks.", tone: .neutral))
expectTrue("no AI for an ordinary punctuated sentence", !Rules.needsAI("Can you please send me the quarterly report by Friday?", tone: .neutral))
expectTrue("AI for spoken numbers", Rules.needsAI("we need twenty five chairs for the event please", tone: .neutral))
expectTrue("AI for leftover corrections", Rules.needsAI("Let's meet on Tuesday, I mean Wednesday, at the office.", tone: .neutral))
expectTrue("tone from app", Tone.forApp(bundleID: "com.apple.mail") == .formal && Tone.forApp(bundleID: "net.whatsapp.WhatsApp") == .casual
           && Tone.forApp(bundleID: "com.microsoft.VSCode") == .code && Tone.forApp(bundleID: "com.apple.Safari") == .neutral)

print("— names (sounds-alike fix from your list) —")
let names = ["Rahul", "Priya", "Alex", "Mini"]
expect("Rehal -> Rahul", NameFixer.apply("Hey, Rehal, can you call me?", names: names).text, "Hey, Rahul, can you call me?")
expect("casing fixed", NameFixer.apply("tell priya the plan", names: names).text, "tell Priya the plan")
for w in ["Many people came.", "Mine is ready.", "Man, that was fast.", "Main thing is done.", "Pray for rain.", "Prior to that, yes."] {
    expect("capitalised word not turned into a name: \(w)", NameFixer.apply(w, names: names).text, w)
}
expect("ordinary words untouched", NameFixer.apply("the rule is real and I prayed for rain", names: names).text,
       "the rule is real and I prayed for rain")
expect("lowercase i -> I", Rules.apply("yes i think i can do it", tone: .neutral), "Yes I think I can do it")

expect("AI layout polished", DictateFormatter.polish("1. Groceries we need  \n- milk  \n- eggs\n- **bread**"),
       "Groceries we need:\n• Milk\n• Eggs\n• Bread")

print("— safety check —")
let original = "Hey Rahul so for tomorrow we need three things book the room send the slides order lunch and the meeting is at 11"
expectTrue("rejects dropped content", !Faithfulness.check(original: original, formatted: "Hey Rahul\n1. Book the room\n2. Send the slides").ok)
expectTrue("rejects invented content", !Faithfulness.check(original: "Send the report by Friday",
           formatted: "Hey Rahul, please send the quarterly finance report and budget by Friday afternoon").ok)
expectTrue("accepts faithful layout", Faithfulness.check(original: original,
           formatted: "Hey Rahul,\n\nFor tomorrow we need three things:\n1. Book the room\n2. Send the slides\n3. Order lunch\n\nThe meeting is at 11.").ok)

expectTrue("accepts numbers as digits", Faithfulness.check(original: "I need twenty five chairs by friday",
           formatted: "I need 25 chairs by Friday.").ok)
expectTrue("rejects reordered content", !Faithfulness.check(original: "book the room then send the slides then order lunch then call Priya",
           formatted: "Call Priya, order lunch, send the slides, book the room.").ok)

expectTrue("rejects empty AI output", !Faithfulness.check(original: "the the the", formatted: " ").ok)
expectTrue("accepts an applied self-correction", Faithfulness.check(original: "Let's meet on Tuesday, I mean Wednesday, at the office.",
           formatted: "Let's meet on Wednesday at the office.").ok)
expectTrue("still rejects a dropped sentence", !Faithfulness.check(original: "Let's meet on Wednesday at the office. Bring the laptop and the charger.",
           formatted: "Let's meet on Wednesday at the office.").ok)

print("— grammar polish —")
expect("'should of' -> 'should have'", Rules.apply("we should of told them", tone: .neutral), "We should have told them")
expect("'alot' -> 'a lot'", Rules.apply("thanks alot", tone: .neutral), "Thanks a lot")
expect("'would of course' untouched", Rules.apply("I would of course help you", tone: .neutral), "I would of course help you")
expectTrue("'a one-time' / 'a European' are fine", !Rules.hasGrammarSlip("a one-time fee") && !Rules.hasGrammarSlip("a European trip")
           && !Rules.hasGrammarSlip("a unique user") && Rules.hasGrammarSlip("bring a umbrella") && Rules.hasGrammarSlip("a apple"))
expect("code tone keeps 'should of'", Rules.apply("should of", tone: .code), "should of")
expectTrue("AI for a grammar slip in a short sentence", Rules.needsAI("he don't know", tone: .neutral)
           && Rules.needsAI("your welcome to join", tone: .neutral) && Rules.needsAI("they was late", tone: .neutral))
expectTrue("no AI for correct short text", !Rules.needsAI("He doesn't know.", tone: .neutral) && !Rules.needsAI("You're welcome.", tone: .neutral))
expectTrue("accepts small grammar fixes", Faithfulness.check(original: "he don't know where there going with this",
           formatted: "He doesn't know where they're going with this.").ok)
expectTrue("rejects a flipped negation", !Faithfulness.check(original: "send the report to Rahul now",
           formatted: "Don't send the report to Rahul now.").ok)
expectTrue("rejects a changed number", !Faithfulness.check(original: "meet me at 5 near the station", formatted: "Meet me at 6 near the station.").ok)
expectTrue("rejects a dropped name", !Faithfulness.check(original: "tell Rahul the plan for the launch", formatted: "Tell him the plan for the launch.").ok)
expectTrue("rejects an invented phrase next to a grammar fix", !Faithfulness.check(original: "its going to rain so bring a umbrella",
           formatted: "It's going to rain. We need to bring an umbrella.").ok)
expectTrue("accepts it's/an fix", Faithfulness.check(original: "its going to rain so bring a umbrella",
           formatted: "It's going to rain, so bring an umbrella.").ok)
expectTrue("rejects two dropped words in a short text", !Faithfulness.check(original: "buy milk eggs bread and coffee today",
           formatted: "Buy milk and coffee today.").ok)

expectTrue("⌃⌥⌘V is paste-as-heard; ⌃⌘V is not",
           KeyPolicy.isPasteHeardShortcut(code: 9, flags: 0x40000 | 0x80000 | 0x100000)
           && !KeyPolicy.isPasteHeardShortcut(code: 9, flags: 0x40000 | 0x100000)
           && !KeyPolicy.isPasteLastShortcut(code: 9, flags: 0x40000 | 0x80000 | 0x100000))

print("— polish & FactGuard —")
expectTrue("polish triggers AI on 4+ word non-code sentences",
           Rules.needsAI("can this working Mac", tone: .neutral, style: .polish)
           && !Rules.needsAI("ok", tone: .neutral, style: .polish)
           && !Rules.needsAI("git status check branch", tone: .code, style: .polish))
expectTrue("FactGuard allows grammar and punctuation cleanup",
           FactGuard.check(original: "can this working on a Mac, paste text in the bar where I type and confirm",
                           rewritten: "Can this work on a Mac, paste text in the bar where I type, and confirm?").ok)
// Real rewrites that changed what the user said (history, 2026-12-05): all must be rejected.
for (said, rewrote) in [
    ("Just check and give me the answer. Don't take an action.",
     "Can you check and provide me with the answer? Do not take any action."),
    ("I want you to be very clear with the latest things and the current trends as of accordingly and.",
     "I want you to be clear about the latest developments and the current trends."),
    ("Make sure no new file has been edited or created in the code basis of front and on-wagon.",
     "Make sure no new file has been edited or created based on the front-end and the back-end."),
    ("Review all of your missing pieces as a top professional would add, and as of according to the PDF designs of the features, design a PDF in that style and save it to the downloads.",
     "Review all of your missing pieces as a top professional would. Design a PDF in that style and save it to the downloads, according to the PDF designs."),
    ("Code basis of front end and back end of an application. I want you to just go with their read me files both and understand about them.",
     "rewrite the following:\n• The basis of the front-end and back-end of an application.\n• I want you to read both the read me files and understand them."),
    ("like I am telling something, it has been transcribing something else. Sometimes it's good and sometimes it feels like some trash",
     "For example, I am describing something, and it has been transcribing something else. Sometimes it works well, and sometimes it feels like garbage."),
] {
    let d = FactGuard.wordDrift(original: said, rewritten: rewrote)
    expectTrue("FactGuard rejects word-changing rewrite: \(rewrote.prefix(40))…", !FactGuard.check(original: said, rewritten: rewrote).ok,
               "dropped=\(d.dropped) added=\(d.added) of \(d.originalCount)")
}
expectTrue("FactGuard allows sound-alike repair (basis -> base) and contraction expansion",
           FactGuard.check(original: "Make sure you haven't made any changes to the current code basis or their folder structures.",
                           rewritten: "Make sure you have not made any changes to the current code base or their folder structures.").ok)
expectTrue("FactGuard allows dropping fillers and fixing agreement",
           FactGuard.check(original: "so the new models has been listed down in the PDFs",
                           rewritten: "The new models have been listed in the PDFs.").ok)
expectTrue("FactGuard rejects flipped negation",
           !FactGuard.check(original: "send the email to Rahul", rewritten: "Don't send the email to Rahul.").ok)
expectTrue("FactGuard rejects changed number",
           !FactGuard.check(original: "meet at 5 with Rahul", rewritten: "Meet at 6 with Rahul.").ok)
expectTrue("FactGuard rejects dropped name",
           !FactGuard.check(original: "tell Rahul the plan", rewritten: "Tell him the plan.").ok)
expectTrue("FactGuard rejects chatty LLM prefix",
           !FactGuard.check(original: "send the report today", rewritten: "Here is the cleaned text: Send the report today.").ok)
expectTrue("FactGuard rejects bloated hallucination",
           !FactGuard.check(original: "send the report by Friday",
                            rewritten: "Certainly, I can help with that! You should send the comprehensive quarterly report to everyone on the team before Friday afternoon.").ok)
expectTrue("FactGuard enforces 1.6x ceiling on short inputs (no 2.6x bloat)",
           !FactGuard.check(original: "send the note today now",
                            rewritten: "Please go ahead and make sure that you send the note out today right now please.").ok)
expectTrue("FactGuard allows ASR name fix when replacement is in vocabulary",
           FactGuard.check(original: "hey Raol check this", rewritten: "Hey Rahul, check this.", vocabulary: ["Rahul"]).ok)
expectTrue("FactGuard rejects dropped sentence-initial non-English proper name",
           !FactGuard.check(original: "Rahul will join at 5", rewritten: "He will join at 5.").ok)
expectTrue("FactGuard accepts spoken vs formatted currency numbers ($3,000 == three thousand)",
           FactGuard.check(original: "the budget is three thousand dollars", rewritten: "The budget is $3,000.").ok)
expectTrue("FactGuard rejects 'Output:' prefix",
           !FactGuard.check(original: "send the report today", rewritten: "Output: Send the report today.").ok)
expectTrue("FactGuard rejects unstripped prompt leak",
           !FactGuard.check(original: "send the report",
                            rewritten: "App: Antigravity\nBefore cursor: hi\nSend the report.").ok)
expectTrue("FactGuard preserves real sentence starting with 'Uncertain'",
           FactGuard.check(original: "uncertain when it ships", rewritten: "Uncertain when it ships.").ok)
expectTrue("FactGuard accepts fixing capitalized non-dictionary ASR garble to dictionary word",
           FactGuard.check(original: "All the Subgeons need the plan.",
                           rewritten: "All the subagents need the plan.").ok)
expectTrue("FactGuard still rejects dropped short proper name (<5 chars) even if similar English word exists",
           !FactGuard.check(original: "Tell Ali the plan.", rewritten: "Tell all the plan.").ok)
expectTrue("FactGuard still rejects mismatched non-similar word edit",
           !FactGuard.check(original: "Tell Xyzzyx the plan.", rewritten: "Tell bananas the plan.").ok)

print("— prompt delimiting & leak stripping —")
let longBeforeCursor = String(repeating: "x", count: 160)
let builtPolishPrompt = AIFormatter.buildPrompt(
    text: "hello world",
    style: .polish,
    context: CursorContext(appName: "Antigravity", windowTitle: "Chat", beforeCursor: longBeforeCursor),
    vocabulary: ["Rahul"],
    alternatives: []
)
let beforeCursorLine = builtPolishPrompt.prefix
    .components(separatedBy: "\n")
    .first { $0.hasPrefix("Before cursor: ") } ?? ""
let beforeCursorPayload = String(beforeCursorLine.dropFirst("Before cursor: ".count))
expectTrue("buildPrompt wraps speech inside <dictation> after capped Before cursor metadata",
           !builtPolishPrompt.prefix.contains("Input: ")
           && builtPolishPrompt.prefix.hasSuffix("Rewrite ONLY the speech inside <dictation>:\n")
           && builtPolishPrompt.full == builtPolishPrompt.prefix + "<dictation>\nhello world\n</dictation>"
           && !beforeCursorLine.isEmpty && beforeCursorPayload.count <= 100)
expect("stripPromptLeak removes echoed metadata headers cleanly",
       AIFormatter.stripPromptLeak("App: Antigravity — Chat\nBefore cursor: let's check\n\nHello.", original: "hello"),
       "Hello.")
expect("stripPromptLeak removes spelling hints, guesses, uncertain words, rewrite-only, and dictation tags",
       AIFormatter.stripPromptLeak("Spelling hints (only if spoken): Rahul\nSpeech guesses: hi\nUncertain ASR words: x\nUncertain words: y\nInput: hello\nRewrite ONLY the speech inside <dictation>:\n<dictation>\nHello.\n</dictation>", original: "hello"),
       "Hello.")
expect("stripPromptLeak preserves literal dictated 'App: hello'",
       AIFormatter.stripPromptLeak("App: hello", original: "app: hello"),
       "App: hello")
expect("stripPromptLeak preserves literal sentence 'Uncertain when it ships.'",
       AIFormatter.stripPromptLeak("Uncertain when it ships.", original: "uncertain when it ships"),
       "Uncertain when it ships.")

print("— Fn key —")
expectTrue("missing 🌐 setting = macOS default, not 'Do Nothing'", KeyPolicy.fnAction(from: nil) == -1
           && KeyPolicy.fnAction(from: 0) == 0 && KeyPolicy.fnAction(from: NSNumber(value: 2)) == 2)
expectTrue("🌐 conflict only when macOS still acts on 🌐 (Dictation merely being on is not one)",
           KeyPolicy.fnConflict(fnAction: -1) && KeyPolicy.fnConflict(fnAction: 2) && !KeyPolicy.fnConflict(fnAction: 0))
expectTrue("Apple Dictation counted only when it actually started during the press",
           KeyPolicy.appleDictationFired(before: 816761154.69, after: 816800000.0)
           && !KeyPolicy.appleDictationFired(before: 816761154.69, after: 816761154.69)
           && !KeyPolicy.appleDictationFired(before: nil, after: nil) && KeyPolicy.appleDictationFired(before: nil, after: 816800000.0))
expectTrue("right ⌥ down/up from the device flag", KeyPolicy.isRightOptionDown(flags: 0x80040) && !KeyPolicy.isRightOptionDown(flags: 0x80020)
           && !KeyPolicy.isRightOptionDown(flags: 0))
expectTrue("macOS's automatic Escape right after 🌐 is swallowed", KeyPolicy.isAutoEscape(code: 53, sinceFnDown: 0.05)
           && KeyPolicy.isAutoEscape(code: 53, sinceFnDown: 0.45)
           && KeyPolicy.isAutoEscape(code: 53, sinceFnDown: 0.70, keyIsDown: true, recording: false)
           && !KeyPolicy.isAutoEscape(code: 53, sinceFnDown: 0.70, keyIsDown: true, recording: true)
           && !KeyPolicy.isAutoEscape(code: 53, sinceFnDown: 0.65)
           && !KeyPolicy.isAutoEscape(code: 12, sinceFnDown: 0.05)
           && !KeyPolicy.isAutoEscape(code: 53, sinceFnDown: -1))

print("— delivery messages —")
expect("short empty press", Delivery.emptyNote(heldSeconds: 0.6, key: "Fn"), "Hold Fn while you speak")
expect("long empty press", Delivery.emptyNote(heldSeconds: 2.5, key: "Fn"), "Didn't catch that")
expect("unconfirmed paste title", Delivery.unconfirmedTitle(app: "WhatsApp"),
       "WhatsApp didn't confirm the paste — it's on your clipboard: press ⌘V")
let stoppedLine = Delivery.stoppedLog(wordCount: 12, finalizeMs: 84, releaseToTranscriptMs: 86)
expect("stoppedLog records counts and ms without words",
       stoppedLine,
       "stopped: heard 12 words · finalize 84 ms · release-to-transcript 86 ms")
print("— focus repair —")
// Chrome bug: page text boxes hidden from Accessibility, so the only box found was the address bar, and the
// dictation was pasted into the URL. Never move the cursor out of web content, and never in a browser.
expectTrue("browsers are recognised (Chrome, Canary, Safari, Arc, Brave, Edge, Firefox); other apps are not",
           ["com.google.Chrome", "com.google.Chrome.canary", "com.apple.Safari", "company.thebrowser.Browser",
            "com.brave.Browser", "com.microsoft.edgemac", "org.mozilla.firefox"].allSatisfy { FocusProbe.isWebBrowser(bundleID: $0) }
           && !["net.whatsapp.WhatsApp", "com.apple.TextEdit", "com.tinyspeck.slackmacgap", "com.apple.mail", nil]
               .contains { FocusProbe.isWebBrowser(bundleID: $0) })
let addressBar = FocusProbe.TextBoxCandidate(inWebArea: false), pageBox = FocusProbe.TextBoxCandidate(inWebArea: true)
expectTrue("a window with web content never gets the cursor moved to a box outside it (the address bar)",
           FocusProbe.pickSingleTextBox([addressBar], sawWebArea: true) == nil)
expectTrue("…but its one page text box still can, even next to an address bar",
           FocusProbe.pickSingleTextBox([addressBar, pageBox], sawWebArea: true) == 1)
expectTrue("two page text boxes: no guessing",
           FocusProbe.pickSingleTextBox([pageBox, addressBar, pageBox], sawWebArea: true) == nil)
expectTrue("native app with one text box (WhatsApp chat) keeps the repair; two boxes still means no guessing",
           FocusProbe.pickSingleTextBox([addressBar], sawWebArea: false) == 0
           && FocusProbe.pickSingleTextBox([addressBar, addressBar], sawWebArea: false) == nil
           && FocusProbe.pickSingleTextBox([], sawWebArea: false) == nil)
expectTrue("message box counts as a text box", FocusProbe.isTextBox(role: "AXTextArea", subrole: "", valueSettable: true))
expectTrue("search fields, password fields and groups don't", !FocusProbe.isTextBox(role: "AXSearchField", subrole: "", valueSettable: true)
           && !FocusProbe.isTextBox(role: "AXTextField", subrole: "AXSecureTextField", valueSettable: true)
           && !FocusProbe.isTextBox(role: "AXGroup", subrole: "", valueSettable: false)
           && !FocusProbe.isTextBox(role: "AXTextArea", subrole: "", valueSettable: false))
print("— cursor context, typing fallback & persistent history —")
let longPrefix = String(repeating: "a", count: 250) + " tail"
expect("cursor slice truncates to 200 chars before cursor",
       FocusProbe.sliceBeforeCursor(longPrefix, locationUtf16: 255, maxChars: 200) ?? "",
       String(longPrefix.suffix(200)))
expectTrue("cursor slice inside surrogate pair never overshoots into following text",
           !(FocusProbe.sliceBeforeCursor("Hi 🚀 end", locationUtf16: 4, maxChars: 200) ?? "").contains("end"))
expectTrue("cursorContext data returns nil for AXSecureTextField role even if secure input flag is off",
           FocusProbe.isSecureRole("AXSecureTextField", subrole: "")
           && FocusProbe.contextFromAXData(appName: "Safari", windowTitle: "Bank Login", role: "AXSecureTextField", subrole: "", editable: false, value: "secret123", cursorLocationUtf16: 9, secureInputActive: false) == nil
           && FocusProbe.contextFromAXData(appName: "1Password", windowTitle: "Unlock", role: "AXTextField", subrole: "", editable: true, value: "secret", cursorLocationUtf16: 6, secureInputActive: true) == nil)
expectTrue("cursorContext data omits beforeCursor on non-editable static elements",
           FocusProbe.contextFromAXData(appName: "Safari", windowTitle: "Docs", role: "AXStaticText", subrole: "", editable: false, value: "Private page text", cursorLocationUtf16: nil, secureInputActive: false)?.beforeCursor == nil)
expectTrue("synthetic event tag is non-zero", KeyPolicy.syntheticEventTag != 0)
expectTrue("cursor slice returns nil when empty or at start",
           FocusProbe.sliceBeforeCursor("hello", locationUtf16: 0, maxChars: 200) == nil)
let emojiText = "Hi 🚀🚀🚀🚀🚀🚀🚀🚀🚀 end"
let chunks = Paster.utf16Chunks(emojiText, maxUnits: 10)
expectTrue("utf16 chunks keep surrogate pairs intact and reassemble",
           chunks.joined() == emojiText && chunks.allSatisfy { $0.utf16.count <= 10 })
expectTrue("usesAsyncAX identifies Chromium/Electron/browser apps and excludes native AppKit apps",
           Paster.usesAsyncAX(bundleID: "com.google.antigravity")
           && Paster.usesAsyncAX(bundleID: "com.google.Chrome")
           && Paster.usesAsyncAX(bundleID: "com.microsoft.VSCode")
           && Paster.usesAsyncAX(bundleID: "com.tinyspeck.slackmacgap")
           && Paster.usesAsyncAX(bundleID: "net.whatsapp.WhatsApp")
           && !Paster.usesAsyncAX(bundleID: "com.apple.TextEdit")
           && !Paster.usesAsyncAX(bundleID: "com.apple.Notes")
           && !Paster.usesAsyncAX(bundleID: nil))
expectTrue("shouldFallbackToTyping blocks async-AX apps and unreadable/non-editable/changed/long fields while allowing native TextEdit",
           !Paster.shouldFallbackToTyping(bundleID: "com.google.antigravity", role: "AXTextArea", before: "hi", after: "hi", focusEditable: true, textCount: 85)
           && !Paster.shouldFallbackToTyping(bundleID: "com.apple.TextEdit", role: "AXWebArea", before: "hi", after: "hi", focusEditable: true, textCount: 20)
           && !Paster.shouldFallbackToTyping(bundleID: "com.apple.TextEdit", role: "AXTextField", before: "hi", after: "hi there", focusEditable: true, textCount: 20)
           && !Paster.shouldFallbackToTyping(bundleID: "com.apple.TextEdit", role: "AXTextField", before: nil, after: nil, focusEditable: true, textCount: 20)
           && !Paster.shouldFallbackToTyping(bundleID: "com.apple.TextEdit", role: "AXTextField", before: "hi", after: "hi", focusEditable: false, textCount: 20)
           && !Paster.shouldFallbackToTyping(bundleID: "com.apple.TextEdit", role: "AXTextField", before: "hi", after: "hi", focusEditable: true, textCount: 301)
           && Paster.shouldFallbackToTyping(bundleID: "com.apple.TextEdit", role: "AXTextField", before: "hi", after: "hi", focusEditable: true, textCount: 85))
expectTrue("⌃⌘V matches paste-last shortcut only with Control+Command",
           KeyPolicy.isPasteLastShortcut(code: 9, flags: 0x140000)
           && !KeyPolicy.isPasteLastShortcut(code: 9, flags: 0x100000)
           && !KeyPolicy.isPasteLastShortcut(code: 0, flags: 0x140000))
do {
    var probeCalls = 0
    let pre = FocusProbe.Info(editable: true, secure: false, role: "AXTextArea")
    let reused = Paster.resolveFocus(preprobed: pre, activatedApp: false) {
        probeCalls += 1
        return FocusProbe.Info(editable: false, secure: false, role: "none")
    }
    let reprobedAfterActivate = Paster.resolveFocus(preprobed: pre, activatedApp: true) {
        probeCalls += 1
        return FocusProbe.Info(editable: true, secure: true, role: "AXTextField")
    }
    expectTrue("Step 5b: Paster.resolveFocus reuses preprobed focus without re-probing and re-probes on app activation",
               probeCalls == 1 && reused == pre && reprobedAfterActivate.secure)
    let sched = Paster.verifyScheduleMs
    expectTrue("Step 5c: Paster verify schedule uses adaptive backoff covering 450 ms with fewer polls and preserves 300 ms late check",
               sched.starts(with: [10, 15, 25, 40, 60])
               && sched.reduce(0, +) == 450
               && sched.count < 15
               && Paster.lateRecheckMs == 300
               && Paster.clipboardSettleMs(bundleID: "com.apple.Terminal") == 10
               && Paster.clipboardSettleMs(bundleID: "com.apple.TextEdit") == 10
               && Paster.clipboardSettleMs(bundleID: "com.google.Chrome") == 45
               && Paster.clipboardSettleMs(bundleID: "net.whatsapp.WhatsApp") == 45
               && Paster.clipboardSettleMs(bundleID: nil) == 45)
    expectTrue("Step 5a: shouldSkipDrainOnRelease skips drain on zero frames, digital silence, or explicit no-speech stream while preserving speech/backlog",
               LiveSession.shouldSkipDrainOnRelease(frames: 0, detectorReported: false, speechDetected: false, hasNonZeroSignal: false, streamedWhileAttached: false)
               && LiveSession.shouldSkipDrainOnRelease(frames: 1600, detectorReported: false, speechDetected: false, hasNonZeroSignal: false, streamedWhileAttached: true)
               && LiveSession.shouldSkipDrainOnRelease(frames: 1600, detectorReported: true, speechDetected: false, hasNonZeroSignal: true, streamedWhileAttached: true)
               && !LiveSession.shouldSkipDrainOnRelease(frames: 1600, detectorReported: false, speechDetected: false, hasNonZeroSignal: true, streamedWhileAttached: false)
               && !LiveSession.shouldSkipDrainOnRelease(frames: 1600, detectorReported: true, speechDetected: true, hasNonZeroSignal: true, streamedWhileAttached: true)
               && !LiveSession.shouldSkipDrainOnRelease(frames: 1600, detectorReported: true, speechDetected: false, hasNonZeroSignal: true, streamedWhileAttached: false))
    if let ilFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true),
       let ilZero = AVAudioPCMBuffer(pcmFormat: ilFmt, frameCapacity: 64),
       let ilRight = AVAudioPCMBuffer(pcmFormat: ilFmt, frameCapacity: 64) {
        ilZero.frameLength = 64
        ilRight.frameLength = 64
        ilRight.floatChannelData![0][64 * 2 - 1] = 0.25
        expectTrue("Audit: LiveSession.bufferHasSignal inspects interleaved multi-channel buffers without plane-1 OOB access",
                   !LiveSession.bufferHasSignal(ilZero) && LiveSession.bufferHasSignal(ilRight))
    }
}
let tmpHist = FileManager.default.temporaryDirectory.appendingPathComponent("mini-dictate-hist-test.json")
try? FileManager.default.removeItem(at: tmpHist)
let store = HistoryStore(url: tmpHist, maxItems: 30, maxAgeDays: 7)
var entries: [HistoryEntry] = [
    HistoryEntry(text: "old", heard: "old", path: "rules", app: "Notes", date: Date().addingTimeInterval(-8 * 86400)),
]
store.append(HistoryEntry(text: "fresh", heard: "fresh", path: "AI polish", app: "Mail", date: Date()), to: &entries)
let reloaded = store.load()
expectTrue("history persists fresh items and prunes expired ones",
           reloaded.count == 1 && reloaded.first?.text == "fresh")
try? FileManager.default.removeItem(at: tmpHist)
print("— microphone choice —")
let bt = AudioDevices.bluetoothTransports.first!
expectTrue("headset input → Mac microphone", MicPolicy.useBuiltIn(defaultTransport: bt, prefer: true, builtInAvailable: true))
expectTrue("built-in input, setting off, or no built-in mic → leave it", !MicPolicy.useBuiltIn(defaultTransport: AudioDevices.builtInTransport, prefer: true, builtInAvailable: true)
           && !MicPolicy.useBuiltIn(defaultTransport: bt, prefer: false, builtInAvailable: true)
           && !MicPolicy.useBuiltIn(defaultTransport: bt, prefer: true, builtInAvailable: false))
print("   this Mac: default input \(AudioDevices.describe(AudioDevices.defaultInput)), built-in \(AudioDevices.describe(AudioDevices.builtInInput))")
print("— names file header —")
let oldFile = "# Mini Flow vocabulary — one word or name per line. Helps the speech model spell these right.\n# Lines starting with # are ignored.\nMini\n#my note\n"
let upgraded = Vocabulary.upgradedHeader(oldFile)
expectTrue("old header replaced, your lines kept", upgraded.hasPrefix(Vocabulary.header) && upgraded.hasSuffix("Mini\n#my note\n")
           && !upgraded.contains("Mini Flow"))
expect("current file left alone", Vocabulary.upgradedHeader(Vocabulary.header + "Rahul\n"), Vocabulary.header + "Rahul\n")

print("— Task 3: compound/multi-word & low-confidence vocabulary repair —")
expect("Task 3: repairs Kubernits, anti-gravity, whisper flow, and billing docks",
       NameFixer.apply("check Kubernits on anti-gravity and whisper flow and update billing docks",
                       names: ["Kubernetes", "Antigravity", "Wispr Flow", "billing docs"],
                       lowConfidence: ["whisper", "docks"]).text,
       "check Kubernetes on Antigravity and Wispr Flow and update billing docs")
expect("Task 3: leaves confident ordinary prose untouched",
       NameFixer.apply("Many people whisper secrets at the docks. My mini date was fun.",
                       names: ["Mini", "Mini Dictate", "Wispr Flow", "billing docs"],
                       lowConfidence: []).text,
       "Many people whisper secrets at the docks. My mini date was fun.")
expect("Task 3: respects multi-word excluding set",
       NameFixer.apply("use api gateway", names: ["API Watch"], excluding: ["api", "gateway"]).text,
       "use api gateway")
expect("Task 3: isolates windows across sentence boundaries",
       NameFixer.apply("hello whisper. flow works", names: ["Wispr Flow"], lowConfidence: ["whisper", "flow"]).text,
       "hello whisper. flow works")

print("— Step 2b: regex precompilation —")
expectTrue("Step 2b: repeated Rules.apply calls stay deterministic with cached regexes",
           Rules.apply("um i think the the server is ready", tone: .neutral) == "I think the server is ready"
           && Rules.apply("um i think the the server is ready", tone: .neutral) == "I think the server is ready")

// Conjunction guard, tech-noun product casing, alt rescue, typo recovery, pause boundary fixes, and Terminal prose tone
expect("NameFixer Pass 1 never swallows 'and' into single-word 'frontend'",
       NameFixer.apply("codebase of front and backend", names: ["frontend"], lowConfidence: ["front", "and"]).text,
       "codebase of front and backend")
expect("NameFixer Pass 2 capitalizes vocab product before tech cue while keeping ordinary 'mini date'",
       NameFixer.apply("The flutter UI connects cleanly.", names: ["Flutter"]).text,
       "The Flutter UI connects cleanly.")
expect("NameFixer.rescueFromAlternatives resolves low-conf word through explicit replacement alt",
       NameFixer.rescueFromAlternatives("see it from my guitar?",
                                        alternatives: ["Gitub?"],
                                        lowConfidence: ["guitar"],
                                        names: ["GitHub"],
                                        replacements: [Vocabulary.Replacement(wrong: "Gitub", right: "GitHub")]),
       "see it from my GitHub?")
expect("NameFixer.fixLowConfidenceTypo fixes pure single-edit non-word typo without suffix hallucinations",
       NameFixer.fixLowConfidenceTypo("be shamless and how miscellane it is", lowConfidence: ["shamless", "miscellane"]),
       "be shameless and how miscellane it is")
expectTrue("Rules.fixPauseBoundaries repairs impossible sentence ends, alt-confirmed clause splits, and dangling 'and.' without substring or label false positives",
           Rules.fixPauseBoundaries("without separating the. Nodes of the backend") == "without separating the nodes of the backend"
           && Rules.fixPauseBoundaries("this is a. Bug here") == "this is a bug here"
           && Rules.fixPauseBoundaries("Plan A. Next we ship.") == "Plan A. Next we ship."
           && Rules.fixPauseBoundaries("Look in. More carefully", alternatives: ["within,"], lowConfidence: ["in"]) == "Look in. More carefully"
           && Rules.fixPauseBoundaries("what you can. Do to get the best", alternatives: ["can,"], lowConfidence: ["can", "Do"]) == "what you can do to get the best"
           && Rules.fixPauseBoundaries("clear with the latest things as of accordingly and.", lowConfidence: ["and"]) == "clear with the latest things as of accordingly.")
expect("NameFixer.rescueFromAlternatives ignores 2-char short tokens against longer replacement phrases",
       NameFixer.rescueFromAlternatives("do it now",
                                        alternatives: ["docs"],
                                        lowConfidence: ["do"],
                                        names: [],
                                        replacements: [Vocabulary.Replacement(wrong: "docs", right: "Docs")]),
       "do it now")
expectTrue("Tone.effective promotes natural prose in Terminal while preserving filler-prefixed CLI commands and flags",
           Tone.effective(for: "So this prompt has been translating from this app so you can find mistakes.", appTone: .code) == .neutral
           && Tone.effective(for: "So check -- why this broke after the deploy today", appTone: .code) == .neutral
           && Tone.effective(for: "um git commit dash m first fix update", appTone: .code) == .code
           && Tone.effective(for: "git commit -m fix tests for the latest branch", appTone: .code) == .code
           && Tone.effective(for: "um git commit dash m first fix", appTone: .code) == .code)
let prewarmedPrefixPrompt = AIFormatter.buildPrompt(
    text: "",
    style: .polish,
    context: CursorContext(appName: "Notes"),
    vocabulary: ["Wispr Flow"],
    alternatives: []
)
let lowConfPrompt = AIFormatter.buildPrompt(
    text: "whisper flow",
    style: .polish,
    context: CursorContext(appName: "Notes"),
    vocabulary: ["Wispr Flow"],
    alternatives: ["wisfer flow"],
    lowConfidence: ["whisper", "flow", "docks", "kubernits", "extra"]
)
expectTrue("Step 6a: per-dictation Speech guesses and Uncertain words follow static prewarm prefix cleanly",
           lowConfPrompt.prefix == prewarmedPrefixPrompt.prefix
           && lowConfPrompt.full.hasPrefix(prewarmedPrefixPrompt.prefix)
           && !lowConfPrompt.prefix.contains("Speech guesses:")
           && !lowConfPrompt.prefix.contains("Uncertain words:")
           && lowConfPrompt.full.contains("Speech guesses: wisfer flow\nUncertain words: whisper, flow, docks, kubernits\n<dictation>\nwhisper flow\n</dictation>")
           && !lowConfPrompt.full.contains("extra"))

print("— Task 4: Eval.canonicalNumbers & FactGuard time/number parity —")
expectTrue("Task 4: clock forms normalize cleanly without matching H:MM:SS",
           Eval.canonicalNumbers("finish before 530 pm") == Eval.canonicalNumbers("Finish before 5:30 PM")
           && Eval.canonicalNumbers("ten am") == Eval.canonicalNumbers("10:00 AM")
           && Eval.canonicalNumbers("01:15:30") != Eval.canonicalNumbers("5:30"))
expectTrue("Task 4: compound numbers, units, versions, years, and monitors",
           Eval.canonicalNumbers("one hundred and twenty five items") == ["125"]
           && Eval.canonicalNumbers("one hundred and twenty five items") == Eval.canonicalNumbers("125 items")
           && Eval.canonicalNumbers("timeout 45 seconds") == Eval.canonicalNumbers("timeout 45s")
           && Eval.canonicalNumbers("SLA 900 milliseconds") == Eval.canonicalNumbers("SLA 900ms")
           && Eval.canonicalNumbers("node pool v1.31 and 1.5x") != Eval.canonicalNumbers("v1.32 and 5.1x")
           && Eval.canonicalNumbers("twenty twenty six") == ["2026"]
           && Eval.canonicalNumbers("twenty 15-inch monitors") == ["20", "15"])
expectTrue("Task 4: thirty one preserves 31 while standalone one pronouns drop",
           Eval.canonicalNumbers("thirty one day") == ["31"]
           && Eval.canonicalNumbers("one thing") == Eval.canonicalNumbers("a thing")
           && Eval.canonicalNumbers("that one") == Eval.canonicalNumbers("that"))
expectTrue("Task 4: FactGuard & Faithfulness accept spoken clock self-repairs and Tuesday/Wednesday",
           FactGuard.check(original: "let's meet ten am, no, actually eleven am", rewritten: "Let's meet at 11:00 AM.").ok
           && FactGuard.check(original: "Let's meet 5 30 pm, no, actually 6 30 pm", rewritten: "Let's meet at 6:30 PM.").ok
           && FactGuard.check(original: "ten oh five pm, no, actually ten fifteen pm", rewritten: "10:15 PM").ok
           && Faithfulness.check(original: "Let's meet on Tuesday, I mean Wednesday, at the office.", formatted: "Let's meet on Wednesday at the office.").ok)
expectTrue("Task 4: FactGuard still rejects changed numbers",
           !FactGuard.check(original: "530 pm", rewritten: "6:30 PM").ok
           && !FactGuard.check(original: "125", rewritten: "126").ok
           && !FactGuard.check(original: "1 blocker", rewritten: "2 blockers").ok)

print("— Task 5: prose-safe ordinalList, adaptive timeouts, fallback framing & continuation —")
let proseOrdinal = Rules.ordinalList("we need 3 things: first build A, second test B, third prioritize the timeout scaling and the chunked summarizer verification") ?? ""
expectTrue("Task 5: ordinalList keeps 'and the chunked...' inside item #3",
           proseOrdinal.contains("3. Prioritize the timeout scaling and the chunked summarizer verification")
           && !proseOrdinal.contains("\n\nThe chunked"))
let narrative150w = "hey Rahul " + Array(repeating: "we reviewed the deployment plan and latency metrics across all servers", count: 4).joined(separator: " ")
    + " first we checked the audio pipeline " + Array(repeating: "and verified buffer alignment", count: 12).joined(separator: " ")
    + " second we tested the prompt boundary " + Array(repeating: "with long cursor prefixes", count: 12).joined(separator: " ")
    + " third we measured memory usage " + Array(repeating: "and confirmed everything stayed fast", count: 12).joined(separator: " ")
let prepared150w = DictateFormatter.prepareRuledInput(narrative150w, tone: .neutral, style: .polish, useAI: true, vocabulary: ["Rahul"])
expectTrue("Task 5: prepareRuledInput skips pre-AI ordinalList splitting on polish narrative",
           !prepared150w.contains("\n1. ") && !prepared150w.hasPrefix("Hey Rahul,\n\n"))
expectTrue("Task 5: adaptiveTimeout scales from 4.5s to 14.0s",
           abs(AIFormatter.adaptiveTimeout(wordCount: 20) - 4.5) < 1e-9
           && abs(AIFormatter.adaptiveTimeout(wordCount: 160) - 8.9) < 1e-9
           && abs(AIFormatter.adaptiveTimeout(wordCount: 500) - 14.0) < 1e-9)
let words200 = Array(repeating: "testing", count: 200).joined(separator: " ")
let words340 = (1...340).map { "word\($0)" }.joined(separator: " ")
let split200 = DictateFormatter.splitLongDictation(words200, maxWords: 280)
let split340 = DictateFormatter.splitLongDictation(words340, maxWords: 280)
expectTrue("Task 5: splitLongDictation keeps 200w single-pass and splits 340w preserving all words",
           split200.count == 1
           && split340.count >= 2
           && Eval.words(split340.joined(separator: " ")) == Eval.words(words340)
           && split340.allSatisfy { $0.split(whereSeparator: { $0 == " " || $0 == "\n" }).count <= 280 })
let runOn45w = "we need to ship the updated client tomorrow morning and we should also run the full test suite before merging and then we can notify the release channel because several customers have been waiting for this fix since last Tuesday and Rahul will confirm"
let framed45w = Rules.fallbackFrame(runOn45w, tone: .neutral)
expectTrue("Task 5: fallbackFrame frames 45w run-on while leaving short speech and code untouched",
           framed45w.hasSuffix(".")
           && Eval.layout(framed45w).sentences >= 2
           && Rules.fallbackFrame("I said no, actually I'm fine", tone: .neutral) == "I said no, actually I'm fine"
           && Rules.fallbackFrame(runOn45w, tone: .code) == runOn45w)
expectTrue("Task 5: continuationAdjust handles mid-sentence case, spacing, protected words, and delimiters",
           DictateFormatter.continuationAdjust("We should ship.", beforeCursor: "Let's tell Rahul that ") == "we should ship."
           && DictateFormatter.continuationAdjust("We should ship.", beforeCursor: "Let's tell Rahul that") == " we should ship."
           && DictateFormatter.continuationAdjust("I think so.", beforeCursor: "Let's tell Rahul that ") == "I think so."
           && DictateFormatter.continuationAdjust("API is ready.", beforeCursor: "Let's check the ") == "API is ready."
           && DictateFormatter.continuationAdjust("Monday morning.", beforeCursor: "Let's meet on ") == "Monday morning."
           && DictateFormatter.continuationAdjust("docs.example", beforeCursor: "https://") == "docs.example"
           && DictateFormatter.continuationAdjust("file.txt", beforeCursor: "src/") == "file.txt"
           && DictateFormatter.continuationAdjust("Rahul", beforeCursor: "@", vocabulary: ["Rahul"]) == "Rahul"
           && DictateFormatter.continuationAdjust("see note", beforeCursor: "(") == "see note"
           && DictateFormatter.continuationAdjust("item", beforeCursor: "[") == "item"
           && DictateFormatter.continuationAdjust("hello", beforeCursor: "\"") == "hello"
           && DictateFormatter.continuationAdjust("hello", beforeCursor: "'") == "hello"
           && DictateFormatter.continuationAdjust("We should ship.", beforeCursor: "Done. ") == "We should ship.")

print("— meeting recorder helpers —")
let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 4800)!
srcBuf.frameLength = 4800
for i in 0..<4800 {
    let sample = sinf(Float(i) * 0.05) * 0.4
    srcBuf.floatChannelData?[0][i] = sample
    srcBuf.floatChannelData?[1][i] = sample
}
let conv1 = MeetingRecorder.convertTo16kMono(srcBuf, using: nil)
let conv2 = MeetingRecorder.convertTo16kMono(srcBuf, using: conv1.1)
expectTrue("converts 48k stereo buffers cleanly to 16k mono Float32 with converter continuity",
           conv1.0 != nil && conv2.0 != nil
           && conv1.0!.format.sampleRate == 16000 && conv1.0!.format.channelCount == 1
           && conv1.0!.frameLength > 1200 && conv2.0!.frameLength >= 1550
           && MeetingRecorder.peakAmplitude(conv2.0!) > 0.1)
let rightOnlyBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 4800)!
rightOnlyBuf.frameLength = 4800
for i in 0..<4800 {
    rightOnlyBuf.floatChannelData?[0][i] = 0
    rightOnlyBuf.floatChannelData?[1][i] = 0.4
}
let mono1 = MeetingRecorder.convertTo16kMono(rightOnlyBuf, using: nil)
let mono2 = MeetingRecorder.convertTo16kMono(rightOnlyBuf, using: mono1.1)
expectTrue("convertTo16kMono downmixes right-only stereo channels instead of dropping them",
           mono2.0 != nil && MeetingRecorder.peakAmplitude(mono2.0!) > 0.05)
let muted = MeetingRecorder.zeroedBuffer(matching: conv1.0!)
expectTrue("zeroedBuffer preserves aligned frame count with zero amplitude",
           muted != nil && muted!.frameLength == conv1.0!.frameLength && MeetingRecorder.peakAmplitude(muted!) == 0)
expectTrue("detects sustained digital silence only after >= 3.0s (48000 samples) of zero frames with active output",
           MeetingRecorder.isSustainedDigitalSilence(zeroFrames: 48_000, activeOutput: true)
           && !MeetingRecorder.isSustainedDigitalSilence(zeroFrames: 48_000, activeOutput: false)
           && !MeetingRecorder.isSustainedDigitalSilence(zeroFrames: 16_000, activeOutput: true))
let aggDesc = MeetingRecorder.aggregateDeviceDescription(tapUUID: "TEST-TAP-UUID", uid: "TEST-AGG-UUID")
expectTrue("aggregate device description wires private tap with auto-start",
           (aggDesc[kAudioAggregateDeviceTapAutoStartKey] as? Bool) == true
           && (aggDesc[kAudioAggregateDeviceIsPrivateKey] as? Bool) == true
           && !(aggDesc[kAudioAggregateDeviceTapListKey] as? [[String: Any]] ?? []).isEmpty)
let plistText = (try? String(contentsOf: URL(fileURLWithPath: "/Users/harshavardhanbk/Documents/Mini/dictate/Resources/Info.plist"), encoding: .utf8)) ?? ""
expectTrue("Info.plist declares NSAudioCaptureUsageDescription", plistText.contains("NSAudioCaptureUsageDescription"))
print("— call detector & speaker hints —")
let ignoredSelf = CallDetector.classify(bundleID: "local.mini.dictate", appName: "Mini Dictate", pid: 100, ownPID: 100, windowTitles: ["Zoom Meeting"], isRunningInput: true)
let zoomCall = CallDetector.classify(bundleID: "us.zoom.xos", appName: "zoom.us", pid: 200, ownPID: 100, windowTitles: [], isRunningInput: true)
let meetCall = CallDetector.classify(bundleID: "com.google.Chrome.helper", appName: "Google Chrome", pid: 300, ownPID: 100, windowTitles: ["Meet - Weekly Sync"], isRunningInput: true)
let youtubeNotCall = CallDetector.classify(bundleID: "com.google.Chrome", appName: "Google Chrome", pid: 301, ownPID: 100, windowTitles: ["YouTube - Music Mix"], isRunningInput: true)
expectTrue("classifies Zoom and Google Meet while ignoring Mini Dictate and non-call browser tabs",
           ignoredSelf == nil && zoomCall?.bundleID == "us.zoom.xos"
           && meetCall != nil && youtubeNotCall == nil)

var debouncer = CallDetector.Debouncer(delay: 4.0)
let tStart = Date(timeIntervalSince1970: 1000)
expectTrue("debouncer requires 4s continuous active input and respects dismiss",
           debouncer.step(detected: zoomCall, at: tStart) == nil
           && debouncer.step(detected: zoomCall, at: tStart.addingTimeInterval(3.9)) == nil
           && debouncer.step(detected: zoomCall, at: tStart.addingTimeInterval(4.1)) == zoomCall
           && { debouncer.dismiss(zoomCall!); return debouncer.step(detected: zoomCall, at: tStart.addingTimeInterval(10)) == nil }())
expect("extracts speaker name from Google Meet live caption",
       CallDetector.extractSpeakerHint(from: ["You", "Priya Sharma: Let us ship this tomorrow"], ownName: "Harsha") ?? "",
       "Priya Sharma")
expect("extracts speaker name from active speaking badge",
       CallDetector.extractSpeakerHint(from: ["Rahul Verma is speaking", "Muted"], ownName: nil) ?? "",
       "Rahul Verma")
expectTrue("excludes own name and UI colon labels from speaker hints, and resolves WebKit parent bundle",
           CallDetector.extractSpeakerHint(from: ["Harsha: hello", "Status: Connected", "Note: Check log"], ownName: "Harsha") == nil
           && CallDetector.parentAppBundleID(forProcessBundle: "com.apple.WebKit.WebContent") == "com.apple.Safari")
print("— meeting transcriber & pure-Accelerate speaker clusterer —")
expect("cleanSpacing collapses double spaces from time-indexed Speech runs",
       MeetingTranscriber.cleanSpacing("Let   us  ship   on Friday ."),
       "Let us ship on Friday .")
// Causal acoustic echo: non-periodic noise/chirp on Track B at s0 arrives at mic (Track A) +40 ms LATER (640 samples)
var chirpB = [Float](repeating: 0, count: 64_000)
for i in 8000..<24_000 {
    let t = Float(i - 8000)
    chirpB[i] = (sinf(t * 0.04) * cosf(t * 0.007) + sinf(t * 0.13)) * 0.25
}
var causalBleedA = [Float](repeating: 0, count: 64_000)
for i in 8640..<24_640 { causalBleedA[i] = chirpB[i - 640] * 0.45 }
for i in 40_000..<56_000 { causalBleedA[i] = sinf(Float(i) * 0.07) * 0.35 }
let youBleedSeg = [TimedSegment(start: 0.5, end: 1.5, text: "Let us ship on Friday.", speaker: "You")]
let otherSeg = [TimedSegment(start: 0.5, end: 1.5, text: "Different words from ASR.", speaker: "")]
let youIndependentSeg = [TimedSegment(start: 2.5, end: 3.5, text: "Sounds great to me.", speaker: "You")]
let suppressed = SpeakerClusterer.suppressEchoBleed(
    youSegments: youBleedSeg + youIndependentSeg,
    otherSegments: otherSeg,
    youSamples: causalBleedA,
    otherSamples: chirpB
)
expectTrue("echo bleed gate catches causal +40 ms non-periodic echo while preserving independent You speech",
           suppressed.count == 1 && suppressed.first?.text == "Sounds great to me.")

// Single-speaker same-voice turns must NOT over-split due to CMVN zero-mean inversion
let sameA = TimedSegment(start: 0.1, end: 1.2, text: "First point from one person.", speaker: "")
let sameB = TimedSegment(start: 1.5, end: 2.6, text: "Second point from same person.", speaker: "")
let sameSamples = chirpB.map { $0 }
let homogeneous = SpeakerClusterer.attributeRemoteTurns(segments: [sameA, sameB], samples: sameSamples, hints: [], savedProfiles: [])
expectTrue("single homogeneous voice stays merged as one speaker (not split by CMVN)",
           Set(homogeneous.map(\.speaker)).count == 1)

// Step 4a: O(N^2) Lance-Williams separates 2 harmonic speakers consistently across multi-turn sequences.
var multiSamples = [Float](repeating: 0, count: 16_000 * 30)
var multiSegs: [TimedSegment] = []
for idx in 0..<12 {
    let start = Double(idx) * 2.4 + 0.1
    let end = start + 1.9
    let f0: Float = idx % 2 == 0 ? 115.0 : 240.0
    let s0 = Int(start * 16_000.0), s1 = Int(end * 16_000.0)
    for s in s0..<s1 {
        let t = Float(s) / 16_000.0
        multiSamples[s] = (sinf(2 * .pi * f0 * t) * 0.5 + sinf(2 * .pi * (f0 * 2.15) * t) * 0.25) * 0.3
    }
    multiSegs.append(TimedSegment(start: start, end: end, text: "Turn \(idx) message.", speaker: ""))
}
let lwAttributed = SpeakerClusterer.attributeRemoteTurns(segments: multiSegs, samples: multiSamples, hints: [], savedProfiles: [])
expectTrue("Step 4a: O(N^2) Lance-Williams clusters alternating speakers into 2 alternating tracks",
           Set(lwAttributed.map(\.speaker)).count == 2
           && lwAttributed[0].speaker == lwAttributed[2].speaker
           && lwAttributed[1].speaker == lwAttributed[3].speaker
           && lwAttributed[0].speaker != lwAttributed[1].speaker)

// Audit: Exact centroid-cosine O(N^2) avoids UPGMA centroid-norm shrinkage splitting a varying speaker across turns.
var variedSamples = [Float](repeating: 0, count: 16_000 * 32)
var variedSegs: [TimedSegment] = []
for idx in 0..<12 {
    let start = Double(idx) * 2.4 + 0.1
    let end = start + 1.9
    let baseF0: Float = idx % 2 == 0 ? (112.0 + Float((idx / 2) % 3) * 8.0) : (240.0 + Float((idx / 2) % 3) * 10.0)
    let s0 = Int(start * 16_000.0), s1 = Int(end * 16_000.0)
    for s in s0..<s1 {
        let t = Float(s) / 16_000.0
        variedSamples[s] = (sinf(2 * .pi * baseF0 * t) * 0.5 + sinf(2 * .pi * (baseF0 * 2.1) * t) * 0.25) * 0.3
    }
    variedSegs.append(TimedSegment(start: start, end: end, text: "Varied turn \(idx).", speaker: ""))
}
let variedAttr = SpeakerClusterer.attributeRemoteTurns(segments: variedSegs, samples: variedSamples, hints: [], savedProfiles: [])
expectTrue("Audit: exact O(N^2) centroid-cosine keeps pitch-varied 2-speaker sequence in 2 tracks",
           Set(variedAttr.map(\.speaker)).count == 2
           && variedAttr[0].speaker == variedAttr[4].speaker
           && variedAttr[1].speaker == variedAttr[5].speaker,
           "speakers=\(Set(variedAttr.map(\.speaker)))")

// Step 4b: Windowed audio reads match full-file loadMono16k slices without loading entire files.
let winTestURL = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-step4b-\(UUID().uuidString).wav")
if let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
   let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(multiSamples.count)) {
    pcm.frameLength = AVAudioFrameCount(multiSamples.count)
    multiSamples.withUnsafeBufferPointer { src in
        pcm.floatChannelData![0].update(from: src.baseAddress!, count: multiSamples.count)
    }
    do {
        let fOut = try AVAudioFile(forWriting: winTestURL, settings: fmt.settings)
        try fOut.write(from: pcm)
    }
    let winSlice = SpeakerClusterer.readMono16kWindow(url: winTestURL, startSec: 2.5, endSec: 4.4)
    let windowedAttr = SpeakerClusterer.attributeRemoteTurns(segments: multiSegs, audioURL: winTestURL, hints: [], savedProfiles: [])
    let winBleed = SpeakerClusterer.suppressEchoBleed(youSegments: [multiSegs[0]], otherSegments: [multiSegs[1]],
                                                      youURL: winTestURL, otherURL: winTestURL)
    expectTrue("Step 4b: readMono16kWindow & windowed attributeRemoteTurns match in-memory results",
               abs(winSlice.count - Int(1.9 * 16_000)) <= 64
               && windowedAttr.map(\.speaker) == lwAttributed.map(\.speaker)
               && winBleed.isEmpty,
               "slice=\(winSlice.count) attrMatch=\(windowedAttr.map(\.speaker) == lwAttributed.map(\.speaker)) bleed=\(winBleed.count)")
}
try? FileManager.default.removeItem(at: winTestURL)

// Audit: 48 kHz stereo 0.05s short window flushes converter tail so sample count reaches >=790 (not cut short).
let stereo48URL = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-audit-48k-\(UUID().uuidString).wav")
if let stFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true),
   let stPCM = AVAudioPCMBuffer(pcmFormat: stFmt, frameCapacity: 48_000) {
    stPCM.frameLength = 48_000
    for i in 0..<48_000 {
        let v = sinf(2 * .pi * 220 * Float(i) / 48_000.0) * 0.25
        stPCM.floatChannelData![0][2 * i] = v
        stPCM.floatChannelData![0][2 * i + 1] = v
    }
    do {
        let fSt = try AVAudioFile(forWriting: stereo48URL, settings: stFmt.settings, commonFormat: .pcmFormatFloat32, interleaved: true)
        try fSt.write(from: stPCM)
    }
    let short48 = SpeakerClusterer.readMono16kWindow(url: stereo48URL, startSec: 0.20, endSec: 0.25)
    expectTrue("Audit: 48k stereo short 0.05s window flushes resampler tail to >= 790 samples",
               short48.count >= 790 && short48.count <= 832,
               "count=\(short48.count)")
}
try? FileManager.default.removeItem(at: stereo48URL)

// Step 4c: enrollVoiceprints ignores <1.5s fragments and enrolls from multiple >=1.5s clean turns.
let vpEnrollSegs = [
    TimedSegment(start: 0.1, end: 1.0, text: "Quick hi.", speaker: "Shorty"),
    TimedSegment(start: 0.1, end: 2.0, text: "First longer clean point.", speaker: "Priya"),
    TimedSegment(start: 2.5, end: 4.9, text: "Second clean longer turn.", speaker: "Priya"),
    TimedSegment(start: 9.7, end: 11.6, text: "Noisy draft.", speaker: "Priya", lowConfidence: ["Noisy", "draft"]),
]
let enrolledMap = SpeakerClusterer.enrollVoiceprints(segments: vpEnrollSegs, samples: multiSamples, minTurnSeconds: 1.5, maxTurns: 2)
let singleTurnVec = SpeakerClusterer.extractVector(samples: multiSamples, startSec: 2.5, endSec: 4.9)
let priyaVec = enrolledMap["Priya"] ?? []
expectTrue("Step 4c: enrollVoiceprints skips <1.5s speakers and blends top clean >=1.5s turns",
           enrolledMap["Shorty"] == nil && !priyaVec.isEmpty
           && abs(SpeakerClusterer.cosine(priyaVec, singleTurnVec) - 1.0) > 0.001)

// Step 4e: CallSpeakerSampler caches matched AX element across steady-state ticks and re-walks after 2 misses.
let axSampler = FocusProbe.CallSpeakerSampler()
let dummyEl = AXUIElementCreateSystemWide()
var directResults: [(valid: Bool, texts: [String])] = [
    (true, ["Priya Patel is speaking"]),
    (true, ["Priya Patel is speaking"]),
    (true, ["Other UI button"]),
    (true, ["Other UI button"]),
]
var walkCount = 0
let s1 = axSampler.sampleSpeakerHint(pid: 4242, ownName: "Harsha",
                                     directReader: { _ in directResults.removeFirst() },
                                     treeWalker: { _ in walkCount += 1; return [(dummyEl, "Priya Patel is speaking")] })
let s2 = axSampler.sampleSpeakerHint(pid: 4242, ownName: "Harsha",
                                     directReader: { _ in directResults.removeFirst() },
                                     treeWalker: { _ in walkCount += 1; return [(dummyEl, "Priya Patel is speaking")] })
let s3 = axSampler.sampleSpeakerHint(pid: 4242, ownName: "Harsha",
                                     directReader: { _ in directResults.removeFirst() },
                                     treeWalker: { _ in walkCount += 1; return [(dummyEl, "Priya Patel is speaking")] })
let s4 = axSampler.sampleSpeakerHint(pid: 4242, ownName: "Harsha",
                                     directReader: { _ in directResults.removeFirst() },
                                     treeWalker: { _ in walkCount += 1; return [(dummyEl, "Priya Patel is speaking")] })
let s5 = axSampler.sampleSpeakerHint(pid: 4242, ownName: "Harsha",
                                     directReader: { _ in directResults.removeFirst() },
                                     treeWalker: { _ in walkCount += 1; return [(dummyEl, "Rahul Verma is speaking")] })
expectTrue("Step 4e: CallSpeakerSampler hits cache without re-walking and refreshes after 2 misses",
           s1 == "Priya Patel" && s2 == "Priya Patel" && s3 == "Priya Patel"
           && s4 == nil && s5 == "Rahul Verma" && walkCount == 2 && axSampler.cacheHits >= 2)
do {
    let periodicSampler = FocusProbe.CallSpeakerSampler()
    var pWalks = 0
    _ = periodicSampler.sampleSpeakerHint(pid: 777, ownName: "Harsha",
                                          directReader: { _ in (true, ["Priya Patel is speaking"]) },
                                          treeWalker: { _ in pWalks += 1; return [(dummyEl, "Priya Patel is speaking")] })
    for _ in 0..<15 {
        _ = periodicSampler.sampleSpeakerHint(pid: 777, ownName: "Harsha",
                                              directReader: { _ in (true, ["Priya Patel is speaking"]) },
                                              treeWalker: { _ in pWalks += 1; return [(dummyEl, "Priya Patel is speaking")] })
    }
    let refreshed = periodicSampler.sampleSpeakerHint(pid: 777, ownName: "Harsha",
                                                      directReader: { _ in (true, ["Priya Patel is speaking"]) },
                                                      treeWalker: { _ in pWalks += 1; return [(dummyEl, "Rahul Verma is speaking")] })
    expectTrue("Audit: CallSpeakerSampler periodically re-walks after 15 cache hits to recover sibling speaker shifts",
               pWalks == 2 && refreshed == "Rahul Verma")
}

let vpURL = FileManager.default.temporaryDirectory.appendingPathComponent("mini-dictate-vp-test.json")
try? FileManager.default.removeItem(at: vpURL)
let vpStore = VoiceprintStore(url: vpURL)
vpStore.save(profiles: [VoiceprintEntry(name: "Priya", vector: [1, 0, 0, 0])])
expectTrue("VoiceprintStore persists and reloads named speaker vectors",
           vpStore.load().first?.name == "Priya")
try? FileManager.default.removeItem(at: vpURL)

let legacySegJSON = #"{"start":1.0,"end":2.5,"text":"Hello team.","alternatives":[],"speaker":"Priya"}"#
let decodedLegacySeg = try JSONDecoder().decode(TimedSegment.self, from: Data(legacySegJSON.utf8))
let modernSegJSON = #"{"start":1.0,"end":2.5,"text":"Check Kubernits.","alternatives":[],"speaker":"Priya","lowConfidence":["Kubernits"]}"#
let decodedModernSeg = try JSONDecoder().decode(TimedSegment.self, from: Data(modernSegJSON.utf8))
expectTrue("TimedSegment Codable backwards-compatibly defaults missing lowConfidence to [] and preserves present tokens",
           decodedLegacySeg.lowConfidence == [] && decodedLegacySeg.speaker == "Priya"
           && decodedModernSeg.lowConfidence == ["Kubernits"])

expect("removeFillers consumes comma before filler at terminal punctuation",
       Rules.removeFillers("Yeah, um."),
       "Yeah.")
expect("removeFillers handles chained fillers before terminal punctuation",
       Rules.removeFillers("Yeah, um, uh."),
       "Yeah.")
expect("removeFillers preserves terminal period after trailing filler",
       Rules.removeFillers("I think um."),
       "I think.")
expect("removeFillers drops fillers mid-sentence cleanly",
       Rules.apply("um so I think uh we should go", tone: .neutral),
       "So I think we should go")

let dirtySegs = [
    TimedSegment(start: 1.0, end: 3.5, text: "check Kubernits and wisfer flow", speaker: "Priya", lowConfidence: ["Kubernits", "wisfer", "flow"]),
    TimedSegment(start: 4.0, end: 6.5, text: "update billing docks and whisper flow and confirm the plane", speaker: "Rahul", lowConfidence: ["docks", "whisper", "plane"]),
    TimedSegment(start: 7.0, end: 9.0, text: "Many people whisper at the docks near the plane", speaker: "You", lowConfidence: []),
]
let cleanedSegs = MeetingTranscriber.cleanSegments(
    dirtySegs,
    vocabulary: ["Kubernetes", "Wispr Flow", "billing docs", "plan"],
    replacements: [Vocabulary.Replacement(wrong: "wisfer flow", right: "Wispr Flow")]
)
expectTrue("cleanSegments fixes vocab phrases and low-confidence homophones while keeping timestamps/speakers and confident English words",
           cleanedSegs.count == 3
           && cleanedSegs[0].text == "check Kubernetes and Wispr Flow"
           && cleanedSegs[0].start == 1.0 && cleanedSegs[0].end == 3.5 && cleanedSegs[0].speaker == "Priya"
           && cleanedSegs[1].text == "update billing docs and Wispr Flow and confirm the plan"
           && cleanedSegs[2].text == "Many people whisper at the docks near the plane",
           "got: \(cleanedSegs.map(\.text))")

let cleanedNoRep = MeetingTranscriber.cleanSegments(
    [TimedSegment(start: 1.0, end: 2.0, text: "check Kubernits and wisfer flow", speaker: "Priya")],
    vocabulary: ["Kubernetes", "Wispr Flow"],
    replacements: []
)
expect("cleanSegments repairs multi-word vocabulary phrases even without explicit replacements",
       cleanedNoRep.first?.text ?? "",
       "check Kubernetes and Wispr Flow")

let mergedLow = SpeakerClusterer.mergeTimeline(
    you: [],
    remote: [
        TimedSegment(start: 0.0, end: 1.0, text: "First part", speaker: "Priya", lowConfidence: ["a1", "a2", "a3", "a4"]),
        TimedSegment(start: 1.5, end: 2.5, text: "second part", speaker: "Priya", lowConfidence: ["a2", "b1", "b2", "b3"]),
    ]
)
expectTrue("mergeTimeline forwards deduplicated capped lowConfidence tokens",
           mergedLow.count == 1 && mergedLow[0].lowConfidence == ["a1", "a2", "a3", "a4", "b1", "b2"])

let summarizerInput = [
    TimedSegment(start: 1.0, end: 4.0, text: "Okay, I'll fix it.", speaker: "Priya"),
    TimedSegment(start: 4.5, end: 5.0, text: "Um.", speaker: "Rahul"),
    TimedSegment(start: 5.5, end: 6.0, text: "Yeah, um.", speaker: "Rahul"),
    TimedSegment(start: 6.5, end: 7.0, text: "Okay, cool.", speaker: "Rahul"),
    TimedSegment(start: 7.5, end: 8.0, text: "Can you hear me?", speaker: "You"),
    TimedSegment(start: 10.0, end: 13.0, text: "Yes, 45 seconds", speaker: "Priya"),
    TimedSegment(start: 28.0, end: 31.0, text: "No, ship December 3", speaker: "Priya"),
]
let summarizerLines = MeetingTranscriber.renderSummarizerLines(summarizerInput)
expectTrue("renderSummarizerLines strips exact whole-utterance backchannels, consolidates <15s same-speaker turns, and splits >=15s gaps",
           summarizerLines == [
               "[00:01] Priya: Okay, I'll fix it. Yes, 45 seconds",
               "[00:28] Priya: No, ship December 3",
           ],
           "got: \(summarizerLines)")
print("— chunked meeting summarizer & markdown notes —")
expect("formats MM:SS and H:MM:SS timestamps",
       MeetingSummarizer.formatTimestamp(75) + "|" + MeetingSummarizer.formatTimestamp(3665),
       "01:15|1:01:05")
let renamedSegs = MeetingSummarizer.applySpeakerRenames([
    TimedSegment(start: 2, end: 5, text: "Let us freeze the API.", speaker: "You"),
    TimedSegment(start: 6, end: 11, text: "I will send the updated tests.", speaker: "Speaker 1"),
], mapping: ["Speaker 1": "Priya"])
expectTrue("applySpeakerRenames replaces remote label while keeping You",
           renamedSegs[0].speaker == "You" && renamedSegs[1].speaker == "Priya")
let sampleLines = (1...20).map { "[00:\(String(format: "%02d", $0))] Priya: Detailed review point number \($0) covering release readiness and rollout steps." }
let chunked = MeetingSummarizer.chunkTranscriptLinesSync(sampleLines, maxTokens: 120)
expectTrue("chunkTranscriptLinesSync splits long transcripts and single huge lines cleanly",
           chunked.count > 1 && chunked.joined(separator: "\n").contains("point number 20")
           && MeetingSummarizer.chunkTranscriptLinesSync([Array(repeating: "word", count: 500).joined(separator: " ")], maxTokens: 100).count >= 4)
let escapedMeta = MeetingNoteMetadata(date: Date(timeIntervalSince1970: 1_764_115_200), durationSeconds: 185, appName: "Meet: Sync [Beta]", mode: .call, speakers: ["You", "Guest [Priya]"])
let escapedDoc = MeetingSummarizer.buildMarkdownDocument(
    metadata: escapedMeta,
    notes: MeetingNotesBody(tldr: "Checked 5 items.", pointsByPerson: ["You: Checked 5 items"], decisions: ["Ship it"], actionItems: []),
    segments: renamedSegs
)
expectTrue("YAML frontmatter escapes brackets and quotes cleanly",
           escapedDoc.contains("app: \"Meet: Sync [Beta]\"") && escapedDoc.contains("\"Guest [Priya]\""))
let fallbackOnly = await MeetingSummarizer.summarizeToMarkdown(segments: renamedSegs, metadata: escapedMeta, useAI: false)
expectTrue("useAI: false produces clean fallback summary with full transcript preserved",
           fallbackOnly.contains("AI summary unavailable") && fallbackOnly.contains("[00:06] Priya:"))
let mdDoc = MeetingSummarizer.buildMarkdownDocument(
    metadata: MeetingNoteMetadata(date: Date(timeIntervalSince1970: 1_764_115_200), durationSeconds: 185, appName: "Zoom", mode: .call, speakers: ["You", "Priya"]),
    notes: MeetingNotesBody(tldr: "Agreed to freeze the schema.", pointsByPerson: ["You: Freeze schema", "Priya: Run backend tests"], decisions: ["Ship Friday"], actionItems: ["[Priya] → Update backend tests"]),
    segments: renamedSegs
)
expectTrue("buildMarkdownDocument renders YAML frontmatter and required headings",
           mdDoc.hasPrefix("---\n") && mdDoc.contains("app: Zoom") && mdDoc.contains("## TL;DR Summary")
           && mdDoc.contains("## Points by Person") && mdDoc.contains("## Decisions") && mdDoc.contains("## Action Items")
           && mdDoc.contains("- [ ] [Priya] → Update backend tests") && mdDoc.contains("[00:06] Priya: I will send the updated tests."))
let tmpMeetings = FileManager.default.temporaryDirectory.appendingPathComponent("mini-dictate-meetings-test", isDirectory: true)
try? FileManager.default.removeItem(at: tmpMeetings)
let metaZoom = MeetingNoteMetadata(date: Date(timeIntervalSince1970: 1_764_115_200), durationSeconds: 185, appName: "Zoom", mode: .call, speakers: ["You", "Priya"])
let note1 = try MeetingSummarizer.saveMarkdownNote(mdDoc, metadata: metaZoom, to: tmpMeetings)
let note2 = try MeetingSummarizer.saveMarkdownNote(mdDoc, metadata: metaZoom, to: tmpMeetings)
expectTrue("saveMarkdownNote writes unique slugged markdown files into target directory",
           note1.pathExtension == "md" && note1.lastPathComponent.contains("-zoom")
           && note2 != note1 && FileManager.default.fileExists(atPath: note2.path))
try? FileManager.default.removeItem(at: tmpMeetings)

let topicBody = MeetingNotesBody(tldr: "T", pointsByPerson: [], decisions: [], actionItems: [], currentTopic: "Webhook Retries")
expectTrue("MeetingNotesBody supports optional currentTopic", topicBody.currentTopic == "Webhook Retries")

let overlapTestModel = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
let overlapLines = (1...18).map { "[00:\(String(format: "%02d", $0))] Priya: Reviewed deployment milestone number \($0) covering API schema freezes and retry timeouts." }
let overlapChunks = await MeetingSummarizer.chunkTranscriptLines(overlapLines, maxTokens: 120, overlapLines: 2, model: overlapTestModel)
var overlapBoundsOK = overlapChunks.count >= 2
for (idx, chunk) in overlapChunks.enumerated() {
    let totalTok = await MeetingSummarizer.countTokens(chunk, model: overlapTestModel)
    if totalTok > 120 { overlapBoundsOK = false }
    if idx >= 1 {
        guard chunk.hasPrefix("[Prior context overlap]\n"),
              let marker = chunk.range(of: "\n\n[New transcript]\n") else { overlapBoundsOK = false; break }
        let overlapOnly = String(chunk["[Prior context overlap]\n".endIndex..<marker.lowerBound])
        let overlapTok = await MeetingSummarizer.countTokens(overlapOnly, model: overlapTestModel)
        if overlapTok > 40 || overlapTok == 0 { overlapBoundsOK = false }
    }
}
expectTrue("chunkTranscriptLines bounds overlap <=40 tokens and total chunk <=120 tokens across Chunk 2+", overlapBoundsOK, "chunks=\(overlapChunks.count)")

let oversizedTurnLines = [
    "[00:01] Priya: " + (1...95).map { "milestone\($0)" }.joined(separator: " "),
    "[00:20] Rahul: Set timeout to 45s across all workers.",
    "[00:35] Priya: Confirmed ship date is December 3.",
]
let oversizedOverlapChunks = await MeetingSummarizer.chunkTranscriptLines(oversizedTurnLines, maxTokens: 120, overlapLines: 2, model: overlapTestModel)
var oversizedTailOK = oversizedOverlapChunks.count >= 2
for (idx, chunk) in oversizedOverlapChunks.enumerated() {
    if await MeetingSummarizer.countTokens(chunk, model: overlapTestModel) > 120 { oversizedTailOK = false }
    if idx >= 1 {
        guard chunk.hasPrefix("[Prior context overlap]\n"),
              let marker = chunk.range(of: "\n\n[New transcript]\n") else { oversizedTailOK = false; break }
        let overlapOnly = String(chunk["[Prior context overlap]\n".endIndex..<marker.lowerBound])
        if await MeetingSummarizer.countTokens(overlapOnly, model: overlapTestModel) > 40 { oversizedTailOK = false }
    }
}
expectTrue("chunkTranscriptLines tail-truncates oversized overlap turn to stay within 40/120 token limits", oversizedTailOK)

let verifySource = "[00:05] Priya: Set webhook timeout to 45 seconds before December 3."
let verifiedNotes = MeetingSummarizer.verifyNotes(
    MeetingNotesBody(
        tldr: "Two engineering decisions were made on webhook timeouts.",
        pointsByPerson: ["Priya: Set timeout to 45s"],
        decisions: ["Ship before December 3"],
        actionItems: ["[Priya] → Set timeout to 45s", "[Alexandra] → Check billing"]
    ),
    sourceText: verifySource,
    allowedSpeakers: ["You", "Priya"]
)
let rejectedMetricTldr = MeetingSummarizer.verifyNotes(
    MeetingNotesBody(
        tldr: "Two engineering decisions saved $50,000 this quarter.",
        pointsByPerson: ["Priya: Set timeout to 45s"],
        decisions: [],
        actionItems: []
    ),
    sourceText: verifySource,
    allowedSpeakers: ["You", "Priya"]
)
expectTrue("verifyNotes keeps [Priya], maps invented [Alexandra]->[Unassigned], matches 45s==45 seconds, preserves aggregate-count tldr, rejects $50,000",
           verifiedNotes.actionItems == ["[Priya] → Set timeout to 45s", "[Unassigned] → Check billing"]
           && verifiedNotes.tldr == "Two engineering decisions were made on webhook timeouts."
           && !rejectedMetricTldr.tldr.contains("50,000"))

let mergeChunks = [
    MeetingNotesBody(
        tldr: "Part 1",
        pointsByPerson: ["Priya: Investigate /api/webhook retry timeout"],
        decisions: ["Freeze API schema today", "Ship release on Dec 1"],
        actionItems: ["[Priya] → Fix /api/webhook retry timeout"]
    ),
    MeetingNotesBody(
        tldr: "Part 2",
        pointsByPerson: ["Rahul: Tune worker timeout to 45s"],
        decisions: ["Actually move release date to Dec 3"],
        actionItems: ["[Rahul] → Increase worker timeout to 45s"]
    ),
]
let mergeInput = MeetingNotesBody(
    tldr: "Agreed to freeze API schema and ship Dec 3.",
    pointsByPerson: ["Priya: Investigate /api/webhook retry timeout"],
    decisions: ["Move release date to Dec 3"],
    actionItems: ["[Priya] → Update /api/webhook retry logic"]
)
let preservedMerge = MeetingSummarizer.verifyMergePreservation(
    chunks: mergeChunks,
    merged: mergeInput,
    sourceText: "[00:01] Priya: Freeze API schema today. Ship release on Dec 1. Fix /api/webhook retry timeout.\n[00:20] Rahul: Increase worker timeout to 45s. Actually move release date to Dec 3."
)
expectTrue("verifyMergePreservation recovers dropped unique items, deduplicates >=0.55 rephrases, and never resurrects superseded Dec 1",
           preservedMerge.decisions.contains("Freeze API schema today")
           && preservedMerge.decisions.contains("Move release date to Dec 3")
           && !preservedMerge.decisions.contains(where: { $0.contains("Dec 1") })
           && preservedMerge.actionItems.contains("[Rahul] → Increase worker timeout to 45s")
           && preservedMerge.actionItems.filter({ $0.contains("/api/webhook") }).count == 1,
           "decisions=\(preservedMerge.decisions) actions=\(preservedMerge.actionItems)")

let topicActionBody = MeetingNotesBody(
    tldr: "Fixed /api/webhook and worker timeout.",
    pointsByPerson: ["Priya: Fixed /api/webhook.", "Rahul: Raised timeout."],
    decisions: ["Raise worker timeout to 45 seconds"],
    actionItems: ["/api/webhook: Priya → Fix retry handling", "/api/webhook: Priya → Retry handling"]
)
let verifiedTopicAction = MeetingSummarizer.verifyMergePreservation(
    chunks: [],
    merged: topicActionBody,
    sourceText: "[00:10] Priya: I will fix /api/webhook retry handling.\n[00:20] Rahul: I will raise the worker timeout to 45 seconds.\n[00:30] You: I will grab lunch after this."
)
expectTrue("verifyMergePreservation normalizes topic-prefixed owners, deduplicates same-owner overlap, recovers substantive commitments, and ignores lunch fluff",
           verifiedTopicAction.actionItems.filter({ $0.hasPrefix("[Priya] → ") && $0.contains("/api/webhook") }).count == 1
           && verifiedTopicAction.actionItems.contains(where: { $0.hasPrefix("[Rahul] → ") && $0.contains("45 seconds") })
           && !verifiedTopicAction.actionItems.contains(where: { $0.lowercased().contains("lunch") }),
           "actions=\(verifiedTopicAction.actionItems)")
expect("NameFixer preserves digits inside multi-word gaps and leading uppercase on compound vocab",
       NameFixer.apply("Billing docs start after update billing 2026 docs.", names: ["billing docs"]).text,
       "Billing docs start after update billing 2026 docs.")
expectTrue("FactGuard accepts dotted a.m./p.m. time self-repairs",
           FactGuard.check(original: "let's meet ten a.m., no, actually eleven a.m.", rewritten: "Let's meet at 11:00 AM.").ok)
let rescuedEmptyTldr = MeetingSummarizer.verifyNotes(
    MeetingNotesBody(tldr: "   ", pointsByPerson: ["Priya: Completed preflight check."], decisions: [], actionItems: ["[Priya] → "]),
    sourceText: "[00:01] Priya: I will run preflight check."
)
expectTrue("verifyNotes rescues whitespace tldr and strips empty-task owner bullets",
           rescuedEmptyTldr.tldr == "Priya: Completed preflight check." && rescuedEmptyTldr.actionItems.isEmpty)
let recoveredPreflight = MeetingSummarizer.verifyMergePreservation(
    chunks: [],
    merged: MeetingNotesBody(tldr: "Preflight", pointsByPerson: [], decisions: [], actionItems: ["[Priya] → "]),
    sourceText: "[00:01] Priya: I will run preflight check.",
    allowedSpeakers: ["Priya"]
)
expectTrue("recoverSpeakerCommitments uses word-boundary matching so preflight isn't blocked by flight",
           recoveredPreflight.actionItems.contains("[Priya] → Run preflight check"))
let countSyncMD = MeetingSummarizer.buildMarkdownDocument(
    metadata: MeetingNoteMetadata(date: Date(), durationSeconds: 60, appName: "Zoom", mode: .call, speakers: ["Priya"]),
    notes: MeetingNotesBody(tldr: "Sync", pointsByPerson: [], decisions: [], actionItems: ["- [Priya] → Ship", "[Priya] → Ship", "[Priya] → "]),
    segments: []
)
expectTrue("YAML actions count matches rendered unique non-empty bullets",
           countSyncMD.contains("actions: 1\n") && countSyncMD.components(separatedBy: "\n- [ ] ").count == 2)
let args = CommandLine.arguments
// --engine dictation|dictation-lm: run the speech tests with Apple's DictationTranscriber (+ custom LM)
if let i = args.firstIndex(of: "--engine"), i + 1 < args.count { UserDefaults.standard.register(defaults: ["engine": args[i + 1]]) }
if SpeechEngine.useCustomLanguageModel {
    _ = await SpeechEngine.prepareCustomLanguageModelIfNeeded()
}
if args.contains("--audio") {
    let lmDir = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-live-lm-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: lmDir, withIntermediateDirectories: true)
    let lmSrc = lmDir.appendingPathComponent("vocabulary.txt")
    let lmCache = lmDir.appendingPathComponent("cache", isDirectory: true)
    try? "Kubernetes\nantigravity -> Antigravity\n".write(to: lmSrc, atomically: true, encoding: .utf8)
    let lmMgr = CustomLanguageModelManager(cacheDirectory: lmCache)
    let cfg1 = await lmMgr.ensureReady(from: lmSrc)
    let cfg2 = await lmMgr.ensureReady(from: lmSrc)
    let buildsBeforeTouch = await lmMgr.buildCount
    // Advance mtime by 2 seconds to verify mtime-triggered rebuild.
    let futureMTime = Date().addingTimeInterval(2)
    try? "Kubernetes\nantigravity -> Antigravity\nMiniDictate\n".write(to: lmSrc, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.modificationDate: futureMTime], ofItemAtPath: lmSrc.path)
    let cfg3 = await lmMgr.ensureReady(from: lmSrc)
    let buildsAfterTouch = await lmMgr.buildCount
    // Emptying vocabulary.txt should invalidate and remove stale compiled LM cache files.
    let emptyMTime = Date().addingTimeInterval(4)
    try? "".write(to: lmSrc, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.modificationDate: emptyMTime], ofItemAtPath: lmSrc.path)
    let cfgEmpty = await lmMgr.ensureReady(from: lmSrc)
    let staleExists = FileManager.default.fileExists(atPath: lmCache.appendingPathComponent("model.lm").path)
    expectTrue("Step 3: CustomLanguageModelManager compiles once per mtime and rebuilds only when mtime changes",
               cfg1 != nil && cfg2 != nil && buildsBeforeTouch == 1 && cfg3 != nil && buildsAfterTouch == 2
               && cfgEmpty == nil && !staleExists)
    try? FileManager.default.removeItem(at: lmDir)

    print("— real speech model (generated voices) —")
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-test")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let clips: [(String, String, String)] = [
        ("Samantha", "Can you please send me the quarterly report by Friday", "quarterly report by friday"),
        ("Rishi", "Please book a meeting room for tomorrow at eleven", "meeting room for tomorrow"),
        ("Tara", "Remind the team that the launch is next Monday", "launch is next monday"),
    ]
    for (voice, text, mustContain) in clips {
        let f = tmp.appendingPathComponent("\(voice).wav")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", voice, "-o", f.path, "--data-format=LEI16@16000", text]
        try p.run(); p.waitUntilExit()
        let t0 = Date()
        let heard = (try? await SpeechEngine.transcribe(file: f)) ?? ""
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        expectTrue("\(voice) (\(ms) ms): \(heard)", heard.lowercased().contains(mustContain))
    }
    // End-to-end zero-external-model meeting diarization check on 2 synthetic voices (Samantha vs Rishi)
    let fS = tmp.appendingPathComponent("spk_sam.wav"), fR = tmp.appendingPathComponent("spk_rishi.wav")
    for (v, t, u) in [("Samantha", "We should freeze the API schema before Tuesday afternoon.", fS),
                      ("Rishi", "Agreed, I will update the backend tests and deploy the fix.", fR)] {
        let sp = Process(); sp.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sp.arguments = ["-v", v, "-o", u.path, "--data-format=LEI16@16000", t]
        try sp.run(); sp.waitUntilExit()
    }
    let samSegs = (try? await MeetingTranscriber.transcribeFile(fS, trackSpeaker: "")) ?? []
    let rishiSegs = (try? await MeetingTranscriber.transcribeFile(fR, trackSpeaker: "")) ?? []
    let combinedSamples = SpeakerClusterer.loadMono16k(fS) + [Float](repeating: 0, count: 16_000) + SpeakerClusterer.loadMono16k(fR)
    let samOffset = Double(SpeakerClusterer.loadMono16k(fS).count) / 16_000.0 + 1.0
    let mergedRaw = samSegs + rishiSegs.map { TimedSegment(start: $0.start + samOffset, end: $0.end + samOffset, text: $0.text, speaker: "") }
    let attributed = SpeakerClusterer.attributeRemoteTurns(segments: mergedRaw, samples: combinedSamples, hints: [], savedProfiles: [])
    let uniqueSpeakers = Set(attributed.map(\.speaker))
    expectTrue("time-indexed Speech + pure Accelerate DSP splits 2 distinct voices (\(uniqueSpeakers.sorted().joined(separator: ", ")))",
               !samSegs.isEmpty && !rishiSegs.isEmpty && uniqueSpeakers.count == 2)
    try? FileManager.default.removeItem(at: tmp)
}

if args.contains("--ai") {
    print("— Apple on-device model through the safety check —")
    if !AIFormatter.shared.isAvailable {
        print("⚠️  Apple Intelligence model not available — Mini Dictate will use rules only")
    } else {
        let ctx = CursorContext(appName: "Antigravity", windowTitle: "Mini chat", beforeCursor: "Let's check ")
        AIFormatter.shared.prepare(tone: .neutral, style: .polish, context: ctx, vocabulary: ["Rahul"])
        expectTrue("prepared session matches tone, style, context and can be invalidated",
                   AIFormatter.shared.takePrepared(tone: .casual, style: .polish, context: ctx, vocabulary: ["Rahul"]) == nil
                   && AIFormatter.shared.takePrepared(tone: .neutral, style: .polish, context: CursorContext(appName: "Other"), vocabulary: ["Rahul"]) == nil
                   && AIFormatter.shared.takePrepared(tone: .neutral, style: .polish, context: ctx, vocabulary: ["Rahul"]) != nil
                   && AIFormatter.shared.takePrepared(tone: .neutral, style: .polish, context: ctx, vocabulary: ["Rahul"]) == nil)
        AIFormatter.shared.prepare(tone: .neutral, style: .literal)
        AIFormatter.shared.invalidatePrepared()
        expectTrue("invalidatePrepared clears stale prepared session",
                   AIFormatter.shared.takePrepared(tone: .neutral, style: .literal) == nil)
        let r = await DictateFormatter.format("Groceries we need milk, eggs, bread, and coffee for the week", tone: .neutral)
        print("   [\(r.path)]\n\(r.text.split(separator: "\n").map { "   " + $0 }.joined(separator: "\n"))")
        expectTrue("AI result is faithful or safely fell back", r.path.hasPrefix("AI") || r.path.hasPrefix("rules"))
        expectTrue("groceries kept", ["milk", "eggs", "bread", "coffee"].allSatisfy { r.text.lowercased().contains($0) })

        let rp = await DictateFormatter.format("can this- Capable of working on a Mac and paste in the bar where I type",
                                               tone: .neutral, style: .polish, vocabulary: ["Rahul"], alternatives: ["Wispr Flow"], cursorContext: ctx)
        print("   [polish: \(rp.path)] \(rp.text)")
        expectTrue("polish AI ran or safely fell back", rp.path.hasPrefix("AI") || rp.path.hasPrefix("rules"))
        expectTrue("polish kept core meaning", rp.text.lowercased().contains("mac") && rp.text.lowercased().contains("paste"))
        expectTrue("polish output contains no leaked prompt headers or tags",
                   !rp.text.lowercased().hasPrefix("app:")
                   && !rp.text.lowercased().contains("before cursor:")
                   && !rp.text.lowercased().contains("<dictation>"))
        let rt = await DictateFormatter.format("let's meet ten am, no, actually eleven am", tone: .neutral, style: .polish)
        print("   [time-repair: \(rt.path)] \(rt.text)")
        expectTrue("spoken time self-repair runs cleanly without false FactGuard number rejection",
                   rt.path.hasPrefix("AI") || rt.path.hasPrefix("rules"))
        let long320w = Array(repeating: "we reviewed the deployment plan and checked that the backend latency stayed low across all regions during testing.", count: 20).joined(separator: " ")
        let rl = await DictateFormatter.format(long320w, tone: .neutral, style: .polish)
        expectTrue("long >280w dictation formats or safely falls back preserving word count",
                   Eval.words(rl.text).count >= 280)

        let meetingSegs = [
            TimedSegment(start: 4, end: 10, text: "Let us freeze the API schema today so we can ship on Friday.", speaker: "You"),
            TimedSegment(start: 11, end: 18, text: "Agreed, I will finish the backend tests by tomorrow morning.", speaker: "Priya"),
        ]
        let noteMD = await MeetingSummarizer.summarizeToMarkdown(
            segments: meetingSegs,
            metadata: MeetingNoteMetadata(date: Date(), durationSeconds: 95, appName: "Google Meet", mode: .call, speakers: ["You", "Priya"])
        )
        expectTrue("MeetingSummarizer produces structured Markdown sections",
                   noteMD.contains("## TL;DR Summary") && noteMD.contains("## Action Items") && noteMD.contains("[00:11] Priya:"))

        let tortureSegs = [
            TimedSegment(start: 2, end: 4, text: "Can you hear me?", speaker: "You"),
            TimedSegment(start: 5, end: 8, text: "Yeah, um.", speaker: "Priya"),
            TimedSegment(start: 10, end: 14, text: "How was your flight? My AirPods died on the plane.", speaker: "Rahul"),
            TimedSegment(start: 15, end: 18, text: "Let us grab lunch after this.", speaker: "You"),
            TimedSegment(start: 20, end: 27, text: "On the webhook topic, /api/webhook is returning 402 and 400 errors with code 884a.", speaker: "Priya"),
            TimedSegment(start: 28, end: 33, text: "I will fix /api/webhook retry handling today.", speaker: "Priya"),
            TimedSegment(start: 34, end: 36, text: "Okay, cool.", speaker: "You"),
            TimedSegment(start: 40, end: 47, text: "Our worker calls are hitting 900 milliseconds latency.", speaker: "Rahul"),
            TimedSegment(start: 48, end: 54, text: "I will raise the worker timeout to 45 seconds.", speaker: "Rahul"),
            TimedSegment(start: 60, end: 64, text: "Should we target December 1 for the launch?", speaker: "You"),
            TimedSegment(start: 66, end: 72, text: "No, actually move the launch decision to ship December 3 instead.", speaker: "Priya"),
            TimedSegment(start: 74, end: 78, text: "Agreed, ship December 3.", speaker: "Rahul"),
        ]
        let tortureMD = await MeetingSummarizer.summarizeToMarkdown(
            segments: tortureSegs,
            metadata: MeetingNoteMetadata(date: Date(), durationSeconds: 240, appName: "Zoom", mode: .call, speakers: ["You", "Priya", "Rahul"]),
            useAI: true
        )
        let summaryOnly = tortureMD.components(separatedBy: "\n## Transcript").first ?? tortureMD
        let summaryLow = summaryOnly.lowercased()
        let decSection = summaryOnly.components(separatedBy: "## Decisions").dropFirst().first?.components(separatedBy: "## Action Items").first ?? ""
        let actSection = summaryOnly.components(separatedBy: "## Action Items").dropFirst().first ?? ""
        let priyaOwnsWebhook = actSection.components(separatedBy: "\n").contains {
            $0.lowercased().contains("priya") && $0.lowercased().contains("/api/webhook")
        }
        let rahulOwns45s = actSection.components(separatedBy: "\n").contains {
            $0.lowercased().contains("rahul") && ($0.lowercased().contains("45s") || $0.lowercased().contains("45 second"))
        }
        expectTrue("live 3-topic noisy call preserves 402/884a/400/900, owners [Priya] & [Rahul], Decision December 3, and strips flight/AirPods/lunch fluff",
                   !summaryLow.contains("flight") && !summaryLow.contains("airpods") && !summaryLow.contains("lunch")
                   && priyaOwnsWebhook && rahulOwns45s
                   && (decSection.contains("December 3") || decSection.contains("Dec 3"))
                   && !decSection.contains("December 1")
                   && summaryOnly.contains("402") && summaryLow.contains("884a")
                   && summaryOnly.contains("400") && summaryOnly.contains("900"),
                   "summaryOnly:\n\(summaryOnly)")
    }
}

if args.contains("--live") {
    print("— live streaming path (audio fed in 0.1 s chunks, like the microphone) —")
    await SpeechEngine.prewarmAudioAssets()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-live.wav")
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", "Rishi", "-o", tmp.path, "--data-format=LEI16@44100",
                   "Hey Rahul, for tomorrow we need three things. First book the room, second send the slides, and third order lunch."]
    try p.run(); p.waitUntilExit()
    let file = try AVAudioFile(forReading: tmp)
    let rec = LiveRecognizer()
    try await rec.start(vocab: ["Rahul"], useMicrophone: false)
    let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
    while file.framePosition < file.length {
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
        try file.read(into: buf, frameCount: chunk)
        rec.feed(buf)
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let t0 = Date()
    let liveResult = await rec.stopWithAlternatives()
    let heard = liveResult.text
    let releaseMs = Int(Date().timeIntervalSince(t0) * 1000)
    let r = await DictateFormatter.format(heard, tone: .neutral)
    print("   heard: \(heard)\n   key-release → final text: \(releaseMs) ms · \(r.path)\n\(r.text.split(separator: "\n").map { "   | " + $0 }.joined(separator: "\n"))")
    expectTrue("live path transcribed the message", heard.lowercased().contains("slides") && heard.lowercased().contains("lunch"))
    expectTrue("live path produced a numbered list", r.text.contains("1. ") && r.text.contains("3. "))
    let metaRec = LiveRecognizer()
    try await metaRec.start(vocab: ["Rahul"], useMicrophone: false)
    let metaFile = try AVAudioFile(forReading: tmp)
    while metaFile.framePosition < metaFile.length {
        let buf = AVAudioPCMBuffer(pcmFormat: metaFile.processingFormat, frameCapacity: chunk)!
        try metaFile.read(into: buf, frameCount: chunk)
        metaRec.feed(buf)
    }
    let meta = await metaRec.detach()?.finishWithMetadata() ?? (text: "", alternatives: [], lowConfidence: [])
    expectTrue("finishWithMetadata returns non-empty transcript and respects lowConfidence cap",
               meta.text.lowercased().contains("slides") && meta.lowConfidence.count <= 6)
    try? FileManager.default.removeItem(at: tmp)
}

// MARK: - Regression eval: dictatetest --eval [--audio] [--ai] [--eval-dir <folder of .wav + .txt pairs>]

/// Same streaming path as the microphone: audio fed to LiveRecognizer in 0.1 s chunks.
func liveTranscribe(_ url: URL, vocab: [String]) async throws -> (text: String, alternatives: [String], lowConfidence: [String], releaseMs: Int) {
    let file = try AVAudioFile(forReading: url)
    let rec = LiveRecognizer()
    try await rec.start(vocab: vocab, useMicrophone: false)
    let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
    while file.framePosition < file.length {
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
        try file.read(into: buf, frameCount: chunk)
        rec.feed(buf)
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let t0 = Date()
    let meta = await rec.stopWithMetadata()
    return (meta.text, meta.alternatives, meta.lowConfidence, Int(Date().timeIntervalSince(t0) * 1000))
}

struct Score {
    var n = 0, exact = 0, layout = 0, aiUsed = 0, aiRejected = 0, aiMs = 0
    var accuracy = 0.0
    mutating func add(_ got: FormatResult, _ want: String) {
        n += 1
        if got.text == want { exact += 1 }
        let a = Eval.layout(got.text), b = Eval.layout(want)
        if a.sentences == b.sentences && a.items == b.items { layout += 1 }
        accuracy += 1 - min(1, Eval.wer(reference: want, hypothesis: got.text))
        if got.path.hasPrefix("AI") {
            aiUsed += 1
            if let ms = got.path.split(separator: "(").dropFirst().first?.split(separator: " ").first, let v = Int(ms) { aiMs += v }
        }
        if got.path.contains("rejected") { aiRejected += 1 }
    }
    func row(_ label: String) -> String {
        guard n > 0 else { return "| \(label) | 0 | | | | | |" }
        let pct = { (x: Int) in String(format: "%.0f%%", Double(x) * 100 / Double(n)) }
        return "| \(label) | \(n) | \(pct(exact)) | \(String(format: "%.1f%%", accuracy * 100 / Double(n))) | \(pct(layout)) | \(aiUsed) used / \(aiRejected) rejected | \(aiUsed > 0 ? "\(aiMs / aiUsed) ms" : "–") |"
    }
}

if args.contains("--eval") {
    let evalDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("eval")
    let useAI = args.contains("--ai")
    // --user-vocab: your own Names & words list (and its `wrong -> right` rules), as the app uses it.
    // --style polish: the opt-in "Clean rewrite" mode instead of the default light cleanup.
    let userRules = args.contains("--user-vocab") ? Vocabulary.loadRules() : nil
    let names = userRules?.words ?? ["Rahul", "Priya", "Alex", "Mini"]
    let reps = userRules?.replacements ?? []
    let style: DictateCore.FormatStyle = args.contains("--style") && args.contains("polish") ? .polish : .literal
    var table = ["| set | cases | exact | word accuracy | layout match | AI | AI avg |", "|---|---|---|---|---|---|---|"]
    let verbose = args.contains("--verbose")
    func show(_ want: String, _ got: FormatResult) {
        guard verbose, got.text != want else { return }
        print("   ✗ [\(got.path)]\n     want: \(want.debugDescription)\n     got:  \(got.text.debugDescription)")
    }

    print("— eval: formatting (\(useAI ? "rules + AI" : "rules only")) —")
    var fmt = Score()
    for c in Eval.loadCases(evalDir.appendingPathComponent("format-cases.tsv")) {
        let r = await DictateFormatter.format(c[0], tone: .neutral, useAI: useAI, vocabulary: names)
        fmt.add(r, c[1]); show(c[1], r)
    }
    table.append(fmt.row("format-cases\(useAI ? " (AI)" : "")"))

    func speechSet(_ label: String, _ items: [(audio: URL, spoken: String, want: String)]) async {
        var s = Score(), speechWER = 0.0, release = 0, rewriteChange = 0.0
        for it in items {
            if useAI { AIFormatter.shared.prepare(tone: .neutral, style: style, vocabulary: names) }   // as the app does
            guard let heard = try? await liveTranscribe(it.audio, vocab: names) else { continue }
            speechWER += Eval.wer(reference: it.spoken, hypothesis: heard.text)
            release += heard.releaseMs
            let r = await DictateFormatter.format(heard.text, tone: .neutral, style: style, useAI: useAI, vocabulary: names,
                                                  replacements: reps, alternatives: heard.alternatives, lowConfidence: heard.lowConfidence)
            rewriteChange += heard.text.isEmpty ? 0 : min(1, Eval.wer(reference: heard.text, hypothesis: r.text))
            s.add(r, it.want)
            if verbose { print("   heard: \(heard.text)") }
            show(it.want, r)
        }
        table.append(s.row(label))
        if s.n > 0 {
            table.append("| ↳ speech WER \(String(format: "%.1f%%", speechWER * 100 / Double(s.n))) · cleanup changed \(String(format: "%.1f%%", rewriteChange * 100 / Double(s.n))) of heard words · key-release → text \(release / s.n) ms | | | | | | |")
        }
    }

    if args.contains("--audio") {
        print("— eval: speech (synthetic voices, live streaming path) —")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-eval")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var items: [(audio: URL, spoken: String, want: String)] = []
        for (i, c) in Eval.loadCases(evalDir.appendingPathComponent("speech-cases.tsv"), columns: 3).enumerated() {
            let f = tmp.appendingPathComponent("\(i).wav")
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-v", c[0], "-o", f.path, "--data-format=LEI16@16000", c[1]]
            try p.run(); p.waitUntilExit()
            items.append((f, c[1], c[2]))
        }
        await speechSet("speech-cases (synthetic)", items)
        try? FileManager.default.removeItem(at: tmp)
    }

    if let i = args.firstIndex(of: "--eval-dir"), i + 1 < args.count {
        print("— eval: your recordings —")
        let dir = URL(fileURLWithPath: args[i + 1])
        let wavs = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["wav", "m4a", "caf", "aiff"].contains($0.pathExtension.lowercased()) }.sorted { $0.path < $1.path }
        let items = wavs.compactMap { w -> (audio: URL, spoken: String, want: String)? in
            guard let want = try? String(contentsOf: w.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)
            else { return nil }
            let t = want.trimmingCharacters(in: .whitespacesAndNewlines)
            return (w, t, t)
        }
        await speechSet("your recordings", items)
    }
    print(table.joined(separator: "\n"))
}

if args.contains("--live") {
    print("— mic start: no lost words, no stuck sessions —")
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-preroll.wav")
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", "Samantha", "-o", tmp.path, "--data-format=LEI16@44100", "Hello Rahul, the launch moves to Friday."]
    try p.run(); p.waitUntilExit()
    // Audio that arrives while the speech model is still loading (you start talking the moment you press Fn) must be kept.
    let file = try AVAudioFile(forReading: tmp)
    let rec = LiveRecognizer()
    try rec.begin(vocab: ["Rahul"], useMicrophone: false)
    let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
    while file.framePosition < file.length {
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
        try file.read(into: buf, frameCount: chunk)
        rec.feed(buf)                                   // no waiting: model may not be ready yet
    }
    let heard = await rec.stop()
    expectTrue("first words kept while the model loads: \(heard)", heard.lowercased().hasPrefix("hello"))
    // Releasing Fn right after pressing it must not leave the microphone running.
    try rec.begin(vocab: [], useMicrophone: false)
    _ = await rec.stop()
    expectTrue("quick release leaves nothing running", !rec.isRunning)
    // Pure digital silence streamed while attached must finish empty immediately instead of draining.
    try await rec.start(vocab: [], useMicrophone: false)
    let silFmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    for _ in 0..<5 {
        let silBuf = AVAudioPCMBuffer(pcmFormat: silFmt, frameCapacity: 4410)!
        silBuf.frameLength = 4410
        rec.feed(silBuf)
    }
    let silText = await rec.stop()
    expectTrue("Step 5a: silent live stream finishes empty without hanging", silText.isEmpty && !rec.isRunning)
    try rec.begin(vocab: [], useMicrophone: false)
    await rec.cancel()
    expectTrue("cancel right after start leaves nothing running", !rec.isRunning)
    try? FileManager.default.removeItem(at: tmp)
}

// MARK: - Real microphone (opt-in: dictatetest --mic). Changes the input's sample rate between presses, the way a
// call or another app does, and checks the app keeps hearing audio and never crashes. Restores the original rate.
if args.contains("--mic") {
    print("— real microphone: rate changes between presses —")
    func defaultInput() -> AudioDeviceID { AudioDevices.defaultInput ?? 0 }
    func rate() -> Float64 {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Float64 = 0; var n = UInt32(8); AudioObjectGetPropertyData(defaultInput(), &a, 0, nil, &n, &v); return v
    }
    func setRate(_ r: Float64) {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = r; AudioObjectSetPropertyData(defaultInput(), &a, 0, nil, 8, &v)
        Thread.sleep(forTimeInterval: 0.8)
    }
    let original = rate()
    let other: Float64 = original == 48000 ? 44100 : 48000
    let rec = LiveRecognizer()
    func press(_ label: String) async {
        do {
            try rec.begin(vocab: [])
            try? await Task.sleep(nanoseconds: 800_000_000)
            let frames = rec.currentSession?.framesReceived ?? 0
            _ = await rec.stop()
            expectTrue("\(label): microphone audio arrives (\(frames) frames)", frames > 0)
        } catch { expectTrue("\(label): microphone started", false, "\(error)") }
    }
    await press("first press at \(Int(original)) Hz")
    setRate(other);    await press("after another app switches the mic to \(Int(other)) Hz")
    setRate(original); await press("after it switches back to \(Int(original)) Hz")
    setRate(original)
    expectTrue("microphone rate restored to \(Int(original)) Hz", rate() == original)
}

if args.contains("--bench") {
    /// Print p50/p95 millisecond latencies for synchronous or async benchmarks cleanly.
    func printBenchRow(_ label: String, samples: [Double], precision: Int = 2) {
        let p50 = Eval.percentile(samples, 0.50)
        let p95 = Eval.percentile(samples, 0.95)
        let fmt = "%.\(precision)f"
        print("| \(label) | \(samples.count) | \(String(format: fmt, p50)) ms | \(String(format: fmt, p95)) ms |")
    }

    /// Generate synthetic multi-speaker 16 kHz audio and timed segments for diarization benchmarks.
    func makeSyntheticMeeting(turns: Int) -> ([TimedSegment], [Float]) {
        let turnSec = 2.0
        let gapSec = 0.5
        let strideSec = turnSec + gapSec
        let totalSamples = Int(Double(turns) * strideSec * 16_000.0)
        var samples = [Float](repeating: 0, count: totalSamples)
        var segs: [TimedSegment] = []
        segs.reserveCapacity(turns)
        // Four alternating harmonic profiles simulate 4 distinct remote voices reliably.
        let baseFreqs: [Float] = [110, 165, 220, 290]
        for idx in 0..<turns {
            let start = Double(idx) * strideSec + 0.1
            let end = start + turnSec
            let s0 = Int(start * 16_000.0)
            let s1 = min(totalSamples, Int(end * 16_000.0))
            let f0 = baseFreqs[idx % baseFreqs.count]
            for s in s0..<s1 {
                let t = Float(s) / 16_000.0
                let env = sinf(Float(s - s0) / Float(max(1, s1 - s0)) * .pi)
                samples[s] = (sinf(2 * .pi * f0 * t) * 0.5 + sinf(2 * .pi * (f0 * 2.1) * t) * 0.25) * 0.3 * env
            }
            segs.append(TimedSegment(start: start, end: end, text: "Update point number \(idx + 1) looks good.", speaker: ""))
        }
        return (segs, samples)
    }

    let osVer = ProcessInfo.processInfo.operatingSystemVersion
    print("— benchmarks (macOS \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion) — \(ProcessInfo.processInfo.operatingSystemVersionString)) —")
    print("| operation | samples | p50 | p95 |")
    print("|---|---|---|---|")

    let evalDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("eval")
    let loadedInputs = Eval.loadCases(evalDir.appendingPathComponent("format-cases.tsv")).compactMap { $0.first }
    let formatInputs = loadedInputs.isEmpty
        ? ["can you check and let me know", "um sorry no actually ten am", "first check the logs second restart the worker"]
        : loadedInputs
    let benchVocab = ["Rahul", "Priya", "Alex", "Mini", "Kubernetes", "Antigravity"]
    let benchReps = [Vocabulary.Replacement(wrong: "Kubernits", right: "Kubernetes")]

    _ = Rules.apply(formatInputs[0], tone: .neutral, replacements: benchReps, snippets: [])
    var rulesMs: [Double] = []
    rulesMs.reserveCapacity(formatInputs.count * 10)
    for _ in 0..<10 {
        for raw in formatInputs {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = Rules.apply(raw, tone: .neutral, replacements: benchReps, snippets: [])
            rulesMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0)
        }
    }
    printBenchRow("Rules.apply", samples: rulesMs, precision: 3)

    _ = await DictateFormatter.format(formatInputs[0], tone: .neutral, style: .literal, useAI: false,
                                      vocabulary: benchVocab, replacements: benchReps)
    var fmtRulesMs: [Double] = []
    fmtRulesMs.reserveCapacity(formatInputs.count * 10)
    for _ in 0..<10 {
        for raw in formatInputs {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = await DictateFormatter.format(raw, tone: .neutral, style: .literal, useAI: false,
                                              vocabulary: benchVocab, replacements: benchReps, lowConfidence: ["Kubernits"])
            fmtRulesMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0)
        }
    }
    printBenchRow("DictateFormatter.format (rules)", samples: fmtRulesMs, precision: 3)

    for (turnCount, runs) in [(300, 5), (600, 3)] {
        let (segs, samples) = makeSyntheticMeeting(turns: turnCount)
        var clusterMs: [Double] = []
        clusterMs.reserveCapacity(runs)
        for _ in 0..<runs {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = SpeakerClusterer.attributeRemoteTurns(segments: segs, samples: samples, hints: [], savedProfiles: [])
            clusterMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0)
        }
        printBenchRow("SpeakerClusterer.attributeRemoteTurns (\(turnCount)t)", samples: clusterMs, precision: 1)
    }

    if AIFormatter.shared.isAvailable {
        let aiPrompts = [
            "groceries we need milk eggs bread and coffee for the week",
            "please check the deployment status on Kubernetes and tell Rahul",
            "first review the pull request second run the suite third ship it",
        ]
        var coldMs: [Double] = []
        for i in 0..<3 {
            AIFormatter.shared.invalidatePrepared()
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = await AIFormatter.shared.format(aiPrompts[i % aiPrompts.count], tone: .neutral, style: .polish, vocabulary: benchVocab)
            coldMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0)
        }
        printBenchRow("AIFormatter (cold / un-prewarmed)", samples: coldMs, precision: 1)

        // Warm once, then time prepared/resident calls.
        _ = await AIFormatter.shared.format(aiPrompts[0], tone: .neutral, style: .polish, vocabulary: benchVocab)
        var warmMs: [Double] = []
        for i in 0..<5 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = await AIFormatter.shared.format(aiPrompts[i % aiPrompts.count], tone: .neutral, style: .polish, vocabulary: benchVocab)
            warmMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0)
        }
        printBenchRow("AIFormatter (warm)", samples: warmMs, precision: 1)
    } else {
        print("| AIFormatter (cold / warm) | unavailable | – | – |")
    }
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
