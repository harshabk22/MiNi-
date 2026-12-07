# How Mini works

## Mini (assistant/mini.py)

```
you ──► prompt (persona + tools + core memories, cached) ──► MiniCPM5-2B in Ollama (16k context, ~2.3 GB RAM)
                     ▲                                              │
                     │                tool call (native XML format) ▼
                     └──── harness checks & tool results ◄── tools run in Python / macOS sandbox
```

**Harness** — the code around the 2B model makes it reliable:
- *Finish gate*: if the model says "done" after a failed action, it is sent back to correct itself.
- *Rescue*: a command written as text instead of a tool call is run the normal way (still needs your OK).
- *Repetition breaker*, *specific failure feedback*, *auto web search when unsure*, *step limit with a final answer*.
- *Prompt cache*: the start of the prompt never changes, so follow-ups re-read only the new message (~0.2 s).

**Tools**: system_info, web_search (multi-engine, parallel page reads, BM25-ranked passages, ~400 tokens),
read_webpage, find_files, read_file (text, PDF, Word), write_file / edit_file (diff + backup), move_file,
move_to_trash, open_file, clipboard, run_command, remember.

**Permissions** — four layers: block list → your approval (y / yes) → macOS sandbox (kernel-enforced: no deletes,
writes only in Desktop/Documents/Downloads, no network except approved downloads, no secrets) → audit log.

**Memory**: SQLite FTS5 (`data/memory.db`). Newest facts load once per session; related ones attach to the message.
Names are saved by code; junk and web-sourced "facts" are rejected.

**Voice** (`/talk`): Moonshine v2 Small Streaming (speech→text, built-in voice detection) → model → macOS `say`,
sentence by sentence. Press Enter to interrupt.

## Mini Dictate (dictate/)

```
Fn (hardware HID watcher) ─► mic ─► Apple SpeechAnalyzer (on-device, + your names as hints)
   ─► Rules & NameFixer (pause boundaries, N-best alt rescue, fillers, commands, corrections, lists, Tone.effective)
   ─► Optional Apple on-device AI (when Smart formatting is enabled; guarded by FactGuard / Faithfulness)
   ─► paste at the cursor (⌘V, clipboard restored) — never into password fields
```
- Hold Fn = push-to-talk; tap Fn ×3 = hands-free (tap Fn to stop, 3 min / 180 s default limit, configurable 30–600 s).
- **Meeting Notes** (`CallDetector`, `MeetingRecorder`, `MeetingTranscriber`, `SpeakerClusterer`, `MeetingSummarizer`): optional two-track call/room capture, echo-bleed gate + Accelerate cosine speaker clustering, and structured Markdown summaries written locally.
- Menu-bar only (`LSUIElement`). Opens at login via `SMAppService`. Opening it again while it runs shows a "running" note.
- Pastes wherever the cursor is, except password fields and clearly non-text spots; "Pasted · Copy" fallback.
- macOS's automatic Escape on 🌐 is ignored; Fn + another key stays a normal shortcut.
- Each press uses a fresh audio engine that reads the microphone's current format (a reused engine crashed or recorded
  silence after a call, another app or a headset changed the microphone's sample rate). Apple's audio exceptions are
  caught by a small Objective-C guard instead of ending the app. If no audio arrives within 0.6 s the microphone is
  restarted once; if the device changes mid-dictation, recording continues on the new device.
- The microphone opens the moment Fn goes down and its audio is kept while the speech model loads, so the first words
  aren't lost; a tap or Fn + another key throws that audio away. Each press is its own session, so a quick release
  can't leave the microphone running.
- Paste waits until the target app is in front, reads the text box back (where the app allows it) to confirm
  "Pasted", restores your clipboard after 1.5 s only if you haven't copied something new, and says so when
  Accessibility is off instead of failing silently.
- Speech uses live partials for the preview and full-accuracy finals (no `fastResults`); segments are joined with a space.
- Speed: ~180 ms key-release → text on real recordings; rules < 1 ms (`0.78 ms` p50); AI pass ~0.5–1.5 s when enabled.
- Quality is measured with `dictatetest --eval` (see `dictate/eval/BASELINE.md`).
