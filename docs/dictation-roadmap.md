# Dictation — roadmap

Megaphone's core surface is on-device dictation that inserts text into the
focused app. This tracks the accuracy/UX work there, informed by the same
16-repo pass as the meeting notes (clones in gitignored `refs/`).

## Done

- **Context packs** (`Sources/ContextPack.swift`, `ContextPackStore.swift`):
  switchable domain vocabularies (software, product, design, finance, medical,
  legal, sales, academia) that auto-select by the frontmost app / browser URL
  and feed both the recognizer's contextual biasing and the phonetic/fuzzy
  corrector — so jargon is right everywhere, not just in meetings. Built-ins
  start enabled and app-scoped; a pack can be turned off or marked "Always".
  Settings → Dictionary → Context Packs. Pure resolver, unit-tested.
- Dictation now runs the **phonetic/fuzzy corrector** (shared with meetings)
  over dictated text, using the active packs + the user dictionary, with an
  NSSpellChecker ordinary-word gate (finance "cash" stays "cash").

## On "packs" vs Wispr Flow

Wispr Flow has **no** domain packs — it has "Context Awareness" (reads the
focused field + on-screen names + app category), a flat personal dictionary
with auto-learn, snippets, and per-app tone styles; transcription is cloud-only.
So our switchable local packs are a genuine differentiator. Wispr's best
*transferable, local-friendly* idea is **Context Awareness** — harvest the
on-screen proper nouns / focused-field text and feed them into biasing +
correction. That's the top dictation follow-up below.

## Backlog (prioritized, from the OSS + Wispr pass)

Highest value / lowest risk first:

1. **Smart punctuation at the caret** — merge inserted text into its
   surroundings: fix leading/trailing spacing, sentence-start capitalization,
   doubled punctuation; code/URL/`@`-aware. We already read the caret via
   `AppContextService`; port hyprnote's `join_transcript`/`fit_to_caret` (MIT).
   Replaces the current `.!?`+space hack. (VoiceInk `SmartPunctuation` is the
   behavioral spec, GPL — ideas only.)
2. **Paste-read verification + clipboard fallback** — detect when the target
   app didn't actually read the Cmd+V and surface "Copied to clipboard" instead
   of silently losing the dictation. (VoiceInk `PasteReadWatcher`, GPL — ideas.)
3. **Secure Event Input detection** — when a password field / Terminal secure
   entry is active, pause dictation + paste and warn, rather than firing
   keystrokes macOS drops. (Handy `secure_input.rs`, MIT — code reusable.)
4. **Context Awareness (Wispr's idea, local)** — harvest on-screen proper nouns
   and focused-field/selection text (we already read selection + window title)
   into the biasing + corrector vocabulary; match the insertion point's
   capitalization/punctuation. All via Accessibility, no cloud.
5. **Auto-learn from post-paste edits** — when the user fixes inserted text,
   learn the `(heard → written)` replacement (VoiceInk `CorrectionDiffEngine`,
   GPL — ideas; distinct from our recurrence-based learning).
6. **Hybrid tap/hold hotkey** — quick tap = toggle, hold = push-to-talk
   (VoiceInk, GPL — ideas).
7. **Model warm-up** on hotkey-down / app focus — prewarm SpeechAnalyzer +
   Foundation Models to cut first-word latency.
8. **Hallucination / protected-token cleanup** — strip `[...]`/`(...)`/`<tag>`
   ASR artifacts and protect camelCase/`iOS`/paths/emails from re-capitalization
   (merge into `TranscriptTidier`).
9. **Snippets** — voice-triggered local text expansion; **bulk pack/dictionary
   import-export** as shareable files.
10. **VAD endpointing** (Silero hysteresis, FluidAudio Apache) — auto-stop on
    silence, trim lead/tail silence; **min-speech-ratio gate** to reject a
    cough/keyboard burst before it hallucinates a word.

Meeting-side audio: **AEC** (hyprnote `aec`, MIT) feeding the system tap as the
far-end reference would stop speaker bleed into the mic track — biggest
remaining meeting-quality lever; high effort (bundle/convert 2 ONNX models).

Licenses: reuse code from MIT/Apache/BSD (Handy, hyprnote, FluidAudio, vexa,
whisper*); GPL/AGPL/proprietary (VoiceInk, epicenter, amurex, screenpipe) are
behavioral references only — reimplement clean.
