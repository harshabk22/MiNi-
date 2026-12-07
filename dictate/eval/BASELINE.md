# Mini Dictate test results

Run: `cd dictate && ./build.sh --no-app && .build/dictatetest --eval --audio --ai`
(`--verbose` shows each miss; `--eval-dir <folder>` scores your own recordings: `clip.caf` + `clip.txt` with the text you
meant; `--engine dictation` uses Apple's DictationTranscriber instead of SpeechTranscriber).

- **exact**: the output is identical to the expected text.
- **word accuracy**: 1 − word error rate against the expected text (punctuation ignored, numbers normalised).
- **layout match**: same number of sentences and list items.
- **speech WER**: what the recognizer heard against what was spoken.

The speech cases use macOS's built-in `say` voices. They show regressions, not how well it hears a real person: use
`--eval-dir` with your own recordings for that.

All numbers: 2026-11-21, macOS 27.2.1, Apple Silicon.

## Formatting (format-cases.tsv, 35 cases, rules + Apple on-device model)

| version | exact | word accuracy | layout match | model used / rejected |
|---|---|---|---|---|
| 0.1 (before) | 32%¹ | 89.5%¹ | 68%¹ | 2 / 0¹ |
| current | 77–80% | 94.6% | 89–91% | 13–14 / 2–3 |

¹ measured on the first 28 cases (the 7 grammar cases were added later).

## Speech (speech-cases.tsv, 12 clips, live streaming path)

| version | speech WER | key release → text |
|---|---|---|
| 0.1 (before) | 5.0% | 95 ms |
| current, SpeechTranscriber (default) | 3.0% | ~110 ms |
| current, DictationTranscriber | 1.5% | ~72 ms |

On these clips both engines made two real word errors each; the WER difference is mostly number formatting
("2nd" vs "second"). Which engine is more accurate for a real voice has to be measured with `--eval-dir`.

Notes:
- The 5.0% → 3.0% gain comes from joining recognizer segments with a space.
- Right after the on-device language model has run, speech WER on the same clips measured 6.7–7.6% in some runs
  (steady 3.0% otherwise). Not yet explained.
- The language model adds about 0.7–1.2 s when it runs; short, clean sentences skip it.

## Language-model cleanup latency (2026-11-23)

macOS unloads the on-device language model after a pause, so a cleanup that started at key release first had to load
it. The model is now loaded when dictation starts, while you speak.

| release → text, 25-word ramble (fresh process each run) | run 1 | run 2 | run 3 |
|---|---|---|---|
| before (model loaded at release) | 3417 ms | 2898 ms | 2242 ms |
| after (model prepared while speaking) | 840 ms | 1019 ms | 1074 ms |

Same output in both cases. Speech WER unchanged (3.0%). One synthetic clip ("Remind the team…", voice Tara) is
misheard in about 1 of 4 runs whether or not the model is prepared; the test feeds audio 5× faster than real time.

## Real recordings: what changes your words (2026-12-06)

Personal test set: 40 push-to-talk clips from one speaker (Indian English, technical instructions), labelled with what
was actually said. Run: `.build/dictatetest --eval --eval-dir <clips> --user-vocab [--ai] [--style polish]`.
"Cleanup changed" = share of the heard words that formatting rewrote.

| setup | clips | word accuracy | speech WER | cleanup changed | layout match |
|---|---|---|---|---|---|
| before: SpeechDetector on, demo names, rules only | 40 | 94.4% | 5.6% | – | 95% |
| SpeechDetector off, demo names, rules only | 37 | 94.0% | 6.0% | 0.3% | 78% |
| SpeechDetector off, your word list, rules only | 37 | **95.3%** | 6.0% | 3.4% | 78% |
| …+ on-device AI, light cleanup | 36 | 92.7% | 6.2% | 6.6% | 61% |
| …+ on-device AI, Clean rewrite | 33 | 87.8% | 5.3% | 12.6% | 70% |

(Clip counts fall because the app deleted the oldest clips during the runs; labelled clips are now kept.)

Findings and decisions:
- **SpeechDetector stays.** Without it, 4 clips got better ("diluting" → deleting, "conform" → confirm) and 5 got worse
  ("Note" → "Not", "this field" → "his field"); the WER change is within run-to-run noise (±0.7 points), while sentence
  punctuation got clearly worse (layout match 95% → 78%).
- **The on-device AI lowers accuracy for this kind of dictation**, even in light mode: it turns statements into questions
  and invents bullet lists. AI formatting is now off by default and Clean rewrite is opt-in.
- **Clean rewrite is guarded word by word** (`FactGuard.wordDrift`): at most 1 content word dropped or invented per 12,
  sound-alike repairs allowed. All 6 harmful rewrites from real history are regression tests.
- **The word list matters most:** adding the speaker's own terms (GitHub, codebase, AGY CLI…) gave the best result.
- Indian English models (en-IN) were tried and were not better; Apple's DictationTranscriber in en-IN switched words
  into another language.

### Audit: old app vs new app, same 32 clips (2026-12-06)

The table above mixes setups: its "Clean rewrite 87.8%" row is the *new* guarded code, not the old app, and its
"95.3%" row had SpeechDetector off, which was then restored. This re-measures each setup as it actually ships, on one
frozen copy of 32 labelled clips (8 of the 40 were deleted by the old app's clip rotation before the fix was installed).

| setup | word accuracy | exact | layout match | speech WER | cleanup changed |
|---|---|---|---|---|---|
| old app (5a6c4b3): Clean rewrite on, vocab Mini + Harsha | 73.6% | 6% | 47% | 4.7% | – |
| **new default: rules only, user word list, SpeechDetector on** | **96.5%** | **47%** | **94%** | 4.7% | 2.8% |
| new + Smart formatting (AI light) | 95.4% | 44% | 78% | 4.7% | 4.5% |
| new + Clean rewrite (guarded) | 89.4% | 6% | 69% | 4.7% | 11.2% |

Old-app numbers come from 5a6c4b3 with only its eval harness patched to use those settings.

### Performance & Accuracy Experiments (2026-12-06)

#### `--bench` Microbenchmarks (`macOS 27.2.1 — Version 27.2.1 (Build 26B131)`)

| operation | samples | Step 1 before (p50 / p95) | Step 2 regex cache (p50 / p95) | Step 4 meeting speed (p50 / p95) | Final post-audit (p50 / p95) |
|---|---|---|---|---|---|
| `Rules.apply` | 350 | 0.400 ms / 0.806 ms | **0.132 ms / 0.513 ms** | 0.132 ms / 0.509 ms | **0.131 ms / 0.507 ms** |
| `DictateFormatter.format (rules)` | 350 | 1.009 ms / 2.324 ms | **0.678 ms / 2.005 ms** | 0.678 ms / 2.019 ms | **0.676 ms / 2.008 ms** |
| `SpeakerClusterer.attributeRemoteTurns (300t)` | 5 | 1797.4 ms / 1801.6 ms | 1813.8 ms / 1825.6 ms | **572.3 ms / 574.1 ms** | **573.0 ms / 577.9 ms** |
| `SpeakerClusterer.attributeRemoteTurns (600t)` | 3 | 10656.6 ms / 10873.7 ms | 10583.1 ms / 10592.9 ms | **1177.7 ms / 1195.0 ms** | **1184.3 ms / 1216.2 ms** |
| `AIFormatter (cold / un-prewarmed)` | 3 | 508.6 ms / 2042.5 ms | 508.1 ms / 1008.3 ms | 537.3 ms / 1455.4 ms | 516.1 ms / 1524.2 ms |
| `AIFormatter (warm)` | 5 | 464.5 ms / 497.5 ms | 465.9 ms / 492.2 ms | 466.7 ms / 510.4 ms | 466.3 ms / 501.0 ms |
| `AIFormatter (Step 6b structured edits, warm)` *(reverted)* | 5 | – | – | – | 771.5 ms / 877.3 ms |

- Synthetic streaming finalize latency (`dictatetest --audio --live --ai`): `63 ms` on final `main`; live interactive `diagnostics.log` across 6 real push-to-talk dictations measured `67–210 ms` (`finalize` / `release-to-transcript`).
- Real two-track call parity (`SpeakerClusterer` windowed disk reads + exact $O(N^2)$ centroid-cosine vs. full in-memory load on saved `.caf` calls):
  - `90.7s` call (`69` You / `65` remote turns): exact echo-bleed (`12/12`) & speaker attribution match (`["Speaker 1", "Speaker 2"]`), `62 ms` windowed vs. `65 ms` in-memory.
  - `284.1s` call (`55` remote turns): exact speaker attribution match (`["Speaker 1", "Speaker 2", "Speaker 3"]`), `32 ms` windowed vs. `71 ms` in-memory (**2.2x faster** with flat RAM).

#### Clip A/B Experiments (`--eval --eval-dir ~/Library/Application Support/MiniDictate/clips --user-vocab`, 32 clips)

| experiment | exact | word accuracy | layout match | speech WER | cleanup changed | key-release → text | decision |
|---|---|---|---|---|---|---|---|
| Baseline (`SpeechTranscriber`, rules only) | 47% | **96.5%** | **94%** | 4.7% | 2.8% | 169 ms | **kept (default)** |
| Step 2a probe: forwarding `lowConfidence` to `NameFixer.apply` | 47% | 96.2% | 94% | 4.7% | – | – | **reverted** (fused `"front and"` → `"frontend"`) |
| Step 2a: `lowConfidence` + N-best `resolveAlternatives` | 47% | 96.0% | 94% | 4.7% | 3.3% | – | **reverted** (`0` wins on clips; fused `"of front and"` → `"frontend"`) |
| Step 3: `DictationTranscriber` (`en-US`, no custom LM) | 0% | 91.2% | 69% | 8.9% | 0.5% | 142 ms | **kept `SpeechTranscriber` default** |
| Step 3: `DictationTranscriber` (`en-US`, `+ custom LM`) | 0% | 91.2% | 69% | 8.9% | – | 139 ms | **kept `SpeechTranscriber` default** (`dictation-lm` stays opt-in) |
| **Step 5 final default** (`SpeechTranscriber`, Steps 1–5) | **47%** | **96.5%** | **94%** | **4.7%** | **2.8%** | **168 ms** | **kept** |
| Step 6a: `prepare()` prefix alignment (`--ai --style polish`) | 6% | 89.4% | 69% | 4.7% | 11.2% | 172 ms | **kept** (format-cases AI `96.5% / 89%` at `482 ms` avg; smoke tests sped up `804→415 ms`, `398→312 ms`) |
| Step 6b: `DynamicGenerationSchema` structured edit list | 31% | **96.5%** | 69% | 4.7% | 2.8% | 168 ms | **reverted** (layout `69% < 94%`; `1130 ms` clip AI avg & `771.5 ms` p50 `>= 300 ms`) |
| `SpeechDetector(.high)` / gain (`1.5x`, `2x`, AGC) | 34.4–37.5% | 96.13–96.50% | 84.4–90.6% | 4.68–5.06% | – | 223–225 ms (post-score) | **reverted** (`det=.high` dropped exact `-9.4%`, layout `-3.2%`) |
| `SpeechTranscriber` (`en-IN` / `en-GB`, `det=.med/.high`) | 25.0–28.1% | 94.84–95.07% | 71.9–90.6% | 5.79–6.36% | – | 253–261 ms (post-score) | **reverted** (UK spelling & pause splits worse on `en-IN`/`en-GB`) |
| Step 7 (`L1` surgical rules: `NameFixer` conjunction guard + tech-noun casing + `rescueFromAlternatives` w/ `limit: 4` + `fixLowConfidenceTypo` + `Rules.fixPauseBoundaries` + `Tone.effective`) | **53%** | **97.0%** | **97%** | **4.7%** | 3.3% | **180 ms** | **kept (default)** (`DictateFormatter` `p50 = 0.775 ms`; recent clips RMS median `-35.8 dB`, min `-41.8 dB`) |

- **Step 5a note on `SpeechDetector` (macOS 27.2.1 build `26B131`):** `SpeechDetector(reportResults: true).results` yields zero events even on multi-second clear speech while paired with `SpeechTranscriber` or `DictationTranscriber`. `LiveSession.shouldSkipDrainOnRelease` therefore cancels immediately on `frames == 0`, pure digital silence (`!hasNonZeroSignal`), or explicit `detectorReported && !speechDetected && streamedWhileAttached` — never canceling real speech when `detector.results` stays empty.
