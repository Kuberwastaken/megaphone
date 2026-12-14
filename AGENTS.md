# Working on Megaphone

Orientation for anyone — human or agent — picking this repository up cold.
Read this file, the top section of `CHANGELOG.md`, and run `gh pr list`; that
is enough to know where things stand.

## What this is

Megaphone is an on-device macOS app (Swift, macOS 26, no Xcode project — plain
`swiftc` through the `Makefile`). Two surfaces:

- **Dictation.** Hold a hotkey, speak, release; the transcript is cleaned and
  pasted into the focused app. This is the core product and what most people
  use every day.
- **Meeting notes (beta, off by default).** Records the microphone and system
  audio as two tracks, transcribes both, labels speakers and writes notes.

Everything runs locally: Apple `SpeechAnalyzer` for recognition, Apple
Foundation Models (~3B, ~4k context) for optional cleanup and notes. No cloud,
no accounts. Small optional model downloads are acceptable; large or
non-native ones are not.

## Commands

```bash
make test                                   # unit tests (custom runner, ~1 min cold)
swiftc -typecheck -parse-as-library -sdk "$(xcrun --show-sdk-path)" \
  -target arm64-apple-macosx26.0 $(find Sources -name '*.swift' -type f | LC_ALL=C sort)
                                            # full-app type-check (~20 s)
make ARCH=arm64 APP_NAME="Megaphone Dev" BUNDLE_ID=studio.kuber.megaphone.dev CODESIGN_IDENTITY=-
                                            # optimised Dev build (~1 min) → build/Megaphone Dev.app
make OPTIMIZATION=-Onone ...                # debug build
```

`make test` compiles only the pure sources listed in `TEST_APP_SOURCES` in the
`Makefile` (one per line) plus every file under `Tests/`. `AppState`, views and
anything needing AppKit UI are **not** in the test target, so the type-check is
the only automatic cover for them. Both checks must pass before any commit.

Tests are plain Swift, no XCTest: each suite is `enum XTests { static func
run() }`, registered with one line in `AppContextServiceTests.main()`
(`Tests/AppContextServiceTests.swift`). A new pure source file the tests need
is appended to `TEST_APP_SOURCES`.

Releases follow `.agents/skills/megaphone-release/SKILL.md`: bump both version
keys in `Info.plist`, write the `CHANGELOG.md` section, commit
`Prepare vX.Y.Z release`, push `main`, push tag `vX.Y.Z`. The tag builds and
publishes the DMG; every push to `main` refreshes the `dev` prerelease.

## Rules

- **Test first.** Write the failing test, watch it fail for the right reason,
  then implement. Bugs get a reproducing test before the fix.
- **Never merge without verifying the merged result.** Type-check and
  `make test` on the branch merged onto current `main`, not on the branch
  alone. A merge that skipped the type-check has broken `main` before.
- **Small, sequential commits** with conventional messages that explain why.
  Pull requests are merged with merge commits, never squashed. No co-author
  trailers, "generated with" lines or session links anywhere.
- **Do not edit `CHANGELOG.md` in feature PRs.** Put a "Changelog" section in
  the PR body; the release prep writes the file.
- **This repository is public.** No real people's names, employers, internal
  project names, real window titles, or content from anyone's dictations or
  meetings in code, tests, comments, commits or PR text. Use invented examples
  ("Priya", "Sam", "Acme"). Never describe where an evaluation corpus came
  from.
- **No audio out loud, no fake call apps.** Never play audio through the
  speakers or start a process named like a call app while testing: a running
  copy of the app will capture it into real notes. Feed files or text into
  code instead.
- **Reference code** lives in the gitignored `refs/`. Reuse code only from
  MIT/Apache/BSD projects and attribute it in `THIRD_PARTY_NOTICES.md`;
  GPL/AGPL/proprietary projects are for ideas only.
- **Parallel work uses separate git worktrees**, one per branch, each with its
  own scratch directory. Agents sharing a scratch directory have overwritten
  each other's files.
- **Risky changes get an independent review** that tries to break them with
  real inputs before they merge. Reviews of the term corrector, the streaming
  cleanup, the window context service, the spoken-prompt flag and the capture
  clock each found defects the tests had missed, most of them in the first
  version of a fix.

## Design principles

- **Never change a word the user said correctly.** This outranks fixing a
  mishearing. When unsure, leave the text alone.
- **Hints versus targets.** Words the app learned by itself only bias the
  recogniser. Text is rewritten only toward terms the user added and the
  active context packs. See `Sources/TermCorrector.swift` (its header states
  every rule) and `docs/dictation-roadmap.md`.
- **Do not make people wait for nothing.** Decide up front whether the model
  can finish in time (`Sources/SmartCleanupBudget.swift`); falling back to
  basic cleanup is not an error.
- **An honest gap beats a guess**: "Speaker 2" over a wrong name, an empty
  section over filler, "notes incomplete" over silence.
- **Interface.** Liquid Glass throughout: translucent windows, the app's own
  glass tiles (`Sources/LiquidGlass.swift`), neutral colours, no accent blue.
  Anything clickable is a white capsule with dark text — grey buttons read as
  disabled. Green means success, orange means warning, nothing else is
  coloured. Review interface work from screenshots of **every** screen before
  calling it done; the Dev build accepts `-debug_setup_start_step <n>` to open
  a given onboarding step without granting permissions.

## Map

**Dictation** — `AppState.processTranscript` in `Sources/AppState.swift`:

1. Recognition: `SpeechAnalyzerStreamingSession` (`SpeechAnalyzerService.swift`),
   biased by `speechRecognitionVocabulary` (user terms → active packs → learned).
2. Spoken commands, wake phrase (`WakePhraseMatcher.swift`), voice macros.
3. Pause-punctuation restraint (`TranscriptTidier.restrainPunctuation`).
4. Exact mode stops here after the user's Exact Corrections.
5. Tidy: fillers, stutters, Exact Corrections once (`TranscriptTidier`).
6. Term fix: pack aliases, then `TermCorrector` (`correctMisheardTerms`), with
   spell-check lookups through `SpellCheckLookup.swift`.
7. Smart mode: budget decision, model cleanup, validation
   (`AppleFoundationModelsPostProcessor.swift`); any failure pastes step 6.
   On a long dictation the finished sentences have already been cleaned
   while the user spoke (`StreamingSmartCleanup.swift`), so only the tail is
   cleaned here.
8. Paste, clipboard restore, history (`PipelineHistoryStore.swift`),
   dictionary learning from the raw transcript (`DictionaryStore.swift`).

What is on screen — app, window, page URL, terminal jobs, selection, text
before the caret — comes from `WindowContextProvider` (`Sources/WindowContext/`)
as a `WindowContextSnapshot`; nothing else calls Accessibility directly. The
pure pieces (`AccessibilityCapture`, `WindowContextEngine`, `PromptSurface`,
`CaretText`) are tested against a fake backend.

Context packs: `ContextPack.swift`, `ContextPackStore.swift` (built-in pack
contents always come from the catalog; only on/off state is saved).

**Meetings** — `Sources/Meetings/`:

- Capture: `MeetingMicrophoneCapture`, `SystemAudioTap`, `MeetingTranscriptionTrack`.
- Text: `MeetingTranscriptLogic` (cleanup, corrections via `TermCorrector`),
  `MeetingTurnBuilder` (readable turns; all human-facing transcript goes
  through `MeetingTranscript.readable`).
- Speakers: `MeetingDiarizerEngine` (optional CoreML models),
  `MeetingDiarization.labelSpeakers` (all labelling rules, pure).
- Title and attendees: `MeetingCalendar`, `MeetingTitleResolver`,
  `MeetingAccessibilityRoster`, `MeetingWindowTitle`.
- Notes: map → store → reduce — `MeetingNoteWindows` (windowing),
  `MeetingNotesPipeline` (per-window records, retries, reduce),
  `MeetingNoteGrounding` (every line checked against the transcript),
  `MeetingSummarizer` (model calls); orchestration in `MeetingRecorder`.
  See `docs/meeting-notes-roadmap.md`.

## Things that cost time to learn

- **`NSSpellChecker`.** Unable to identify the language of a short text, it
  flags the whole phrase as one range. Asked about a single word with no
  language, it accepts a word from any language the Mac is set up for.
  Checking a newline-joined list flags multi-word entries whole. Always go
  through `SpellCheckLookup`: one pass over the text, phrases re-asked word by
  word with the language pinned, vocabulary checked one term at a time.
- **Foundation Models.** `@Generable` is unavailable with this toolchain; use
  `DynamicGenerationSchema`. The model copies example content from prompts
  into its output, so prompts carry instructions only. Structured output is
  refused as "sensitive" more readily than plain text. On a long passage it
  can return only part of the input — the validator checks word coverage.
  Sessions keep their transcript; never reuse one across requests. Repeated
  failures from a command-line harness can get throttled for many minutes.
- **`MeetingDiarizerModel` declares a nested type named `Bundle`.** Inside it,
  write `Foundation.Bundle`.
- **`liquidGlassBackdrop()` and safe areas.** The backdrop draws tiles in the
  coordinate space of the view it is applied to. In a full-size-content
  window the content must ignore the safe area too, or every tile is drawn a
  title-bar's height away from its content.
- **Accessibility reads block.** The default per-call timeout is about six
  seconds; an unresponsive frontmost app can freeze the caller. Keep them off
  the main thread and set timeouts.
- **Unoptimised Swift is several times slower** on the string-heavy pipeline;
  the app ships `-O`.
- **Transcript timing.** A meeting track is timed by capture time through
  `MeetingTrackClock`, falling back to "first buffer plus samples fed" when
  buffers carry no host time. The diarizer reads the contiguous recorded
  file, so its turns are re-timed onto the same clock (`retimed(by:)`);
  change one without the other and speaker labels land on the wrong lines.

## Where things stand

**1.4.3** (2026-12-14) is the current release. `CHANGELOG.md` has the full
list; the pieces a newcomer should know by name:

- **Window context service** (`Sources/WindowContext/`). One provider for the
  frontmost app, window title, browser URL, terminal foreground jobs and the
  text around the caret, read off the main thread with timeouts. Everything
  that used to make its own Accessibility calls reads a
  `WindowContextSnapshot` instead. `PromptSurface` answers "is this, with
  certainty, a Claude or OpenAI prompt box". With Edit mode on, a selection
  that could not be read in time is decided at stop (`EditSelectionDecision`)
  and falls back to plain dictation.
- **Streaming Smart cleanup** (`StreamingSmartCleanup.swift`). Finished
  sentences are cleaned while the user is still speaking. Kill switch:
  `defaults write <bundle id> streaming_smart_cleanup_enabled -bool NO`.
- **Spoken-prompt flag** (`PromptOriginFlag.swift`). A cleaned dictation
  pasted into a Claude or ChatGPT/Codex prompt box ends with the vendor's own
  flag for spoken input, once per prompt. Decided with the owner: the
  vendors' own flag names, no product branding in the text, never write to
  users' agent configuration files, and a miss is always preferred to a flag
  in the wrong place. Where it goes is judged from a reading taken at the
  moment of the paste; the flag exists only in the pasted text and its
  history entry. The file's header and PR #48 list the known limits.
- **Meetings capture clock** (`MeetingTrackClock`). Transcript lines and
  speaker labels are timed by capture time, so a gap in the audio no longer
  shifts later lines. See "Transcript timing".

Not yet confirmed by a person using the released app, and the first places
to look if something is reported:

- The spoken-prompt flag on the web and in the desktop apps depends on the
  browser reporting the prompt box as `AXTextArea` with the site's label
  ("Write your prompt to Claude", "Ask ChatGPT") as its description. The
  labels were read from the live pages and Chrome was seen to report
  `aria-label` as the description, but the prompt box itself was not
  observed through Accessibility. If it differs the flag never appears there
  (it cannot appear in the wrong place).
- Streaming cleanup and the capture clock were run end to end with the real
  recogniser from recorded audio, not from a live microphone or call. The
  capture clock has not seen real host times across a device switch.
- Edit mode against a slow or unresponsive app.

Open: the backlogs in `docs/dictation-roadmap.md` and
`docs/meeting-notes-roadmap.md`. The largest unbuilt item is real speaker
names on group calls, by reading each call app's participant list through
the window context service.
