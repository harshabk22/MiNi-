# Mini Dictate — dictation anywhere

Hold **Fn**, speak, release → the text is pasted where your cursor is. Native macOS menu-bar app (Swift), using
Apple's on-device speech recognition and Apple Intelligence model — nothing to download.

**Requires** macOS 26+, Apple Silicon, Xcode Command Line Tools.

## Build & run
```bash
./build.sh                    # builds "Mini Dictate.app" + test tools into .build/
open "Mini Dictate.app"
```
`install.sh` copies the app to `~/Applications` so Spotlight can find it. When you develop, run the copy in this folder.

First launch: allow **Microphone**, **Accessibility** and **Input Monitoring** for “Mini Dictate”.
The app restarts by itself once they're granted, then registers itself to open at login. You can turn that off in the menu.
Recommended: System Settings → Keyboard → “Press 🌐 key to” → **Do Nothing**.

macOS links permissions to the app's signature. An ad-hoc signed rebuild counts as a new app, so the permissions reset.
Run `scripts/create-signing-cert.sh` once to avoid that.

## Use
| Do | Result |
|---|---|
| Hold Fn, speak, release | Push-to-talk |
| Tap Fn ×3 | Hands-free; tap Fn to stop (auto-stops after 3 minutes) |
| Esc while listening | Cancel |
| Say "new line", "new paragraph", "bullet" | Exact layout |
| ⌃⌘V | Paste the last dictation again |
| ⌃⌥⌘V | Paste the last dictation **as heard** — no cleanup (undo a bad cleanup with ⌘Z first) |
| Menu → Names & words… | Teach it names and terms it mishears (`wrong -> right` for exact fixes) |

Cleanup keeps your own words by default: fixed rules for fillers, spoken commands, self-corrections and lists, with no
AI (measured as the most faithful, see `eval/BASELINE.md`). **Smart formatting** (Apple's on-device AI) and **Clean
rewrite** in the menu are opt-in; a Clean rewrite is still rejected (and the rule-based text used) if it drops, swaps or adds more than
about 1 in 12 of your words.

## Source
| Path | What |
|---|---|
| `Sources/DictateCore/Recognizer.swift` · `AudioDevices.swift` | Audio device routing → Apple SpeechAnalyzer (live, on-device) |
| `Sources/DictateCore/NameFixer.swift` | Fixes misheard names/typos using your list + N-best alternatives |
| `Sources/DictateCore/Formatter.swift` | Rules: fillers, commands, corrections, pause boundaries, lists, per-app tone |
| `Sources/DictateCore/AIFormatter.swift` | Rules + optional Apple on-device AI pass (`FactGuard` / `Faithfulness`) |
| `Sources/DictateCore/FocusProbe.swift` · `Paster.swift` | Focused element probe · paste + clipboard restore · `HistoryStore` / `Delivery` / `KeyPolicy` |
| `Sources/DictateCore/Vocabulary.swift` | Your names list + names from Mini's memory |
| `Sources/DictateCore/CallDetector.swift` · `MeetingRecorder.swift` | Call detection + two-track mic/system audio capture |
| `Sources/DictateCore/MeetingTranscriber.swift` · `SpeakerClusterer.swift` · `MeetingSummarizer.swift` | Meeting transcription, Accelerate speaker clustering, and Markdown notes |
| `Sources/MiniDictate/` · `Sources/DictateLMHelper/` · `Sources/ObjCGuard/` | Menu-bar app (Fn watcher, HUD) · isolated LM helper · Objective-C audio guard |
| `Sources/dictatetest`, `Sources/dictatecli`, `Eval.swift` | Tests, `--eval` / `--bench` scoring · file transcription CLI |
| `scripts/create-signing-cert.sh` | Optional: keeps permissions across rebuilds |

## Test
```bash
.build/dictatetest                       # rules, names, safety check (instant)
.build/dictatetest --audio --live --ai   # + speech model, live streaming path, Apple AI
.build/dictatetest --bench               # p50/p95 latency benchmarks
.build/dictatetest --eval --audio --ai   # quality score on eval/*.tsv (add --verbose to see each miss)
.build/dictatetest --eval --ai --eval-dir ~/MiniDictateClips   # score your own recordings: clip.wav + clip.txt
#   add --user-vocab to use your Names & words list, --style polish to score Clean rewrite.
#   "cleanup changed X% of heard words" shows how much formatting rewrote what the speech model heard.
```
Results so far are in [`eval/BASELINE.md`](eval/BASELINE.md).

**Measure accuracy on your own voice**
```bash
defaults write local.mini.dictate saveClips -bool true      # keep your next dictations (this Mac only, max 50)
# …dictate normally for a day, then for each clip in ~/Library/Application Support/MiniDictate/clips:
#    copy <clip>.heard.txt to <clip>.txt and fix it to what you actually said
.build/dictatetest --eval --eval-dir ~/Library/Application\ Support/MiniDictate/clips                    # current engine
.build/dictatetest --eval --eval-dir ~/Library/Application\ Support/MiniDictate/clips --engine dictation # Apple Dictation's engine
defaults write local.mini.dictate engine dictation          # switch the app if that one wins (delete the key to switch back)
```
