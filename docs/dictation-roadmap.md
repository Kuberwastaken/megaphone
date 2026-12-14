# Dictation — roadmap

Megaphone's core surface is on-device dictation that inserts text into the
focused app. This tracks the accuracy/UX work there, informed by the same
16-repo pass as the meeting notes (clones in gitignored `refs/`).

## Done

- **Context packs** (`Sources/ContextPack.swift`, `ContextPackStore.swift`):
  switchable domain vocabularies that auto-select by the frontmost app / browser
  URL and feed the recognizer's contextual biasing and the term corrector.
  Built-ins start enabled and app-scoped; a pack can be turned off or marked
  "Always". Settings → Dictionary → Context Packs.
- **`TermCorrector`** (`Sources/TermCorrector.swift`) replaced the meeting
  phonetic corrector for dictation after it rewrote correctly spoken words
  (#23). It abstains by default; see the file header for the exact rules.
  Design decisions worth keeping:
  - **Hints vs targets.** Words the app learned by itself only bias the
    recognizer. Text is rewritten only toward terms the user added and the
    active packs. Every shipping tool draws this line (Wispr Flow, Superwhisper,
    VoiceInk).
  - **A mishearing sounds like the term.** A single word is replaced only when
    it sounds the same as a term and is spelled close to it; a similar
    spelling alone is a different word.
  - **Everyday words are exact-only.** A shipped lowercase everyday word is
    never joined or guessed toward; two real words join only into a term the
    user added.
  - **The spell checker needs care.** It flags a short phrase whole when it
    cannot identify the language, and with no language pinned it accepts a
    single word from any language the Mac is set up for. Flagged phrases are
    re-asked word by word with the dictation language pinned.
- **Exact mode is exact**; the user's Exact Corrections run once, before the
  automatic fix.
- **Smart cleanup budget** (`Sources/SmartCleanupBudget.swift`): the wait for
  the on-device model is sized to the passage and the model's measured speed;
  a passage it cannot finish in time is skipped up front instead of waited on
  and abandoned. Falling back to basic cleanup is not shown as a failure.
- **Fillers** are removed deterministically before the model sees the text, so
  they are gone in every non-Exact mode.
- **Dictionary learner hygiene**: learns from the raw transcript, ignores
  pause-capitals, contractions, interjections and everyday words; a one-time
  cleanup of previously learned junk.
- **Wake phrase** must actually contain the product's name; ordinary sentences
  are no longer swallowed as commands.
- **Accidental taps** (under ~0.6 s, nothing heard) leave no history entry.
- **Optimised builds**: the app is compiled with `-O`.

## On "packs" vs Wispr Flow

Wispr Flow has **no** domain packs — it has "Context Awareness" (reads the
focused field + on-screen names + app category), a flat personal dictionary
with auto-learn, snippets, and per-app tone styles; transcription is cloud-only.
So our switchable local packs are a genuine differentiator. Wispr's best
*transferable, local-friendly* idea is **Context Awareness** — harvest the
on-screen proper nouns / focused-field text and feed them into biasing +
correction. That's the top dictation follow-up below.

## How the leading tools behave (study, Dec 2026)

Sources are the products' own docs unless noted.

- **Dictionary.** Wispr Flow: dictionary words steer recognition and "cannot
  force capitals"; only an entry with *Correct a misspelling* enabled rewrites
  text. Superwhisper and VoiceInk keep vocabulary and replacements separate
  the same way. Wispr sends at most 200 entries per list; Superwhisper warns
  that too many words cause hallucinations.
- **Auto-learn.** VoiceInk learns only from the user's own edit made within
  about a minute, asks "Learn this correction?", and never re-suggests a
  dismissed one. hyprnote (MIT, `dictation-core/corrections.rs`) and muesli
  (MIT, `DictationCorrectionMonitor.swift`) diff the field after the paste.
- **Replacement matching.** Whole words, case-insensitive, longest phrase
  first, "n't" contractions left alone, possessives corrected (Wispr).
- **Fitting the cursor.** Lowercase the first word mid-sentence except "I",
  ALL-CAPS and proper nouns; add a leading space only when needed; drop the
  dictation's final stop when the text after the cursor continues the
  sentence (Wispr). hyprnote's `fit_to_caret` (MIT) is the best open
  implementation.
- **Final period by style.** Formal keeps it, casual drops it; only the period
  is ever dropped, never "?" or "!" (Wispr).
- **Spoken commands without a model.** "new line", "new paragraph", spoken
  punctuation; talking *about* a mark ("remove the comma") leaves the words
  (Wispr, Apple).
- **Backtrack.** Cues such as "actually", "scratch that", "I mean"; a cue alone
  is not enough, there must be a real replacement; when ambiguous keep both
  (Wispr).
- **Paste failure.** Keep the text on the clipboard and say so (Superwhisper);
  a "paste last transcript" hotkey (Wispr). Handy (MIT, `paste_tx`) counts
  only pasteboard reads after the Cmd+V as receipts.
- **Accidental taps.** Releasing within 0.5 s cancels; recordings under 0.5 s
  are discarded (Wispr).
- **Latency.** Wispr budgets 700 ms from end of speech to text and shows no
  live transcript.
- **What users complain about** in these tools: dictionary terms forced into
  text that was not said; dropped negations ("not", "never") in AI cleanup;
  over-editing; the model answering the dictation instead of transcribing it.

### Telling an AI tool the prompt was spoken

Claude Code and Codex each record this in their own client protocol —
`text_not_typed` in Claude Code, `used_dictation` (sent as
`codex_app_used_dictation`) in Codex, where it is removed from the request and
used for analytics (`codex-rs/core/src/session/turn_input.rs`). Both are
fields their own host sets; nothing that arrives through the prompt box can
set them, in a terminal or on the web. Their voice-CALL modes do tell the
model about transcription errors, but through messages injected by the
harness, and with semantics that do not fit a dictated prompt (Claude's call
record is explicitly "not user input"; Codex's describes an intermediary).
Megaphone therefore writes the vendor's own flag name at the end of the
prompt text (`Sources/PromptOriginFlag.swift`), only on surfaces identified
with certainty.

## Backlog (prioritized)

Highest value / lowest risk first:

1. **Clean while speaking** — send completed sentences to the on-device model
   during recording so long dictations get Smart cleanup with almost no wait
   on release. (In progress.)
2. **Fit the insertion point** — port hyprnote's `fit_to_caret` /
   `join_transcript` (MIT): leading/trailing spacing, sentence-start
   capitalization, doubled punctuation; code/URL/`@`-aware.
3. **Paste-read verification + clipboard fallback** — detect when the target
   app did not read the paste and say "Copied to clipboard" rather than losing
   the dictation.
4. **Secure input detection** — when a password field or secure terminal entry
   is active, do not paste, and say why.
5. **Suggest, don't apply** — when a word is close to a Dictionary term but the
   corrector abstains, offer "add this as a correction?" instead of guessing.
6. **Learn from post-paste edits** — when the user fixes inserted text, propose
   the `(heard → written)` rule (hyprnote / muesli, MIT).
7. **Spoken formatting commands** — "new line", "new paragraph", deterministic,
   only when the phrase stands alone between pauses.
8. **Recognizer confidence** — request per-word confidence and leave
   high-confidence words alone (FluidAudio's ≥0.99 rule, Apache).
9. **On-screen context** — harvest proper nouns from the focused field and
   window into the recognizer's hints (Wispr's "Context Awareness"), locally.
10. **Hybrid tap/hold hotkey**; **model warm-up** on hotkey-down.
11. **Hallucination filter** — drop phantom phrases produced on silence and
    bracketed cue labels (muesli / vexa lists, MIT / Apache); a minimum
    voiced-audio gate before transcribing.
12. **Snippets** and **bulk pack/dictionary import-export**.

Meeting-side audio: **AEC** (hyprnote `aec`, MIT) feeding the system tap as the
far-end reference would stop speaker bleed into the mic track — biggest
remaining meeting-quality lever; high effort (bundle/convert 2 ONNX models).

Licenses: reuse code from MIT/Apache/BSD (Handy, hyprnote, FluidAudio, vexa,
whisper*); GPL/AGPL/proprietary (VoiceInk, epicenter, amurex, screenpipe) are
behavioral references only — reimplement clean.
