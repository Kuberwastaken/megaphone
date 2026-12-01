# Meeting notes — roadmap (beta)

Meeting notes ship **off by default** (Settings → Meetings). They work well for
a clean 1:1 but need work for long, multi-person, hybrid-room calls. This is the
plan, informed by the open-source tools we borrow from (meeting-transcriber,
FluidAudio, Muesli, anarlog/Hyprnote, Meetily).

## Known limits today

- **Speakers are only You / Them.** We capture two tracks (mic = you + anyone in
  your room; system audio = all remote people mixed). A single mixed stream fed
  to a single-speaker recognizer garbles overlapping speech, and we can't say
  *who* on the remote side is talking.
- **Transcript quality** drops with many overlapping speakers and on Bluetooth
  HFP mics (16 kHz mono). This is the ceiling of Apple's on-device
  `SpeechTranscriber`, not a config bug — there's no larger local model.
- **Notes** lean on Apple Foundation Models (~3B). We do the heavy lifting in the
  harness: rolling digest, deterministic cleanup, filler/hallucination filters,
  owner grounding. The small model still over-weights the start of long meetings
  and invents generic items when the audio is unclear.

## Diarization plan (who is speaking)

macOS 26 has **no** on-device speaker-diarization API, so this needs either a
bundled model or a UI signal. Phased, cheapest first:

1. **Remote names from the meeting UI (no model).** Google Meet exposes the
   active speaker in the DOM (anarlog's `meeting-speakers.js`: the speaking-ring
   CSS + `data-participant-*`), pollable ~200 ms, giving a named active-speaker
   stream to correlate with the "them" transcript by time overlap. Needs a small
   Chrome extension (Meet's `data-*`/ring are not in the macOS Accessibility
   tree). Zoom/Teams: read the roster once via Accessibility
   (meeting-transcriber `ParticipantReader`) for a name picker; live Zoom
   attribution isn't available from AX.
2. **In-room speakers (acoustic, mic track only).** No UI signal exists, so this
   must be acoustic: bundle an end-to-end CoreML diarizer — LS-EEND (≤10
   speakers) or Sortformer (≤4), ~100–200 MB, CPU+ANE — run on the mic track to
   split `M_0, M_1, …`. Gate it like Muesli (`SpeakerAttribution.localDiarization`):
   if only one voice has ≥5 s, keep the whole track as "You" — never manufacture
   speakers in a solo call. Name slots via a short enrollment or self-intros.
3. **Cross-session memory.** WeSpeaker 256-d centroids per enrolled person in a
   local `speakers.json` (meeting-transcriber `SpeakerMatcher`, ~0.40 threshold)
   so returning colleagues auto-name.

FluidAudio is Apache-2.0 and its models download/bundle freely, but it's
SPM-only, so a plain-`swiftc` build must bundle the `.mlmodelc` files and drive
them with the system CoreML framework directly (reimplementing its glue).

### Pure, testable building blocks (do these first, model-agnostic)

From meeting-transcriber `DiarizationProcess.swift` / Muesli `SpeakerAttribution.swift`:

- Overlap-based transcript↔speaker assignment (sum overlap per speaker; nearest
  within 2 s as fallback).
- Dual-track merge: `R_`/`M_` prefixing, mic-timeline shift, consecutive-speaker
  merge (2 s gap).
- The "is the room really multi-speaker" gate (≥5 s per voice, else collapse to
  one).
- Cosine-distance centroid assignment (thresholds ~0.65 assign / 0.45 update,
  EMA centroid, ≤50 FIFO) for when embeddings exist.
- UI active-speaker event → `[start, end, name]` interval reducer.

These let us build and unit-test the whole labeling/merge harness now and swap in
the embedding or UI source later.

## Notes quality backlog

- Map-reduce the final summary over evenly-sized transcript chunks (Yogurt's
  approach) for even coverage, instead of only the early-weighted rolling digest.
- Confidence-aware extraction: fewer items when `transcriptionConfidence` is low.
- Better action-item/decision grounding against the transcript.
