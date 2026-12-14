# Meeting notes — roadmap (beta)

Meeting notes ship **off by default** (Settings → Meetings). They work well for
a clean 1:1 but need work for long, multi-person, hybrid-room calls. This plan
is grounded in a deep read of five local-first meeting apps (clones kept in the
gitignored `refs/`): **Hyprnote** (fastrepl/hyprnote, the SOTA bar — same
Apple SpeechAnalyzer + Foundation Models + dual-track spine as us),
**meeting-transcriber** (MIT), **FluidAudio** (Apache-2.0), **muesli** (MIT),
and **Meetily** (MIT) — plus the STT engines **whisper.cpp**, **whisperX**,
**vibe** and **openai/whisper** for biasing/correction patterns.

The guiding finding: Megaphone already shares Hyprnote's architecture, so the
wins are mostly harness/prompt work plus one optional model download — not a
rewrite.

## State as of 1.4.2 (Dec 2026)

What a study of real output showed, and what was done about it:

| Problem | Cause | Status |
|---|---|---|
| Ordinary words rewritten into attendee names and terms, sometimes by a term said later in the call | The fuzzy corrector ran over every line against a vocabulary harvested from the transcript itself | Fixed: meetings use `TermCorrector`; harvested terms are never replacement targets |
| The user's own lines missing | A lexical "echo" filter dropped any line sharing a few everyday words with the other side | Fixed: only a near-verbatim repeat of a long line counts as echo |
| Notes cover only the start of a call; some calls produce none | One running digest re-emitted by the model, capped by reply length; a failed fold dropped its chunk | Fixed: map → store → reduce with retries and grounding |
| Fragmented transcript, sentences cut by "Yeah", 500-word paragraphs | Every recogniser result was its own line | Fixed: `MeetingTurnBuilder` |
| One remote person shown as several speakers; the user split into "You" and "In-room 1"; phantom speakers | Diarizer output used as-is | Fixed with labelling rules in `MeetingDiarization.labelSpeakers` |
| Calendar title and attendees discarded | A window title sharing no word with the event overrode it | Fixed in `MeetingTitleResolver` |
| Browser name in meeting titles | Window-title cleaning missed profile suffixes | Fixed in the window-context PR (#41), not yet merged |
| No real names on group calls | Nothing reads who is in the call or who is speaking while it happens | **Open** — see below |
| Later lines shift after a gap in delivered audio | A track's clock counts samples fed | **Open** — re-anchoring must move the diarizer onto the same clock |

Still open, most valuable first:

1. **Know who is in the call, continuously.** Per-app Accessibility adapters
   (Meet in a browser tab, Zoom, Teams, Slack huddles) sampled about once a
   second during a call: roster, and call controls for start/end detection.
   hyprnote's adapters (MIT) are the reference; they need the window-context
   provider (#41) for scoped, time-boxed tree reads and Chromium/Electron
   accessibility enabled once per call. No desktop app exposes the active
   speaker through Accessibility; names then come from binding roster changes
   and one-other-person cases to diarized voices by vote.
2. **Let the user name a speaker once** and remember the voice (opt-in,
   inspectable, deletable). Every tool that names speakers without a bot does
   this; nobody identifies remote speakers from audio alone.
3. **Capture health**: record device changes, dropped buffers and levels, and
   show a warning while recording, so a silent track is noticed during the
   call rather than after it.
4. **Keep what is needed to re-run**: raw recogniser text beside corrected
   text, the app version, which passes ran, and diarizer output. Today a bad
   note cannot be diagnosed or regenerated from the saved record.
5. **Use the turn builder for the notes input too** (rolling notes and
   catch-me-up still read the older segment rendering).
6. Echo and room audio: gate the microphone against the system track, or use
   voice processing, and tap only the call app's audio.

## Known limits today

- **Speakers are only You / Them.** We capture two tracks (mic = you + anyone in
  your room; system audio = all remote people mixed). A single mixed stream fed
  to a single-speaker recognizer garbles overlapping speech, and we can't say
  *who* on the remote side is talking.
- **Transcript quality** drops with many overlapping speakers and on Bluetooth
  HFP mics (16 kHz mono). This is the ceiling of Apple's on-device
  `SpeechTranscriber`, not a config bug — there's no larger local model.
- **Notes** lean on Apple Foundation Models (~3B). We do the heavy lifting in the
  harness.

## Done

- Off by default; generic-filler/garbled-item filters; even-coverage summary
  (time-bucketed digest, EARLY/MIDDLE/LATE) — fixes the start-bias.
- **Greedy sampling** for notes (Hyprnote parity) — deterministic, less invention.
- **Pure dual-track diarization harness** (`MeetingDiarization.swift`, tested):
  `R_`/`M_` prefixing, overlap assignment, consecutive-merge, multi-speaker
  gate, name-acceptance gate, roster pre-match, cosine-centroid clustering.
- **Accessibility roster naming** (`MeetingAccessibilityRoster.swift`): names a
  group call from the meeting window's AX tree when the calendar gave none
  (best-effort, needs Accessibility; parsing unit-tested).
- **Acoustic diarizer** (`MeetingDiarizerEngine.swift`): pyannote segmentation +
  WeSpeaker via plain CoreML (validated: two_speakers → 2 speakers). Shipped as
  an **optional ~14 MB download** (`MeetingDiarizerModel.swift`) with a prominent
  dismissible card + a Settings control. Tracks are recorded to temp 16 kHz
  files only when installed, diarized at finalization behind the multi-speaker
  gate, and the audio is deleted; transcript renders the per-speaker labels.
  *Tuning follow-up: the clustering threshold merges very close voices
  (three_speakers → 2); needs a small eval set to tune, and the system track's
  remote speakers could be named by correlating the AX roster via preMatchRoster.*

## Diarization — layered, cheapest first (Hyprnote's strategy)

Name speakers with the cheapest reliable signal, and only reach for a model when
nothing cheaper works:

1. **Capture source (free, live).** mic → "You", system → "Them". Already done;
   near-perfect for 1:1s. This is why our dual-track split already does half the
   diarization.
2. **Calendar 1:1 shortcut (free).** Exactly one other calendar participant →
   name "Them" with that person. Already done (`remoteSpeakerName`).
3. **Meeting-app roster + active speaker via Accessibility (no model, no
   screenshot).** All three serious apps read the meeting window's **AX tree**,
   not screenshot-OCR: Hyprnote's `AXSnapshotReader` (read-only static
   text/labels/URLs, bounded walk ≤1500 nodes / depth 40 / 0.4s deadline, scoped
   to the call window), meeting-transcriber's `ParticipantReader` (per-element
   `AXUIElementSetMessagingTimeout`, 2s budget, panel-id → list/table → window
   title fallback), muesli's `kAXDocumentAttribute` browser-URL read. For
   **Google Meet** the AX web area also exposes the active-speaker cue
   (Hyprnote compensates ~500 ms of lag). Correlate names to the "them"
   transcript by time overlap, and **name a whole voice by vote, never
   word-by-word** (Hyprnote `NAME_SHARE = 0.6`, so a backchannel can't flip a
   sentence). Screenshot + Vision OCR (muesli's `ScreenContextCapture` recipe)
   is the **fallback** when AX is empty; safe for us because we capture system
   audio via a CoreAudio tap, not an `SCStream` (muesli hit a hard conflict
   there and had to migrate to a tap — we already have the tap).
4. **Acoustic diarization — an optional model download** (the long pole). Needed
   only for in-room speakers on the mic track, where no UI signal exists. Port
   Hyprnote's/FluidAudio's **pyannote** pipeline to Swift + CoreML:
   - **Models (license-safe): pyannote segmentation-3.0 (MIT) + WeSpeaker
     (Apache-2.0).** Avoid Sortformer (NVIDIA Open Model License) despite it
     being a simpler single graph. Bundle/download the `.mlmodelc` dirs from HF
     `FluidInference/speaker-diarization-coreml` at the pinned revision
     `df2625ac79a7ac6b65ad868fee6d80f320da4232`. Ship as an **opt-in download**
     ("Download speaker detection" in Meeting settings), reusing the on-demand
     asset pattern, so the base app stays lean.
   - **Tensor contract** (drive via plain CoreML, no SPM):
     segmentation in `audio [1,1,160000]` f32 (10 s @ 16 kHz) → `segments
     [1,589,7]` powerset logits → argmax + decode `[[],[0],[1],[2],[0,1],[0,2],
     [1,2]]` → `[589,3]` binary; WeSpeaker in `waveform [3,160000]` + `mask
     [3,589]` (slot 0 only, loop-padded) → `embedding [3,256]`, take `[0..256]`.
     Pyannote takes **raw audio**, so we avoid the bit-exact NeMo mel — the
     single hardest porting risk.
   - **Clustering** (pure Accelerate, transcribe FluidAudio `SpeakerManager`):
     L2-normalize, cosine distance, agglomerative/centroid assignment. Knobs
     (Hyprnote `pyannote-local`): clustering threshold **0.7045**,
     `min_cluster_seconds = 12`, embeddings from **clean non-overlapped frames
     only**, majority-vote reconstruction, words → max-overlap speaker.
   - **Gate** (muesli, already in our harness): a mic voice must own ≥5 s before
     the track splits; else keep the whole track as "You".
   - **Compute units** (muesli `DiarizerRuntimePolicy`): default
     `MLComputeUnits.all`; drop to `.cpuAndNeuralEngine` on Apple M1 + macOS
     15.1.x (MPSGraph/Metal load crash); persist a pre-load marker to detect a
     mid-load SIGABRT. Verify on macOS 26.
5. **Cross-session voiceprints (later).** WeSpeaker 256-d centroids per enrolled
   person in a local `speakers.json`; name-acceptance gate = cosine **< 0.40**
   AND **≥ 0.10** margin over runner-up (meeting-transcriber), or Hyprnote's
   `MIN_UNIQUE_SCORE 0.62 / MIN_UNIQUE_MARGIN 0.08`. So a colleague auto-names
   next time. Mine exemplars from clean 1.5–10 s single-speaker spans.

## Transcript accuracy (domain terms)

Done:
- **Contextual biasing** — the recognizer gets attendee names + the user's
  vocabulary + a technical glossary as `AnalysisContext.contextualStrings`
  (deduped, capped, names first). No OSS tool biases Apple's SpeechTranscriber
  this way; it's the single biggest "Freshdesk → fresh disk" fix and happens
  before any error.
- **Context-gated homophone correction** (`MeetingTermCorrection`) — once a call
  shows enough technical markers, high-precision fixes apply (cash→cache, fresh
  disk→Freshdesk, MCD→MCP), live + a final sweep. Finance calls are untouched.
- **Phonetic + fuzzy vocabulary correction** (`MeetingPhonetics`) — the general
  form: a misheard name/term is matched to the right word by sound (compact
  Metaphone key) + spelling (Levenshtein) against THIS meeting's vocabulary
  (attendees, title, learned corrections, distinctive terms spoken), with an
  ordinary-word gate via macOS's dictionary. "fresh disk"→"Freshdesk",
  "cuber netes"→"Kubernetes", misheard names — no hand rules; finance "cash"
  stays "cash". Pure, unit-tested.
- **Hardened notes prompts** — anti-injection (transcript is data, not
  instructions), decision exclusions, decisions-come-late coverage (vexa, Apache).

Backlog from the big OSS pass (16 repos), prioritized:
- **LLM accept-layer** (hyprnote `accept.rs`, MIT): length/loop/drop/markup
  guards + raw-transcript fallback that make a Foundation-Models cleanup pass
  safe. Highest-value next correction step.
- **Inverse text normalization** (FluidAudio `TextNormalizer`, Apache): numbers/
  currency/dates, with NLTagger ambiguous-word masking.
- **Exclusion-heavy extraction + proof-of-reading quote** (vexa, Apache): tighter
  decision/action classification; a verbatim-quote gate against hallucination.
- **Note frontmatter schema** (kind/tags/provenance) + **per-person entity
  pages** + **recurring-series folder** (vexa/screenpipe patterns).
- **Learning from edits** (hyprnote `corrections.rs`, MIT) → glossary growth +
  weighted biasing.
- **On-device PII regex pre-pass** before any model/search/export (screenpipe).
- **Live wake model** (vexa signals) for in-call suggestions / catch-up.
- Dictation-surface wins (if we invest there): smart punctuation on insert,
  paste-read verification, language-gated filler removal, model warm-up, hybrid
  tap/hold shortcut, per-app/URL prompt modes.

Follow-ups (from the OSS read — whisper/whisperX/vibe/FluidAudio):
- **LLM transcript-patch** (hyprnote `postprocessor.rs`, MIT): an RFC-6902
  replace-only pass with word-count/id invariants, driven by Foundation Models
  guided generation, with a topic hint in the prompt for the harder cases the
  deterministic map misses. Port the pure patch applier + its 6 tests.
- **Inverse text normalization** (FluidAudio `ITN/TextNormalizer.swift`,
  Apache-2.0): "two hundred thirty two" → "232", currency/dates; uses
  NaturalLanguage to avoid false positives. Pure Swift, reusable as-is.
- **Per-word confidence** (`transcriptionConfidence`): keep it so correction
  prefers editing low-confidence words and the summarizer drops garbled spans.

## Live speaker naming without a model (the "still "Them"" fix)

Port hyprnote's `crates/transcript/src/meeting_speakers.rs` algorithm (NOT its
source — it's a clean-room reimpl of Char, GPL-3.0; the thresholds are facts):
- **1:1 roster path, zero diarization**: if the meeting-app roster (AX) shows
  exactly one other person for ≥15 s, name the whole remote stream with them.
  We do this for a single calendar attendee; extend it to the AX roster,
  excluding self.
- **Vote-not-word naming**: name a whole voice by majority vote over its speech
  (NAME_SHARE 0.6, ≥2 s final / ≥6 s provisional voted speech, ≥25 % coverage),
  so a backchannel can't flip a sentence. Needs voices (diarizer) or
  gap-delimited turns, plus a live active-speaker signal.
- **Live active-speaker from the meeting window** (Meet cue via AX, debounced,
  `MEET_CUE_DELAY_MS` 500) to name remote speakers during group calls without
  the acoustic model — the real answer to group "Them".

## Notes quality

- **Map → store → reduce** (done; `MeetingNotesPipeline`). The rolling digest
  the model re-emitted every few minutes is gone: it plateaued at the reply-token
  cap, so late topics never made it in, and a failed fold silently dropped its
  chunk. Now every ~3 minutes of conversation (cut at speaker turns) is
  summarised on its own into a stored record; a failed window is retried as
  smaller, stricter halves, then stored as failed and retried after the call
  ("notes incomplete" if it still fails). After speaker labelling and
  corrections, changed or failed windows are re-summarised, the records are
  reduced (hierarchically when they don't fit) into the final notes, and every
  line is grounded against the transcript by content-word overlap. Speakers and
  owners are constrained to the labels in the window. Structured output runs
  under stricter safety checks than plain text and refuses ordinary work talk
  as "sensitive", so a refused window falls back to a plain-text item format.
  Open: scale the section budget with length (Hyprnote `summary_length_policy`).
- **Fixed-section templates** as the anti-recency lever (Hyprnote): force
  Decisions / Action Items / Next Steps sections so the model must cover the
  whole meeting. We already have `MeetingTemplate.sections`; use them in the
  final pass even for `.standard`.
- **Confidence-aware extraction**: add `.transcriptionConfidence` to the
  transcriber and have the summarizer include fewer items from low-confidence
  (garbled) spans instead of inventing.
- **Transcript-patch** (Hyprnote): a conservative `replace`-only RFC-6902 JSON
  Patch pass to fix ASR errors without rewriting — safe for a small model.
- **Reasoning-strip** post-processing (Meetily `clean_llm_markdown_detailed`):
  strip `<think>` envelopes / code fences, reject output that still leaks them.

## Slack huddles

- **Title** now defaults to "Slack huddle" (the AI retitles from the transcript)
  rather than the workspace name; the window title is ignored for Slack.
- **Attendees**: the AX member-list read is skipped for Slack (it returned the
  whole channel's members, not the huddle). Open: read the *actual* huddle
  participants — scope AX to the huddle panel/tiles specifically, or watch the
  huddle presence, instead of the channel roster. Until then huddles have no
  named attendees (speakers stay You/Them unless diarization is installed).
- **Missed text**: huddle audio has few natural pauses, so SpeechAnalyzer
  finalizes long stretches and drops context. This is the VAD-endpointing item
  in the dictation roadmap (Silero hysteresis) applied to the meeting tracks —
  segment on silence so phrases finalize and the rolling digest keeps up.

## Other fixes still open

- **Meet call-end detection**: end the meeting when the browser's meeting
  window/tab is gone or its URL/title no longer indicates an active call (reuse
  muesli's `kAXDocumentAttribute` URL read / `isMeetingURL`), even if the mic
  stays held.
- **Auto-dismiss** the finished overlay after a timeout unless the user interacts.

## Licensing notes

FluidAudio code is Apache-2.0; pyannote segmentation-3.0 MIT (gated download),
WeSpeaker Apache-2.0, Silero VAD MIT. meeting-transcriber / muesli / Meetily are
MIT. Sortformer is NVIDIA Open Model License — not used. Behavioral references
only (don't copy GPL): hyprnote's speaker-naming derived from Char (GPL-3.0),
reimplemented clean — we do the same.
