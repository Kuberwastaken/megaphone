# Changelog

All notable changes to Megaphone are documented here. Megaphone is a fork
of [FreeFlow](https://github.com/zachlatta/freeflow); entries below 1.0.0
are inherited FreeFlow history.

This project uses semantic versioning for public releases. Use `MAJOR.MINOR.PATCH`, where:

- `MAJOR` changes include breaking behavior or major compatibility changes.
- `MINOR` changes add user-visible features and improvements.
- `PATCH` changes fix bugs, polish existing behavior, or make small internal improvements.

## [1.4.3] - 2026-12-14

Long dictations get Smart cleanup without the wait, Megaphone stops freezing when the app in front does, and prompts dictated to AI tools say they were spoken.

### Added

- **Smart cleanup while you speak.** On a long dictation, finished sentences are cleaned while you are still talking, so only the last sentence or two is left when you let go. Long passages that used to fall back to basic cleanup now get Smart cleanup with almost no wait. The Run Log says how many parts were cleaned while you spoke and how long release took.
- **Prompts dictated into Claude or ChatGPT/Codex are marked as spoken.** A dictation pasted into a Claude or ChatGPT prompt box — Claude Code or Codex in a terminal, their desktop apps, their chat sites — ends with the tool's own flag for spoken input (`{"text_not_typed":true}` for Claude, `{"codex_app_used_dictation":"true"}` for ChatGPT and Codex), once per prompt, so the model reads an odd word as a possible mishearing instead of taking it literally. It is added only where Megaphone can tell the text is going into that tool's prompt, checked at the moment of the paste, and never in Exact mode. The flag is not kept on your clipboard or in Paste Again. On by default; turn it off in Settings → General → AI Prompts.
- **On-Screen Context is its own setting** (Settings → General), no longer tied to "Hey Megaphone". The Meetings tab says when it is off or when Megaphone cannot read the call window, since meeting titles and attendee names depend on it.
- **Write notes for transcript-only meetings.** A meeting that was saved with a transcript but no notes has a "Write Notes" button, in the list and on the meeting page.

### Fixed

- **Megaphone no longer freezes for seconds when the app you dictate into stops responding.** Reading the window, selection and text around the cursor now happens off the main thread and gives up after a fraction of a second.
- **Smart cleanup can no longer add text you never said.** On long dictations the model sometimes answered a question in the dictation or elaborated on it, and the result was accepted. Such results are now rejected and your own words are pasted.
- **Output Language works again on long dictations.** Since 1.4.2, a dictation of more than a couple of sentences with an Output Language set was pasted untranslated.
- **Context packs tied to a website turn on in the browser.** A pack for an issue tracker or a design tool now applies when you dictate into that site in Chrome, Safari, Edge, Brave or Arc.
- **Meetings: timestamps stay right after a microphone switch or an audio dropout.** Every later line of that side of the call used to be stamped early by the length of the gap, out of order with the other side, and speaker labels with it.
- **Meetings: notes recorded from a browser call no longer get the browser or profile name in their title.**
- **Meetings: the selected row's highlight follows the card's rounded corners.**
- **Onboarding keeps its dark glass look when the Mac is in light mode.**

## [1.4.2] - 2026-12-14

A reliability release for dictation, with a first round of fixes for meeting notes.

### Fixed

- **Dictation no longer rewrites words you said correctly.** 1.4.1 started running a fuzzy vocabulary matcher over every dictation, and it swapped ordinary words for terms that merely looked or sounded similar: "my" → "Ma", "use" → "USA", "would" → "Could", "couldn't" → "Could't", "throughout" → "throughput". It is replaced by a matcher that leaves text alone unless it is clearly one of your terms. A correctly spelled word is never changed; contractions, names the spell checker knows, URLs, emails, paths and other code-like text are never touched; nothing is matched across punctuation; a word must sound like a term, not just look like it; and when two terms fit about equally well it does nothing rather than guess. ([#23](https://github.com/kuberwastaken/megaphone/issues/23))
- **Words Megaphone learned by itself are never used as replacements.** Automatically learned words only help the recogniser hear you. Text is rewritten only toward words you added to your Dictionary yourself and the context packs active for the app you are in.
- **Exact mode is exact again.** It applies your own Exact Corrections and nothing else.
- **Your Exact Corrections run once, before the automatic term fix.** A rule you wrote can no longer be pre-empted, and a rule whose replacement contains what was heard ("Rao → Priya Rao") is no longer applied twice.
- **Long dictations no longer spin, show a failure mark, and then paste anyway.** Smart cleanup had a fixed time limit, so every long passage waited out the limit and fell back. The wait is now sized to the passage and to how fast the model is running on your Mac; a passage it cannot finish in time is pasted straight away with basic cleanup, and falling back is no longer shown as a failure.
- **Smart cleanup can no longer silently drop part of a long dictation.** If the model returns only part of what you said, or a summary, the result is rejected and the full text is pasted.
- **Filler words are always removed** outside Exact mode. They used to survive whenever Smart cleanup succeeded. Removing one no longer damages the punctuation or capitalisation around it.
- **Ordinary sentences are no longer swallowed as "Hey Megaphone" commands.** "Hey, make a form for the signup page" is a dictation, not a command.
- **Dictations that begin "I can't…", "Here's…" or "Sure," are no longer rejected** as if the model had replied instead of transcribing.
- **The Dictionary no longer learns junk.** Words capitalised only because they followed a pause ("Could", "Write"), contractions ("I'm"), interjections and words with trailing punctuation ("API.") were being learned. Learning now reads what you actually said rather than the app's own corrected text, and existing learned junk is cleaned up once on first launch. Words you added or starred are never touched.
- **Accidental taps of the hotkey no longer fill the Run Log** with empty entries.
- **Meetings: ordinary words are no longer rewritten into attendee names or terms.** "I mean" could become "I" plus an attendee's name, "as" could become "AWS", and "we'll" could be mangled by a term said elsewhere in the call. Meetings now use the same conservative matcher as dictation, and words harvested from the transcript are never used as replacements.
- **Meetings: your own lines are no longer deleted as "echo".** A reply that shared a few everyday words with what the other side had just said was dropped. Only a near-verbatim repeat of a long line is now treated as echo.
- **Meetings: repeated words are no longer collapsed across sentences or in numbers** ("We shipped it. It works", "five five two zero").
- **Meetings: speaker labels.** On a call with one other person every far-side line is that person rather than "Speaker 1, 2, 3"; your own voice is no longer split into "You" and "In-room 1"; speakers with only a few words are merged into their neighbours; a label no longer flips mid-sentence.
- **Meetings: notes cover the whole call.** Notes used to be rebuilt from a single running summary that stopped growing after a few minutes, so long calls were summarised from their opening and some calls produced no notes at all. Each stretch of the call is now summarised on its own and stored, a stretch that fails is retried instead of skipped, and the final notes are assembled after speaker labels and corrections are applied. Every decision, task and question is checked against the transcript and dropped if nothing supports it; tasks keep the speaker who took them on; and when part of a call could not be summarised the note says so.
- **Meetings: the transcript reads as turns.** One- and two-word fragments are folded into the sentence they belong to, an acknowledgement no longer cuts the other person's sentence in half, pure noise ("Mm") is hidden, and long monologues are split into paragraphs with their own timestamps.
- **Meetings: calendar details are kept** when the call window's title does not match the event, instead of saving the meeting with no attendees and a raw window title.
- **The speaker-detection model download identifies itself as Megaphone.**

### Improved

- **Split and mis-cased terms are joined up.** "git hub" → "GitHub", "github" → "GitHub", "fine tuning" → "fine-tuning", "check points" → "checkpoints".
- **Heard-as aliases in context packs.** Mishearings that are themselves real words can now be fixed where they are unambiguous: in a terminal or editor, "cloud code" → "Claude Code".
- **Your own Dictionary words come first when the recogniser's hint list is full**, followed by the active context packs taking turns; learned words keep a share. Accepting a suggestion makes it your own word.
- **Context pack updates reach everyone.** Built-in packs used to freeze at the version you had when you first changed a pack setting.
- **Faster.** The app is now built with compiler optimisation; the term fix checks spelling once per dictation instead of once per word and no longer runs on the main thread.

### Added

- **Onboarding in Liquid Glass.** The setup window is translucent with glass tiles, clear white buttons, a single progress track and no accent colours.
- **Larger and new context packs**: Software & Engineering and AI & ML are much broader, and DevOps & Cloud, Data & Analytics and Marketing & Growth are new. Settings shows how many terms each pack carries.
- **Fix misheard terms in dictation** (Settings → Dictionary → Context Packs) turns the automatic term fix off if you would rather not have it.

## [1.4.1] - 2026-12-02

### Added

- **Context packs for dictation.** Switchable domain word sets — Software, AI & ML, Product, Design, Finance, Medical, Legal, Sales, Academia — that turn on automatically by the app you're dictating into (the software and AI packs in your editor or terminal, Design in Figma). So jargon like "cache", "Kubernetes", "Hugging Face" or "DeepSeek" comes out right everywhere you dictate, not just in meetings, and it's corrected against the right vocabulary rather than a hand-written list. Manage them in Settings → Dictionary → Context Packs. Entirely on-device.

### Fixed

- **Slack huddles** no longer take the workspace name as the title ("Slack huddle" stands until the notes are written), and no longer attach the dozen-plus people from the open channel's member list as attendees.
- **Cleaner meeting transcripts and notes.** Backchannel grunts ("mm", "mhm") are dropped so the real conversation reads clearly; the recogniser is biased toward common AI/ML names (Hugging Face, DeepSeek, Sarvam, Qwen, Llama…) so they stop getting mangled; and generic filler follow-ups, garbled run-on action items, and decisions that just repeat an action item are filtered out — along with summaries that used to list their own section names.

## [1.4.0] - 2026-12-02

### Added

- **Speaker detection for meetings (optional, on-device).** Turns a group call from one wall of "Them" into named speakers. It's an opt-in ~14 MB download — tap **Tell who's speaking** in the Meetings tab, or Settings → Speaker detection — and it runs entirely on your Mac. Your side stays "You", people in your room become "In-room 1/2…", and remote people get real names when your calendar or the call window knows them. Nothing is uploaded, and it stays off until you choose to download it.

### Changed

- **Much sharper transcripts, especially on technical calls.** Megaphone now leans the recogniser toward the names and terms your meeting is about, and repairs the ones it still mishears by matching them to that meeting's own vocabulary — so "fresh disk" becomes "Freshdesk" and "cuber netes" becomes "Kubernetes" with no setup, while an everyday word like "cash" is left alone unless the call is clearly about caching. Filler words, stutters, and "[inaudible]" noise are cleaned out on the fly.
- **Better, less repetitive notes.** Summaries now cover the whole meeting instead of leaning on how it opened, the notes read more faithfully (less invented detail), and the model treats the transcript as content to summarise, never as instructions.
- **Real names in one-on-ones and group calls**, drawn from your calendar and, when needed, the on-screen participant list.
- **Richer notes files** — each meeting's Markdown now records its kind, template, tags, and which on-device model wrote it, so your own scripts and agents can work with the folder.

### Fixed

- Generic filler action items and follow-ups ("What are the next steps", "How to prioritize") and garbled one-word tasks no longer clutter the notes.
- The microphone keeps recording your side of a call across a headset or AirPods switch (carried over and hardened).

## [1.3.2] - 2026-12-01

### Changed

- Meeting notes (beta) now start **off**. It's still being refined for long, multi-person calls, so you turn it on when you want it from Settings → Meetings — and the system-audio and calendar prompts no longer appear unless you do.

### Fixed

- The on-device notes no longer pad themselves with generic filler ("What are the next steps", "How to prioritize tasks") or one-word action items when a meeting is noisy, and the summary now covers the whole meeting instead of leaning on how it opened.

## [1.3.1] - 2026-12-01

### Fixed

- Meeting notes now keep capturing your side of a call when you switch audio device mid-meeting. Plugging in a headset or AirPods used to stop the microphone for the rest of the call, so only the other side was transcribed; the mic now follows the device you switch to and recovers within a couple of seconds.

### Added

- In a one-on-one meeting, the transcript, notes, and live captions show the other person's name instead of "Them". Group calls still use "Them" (a single mixed audio stream can't be split per person on-device), and the notes keep attributing points to named people.
- Meetings are named from what's actually happening — the calendar event only titles a call when it's genuinely in progress, checked against the call app's window title — so a call that isn't the nearby event no longer takes its name or attendees. "Coming up" now lists only meetings that haven't started yet.

## [1.3.0] - 2026-12-01

### Added

- **Meeting notes (beta).** Megaphone now takes notes in your meetings on its own, entirely on your Mac — no bot joins the call and audio is never saved.
  - Notices Zoom, Teams, Webex, FaceTime, Slack, and Discord calls within seconds and starts on its own; calls in a browser (Google Meet and others) ask first unless your calendar has a meeting with a join link right then. Notes stop when the call ends.
  - Transcribes your microphone and the call's audio separately, so the transcript knows what you said and what everyone else said, and keeps speaker echo out.
  - Builds notes while the meeting happens, a few minutes at a time, so they're ready within seconds of hanging up — summary, decisions, action items with owners, and follow-ups — streaming onto the page as they're written. Your own typed notes lead, and their points stay in full strength.
  - A small recording pill in the top-right corner opens into a notepad that grows with your notes, with "Catch me up" and live captions. Or turn the overlay off and let it run in the background.
  - A Meetings page with search across titles, people, notes, and transcripts; "Ask" questions about one meeting or all of them; upcoming meetings from your calendars; earlier meetings in the same series; templates for 1:1s, standups, sales calls, retros, and interviews.
  - Select a misheard word in a transcript and correct it; Megaphone fixes the meeting and remembers the word for dictation and future meetings.
  - Every meeting is a Markdown file in a folder organized by year and month, plus `index.json`, `action-items.md`, `people.md`, and an `AGENTS.md` that lets Claude Code, Codex, or any agent answer questions about your meetings.
  - Share notes, add action items to Reminders, draft a follow-up email in Mail, or open them in Obsidian.
- Turn meeting notes off entirely from the Meetings page.

### Changed

- A Liquid Glass redesign for macOS 26: the menu bar panel is now a Control Center–style dashboard of glass tiles, and Settings has a rounder, translucent floating sidebar with glass cards and buttons.
- Check for Updates and Re-run Setup moved out of the menu bar panel; an update appears there only when one is available.

## [1.2.0] - 2026-11-30

### Added

- Excluded Apps: pick apps where Megaphone's dictation shortcuts stay out of the way. While one of them is in front, nothing starts and Fn, Right Option, or your custom shortcut pass straight through to the app — handy for apps with their own dictation, and for games. A dictation you started elsewhere can still be stopped or cancelled. Manage the list in Settings → General. (Thanks to @feifanzhou.)
- Pause Punctuation in Settings: keep the commas, ellipses, and sentence breaks the speech model adds whenever you pause (*As recognised*, the default), drop just the ellipses, or go *Minimal* and remove pause commas and false sentence breaks while keeping lists, numbers, questions, and real sentences intact. (Thanks to @thatjonwilliams.)

### Fixed

- Exact Corrections now apply in every cleanup mode. Smart cleanup only treated them as a hint and Exact mode skipped them; they are now enforced on the final text, and never applied twice (`next -> Next.js` stays `Next.js`). (Thanks to @thatjonwilliams.)
- Exact Corrections accept a plain `>` as well as `->`, `=>`, and `→`, and ignore quotes copied from the example, so `versel > Vercel` just works.
- Turning on “Show menu bar icon” now shows the icon right away instead of only after toggling the setting a second time.
- Smart cleanup no longer passes off a result that silently dropped part of what you said as a success; Megaphone falls back to the deterministic cleanup instead. (Thanks to @KadenThomp36.)
- Text from the on-device model that arrives wrapped in JSON or tags is unwrapped before it is pasted.

## [1.1.8] - 2026-07-23

### Added

- Import and Export buttons in Dictionary settings: save your private Dictionary — words, stars, suggestions, and Exact Corrections — to a simple JSON file and bring it to another Mac. Imports merge with what's already saved and never remove anything, so you don't re-teach your names and jargon machine by machine. No account, no cloud: syncing stays a file you control. (Thanks to Gal Dayan for the suggestion.)

## [1.1.7] - 2026-07-21

### Added

- Transforms: say “Hey Megaphone, polish that” to tighten your last dictation, or “prompt that” to restructure it as a clear AI prompt — plus your own named rewrite templates, managed next to Voice Macros. Entirely on-device.
- “Scratch that” (or “delete that”) spoken as a whole utterance deletes the dictation you just made, safely: nothing is deleted if the cursor moved. Toggleable in Settings.
- Revert Last Cleanup in the menu bar restores exactly what you said when the smart cleanup over-edited, replacing the cleaned text in place.
- Mouse-button push-to-talk (off by default): bind the middle or a side mouse button as a hold-to-talk trigger. The bound click never reaches the app under the cursor.
- A per-app Writing Style dial — Casual, Balanced, or Formal for Email, Work chat, Personal chat, Documents, and everything else. Balanced keeps today's behavior exactly; the dial adjusts register, never meaning.
- Dictionary entries can be starred and are ranked by real usage, so the terms you actually rely on always reach the model.
- The cancel key is now rebindable (Escape remains the default).

### Improved

- Dictating mid-sentence now continues the surrounding text naturally: lowercase continuations after an unfinished clause, a fresh capitalized sentence after a period, and never a repeat of words already on screen.

## [1.1.6] - 2026-07-21

### Added

- Ask Megaphone can now read the visible window, entirely on-device: requests like “reply to this email” or “answer his question” use the text on screen as reference. The accessibility tree is read first, with Vision OCR of the focused window as a fallback when Screen Recording is already granted — nothing ever leaves your Mac. Controlled by a new “Use on-screen text as context” toggle (on by default).
- Formatting now adapts to the app you're dictating into. Markdown-native surfaces like Obsidian, Notion, and GitHub get markdown lists and structure; chat apps stay plain text; documents welcome lists. Dictated “bullet point …” markers become real list lines, and a clear “first…, second…, third…” enumeration in a document formats itself as a list.

### Fixed

- WhatsApp and Telegram now count as casual chat instead of general writing, and a window title that merely contains an email address no longer masquerades as webmail context.
- Ask Megaphone responses no longer leak XML wrappers or echo prompt sections back into your text, and “make that a bulleted list” reliably replaces the dictation it refers to.
- Follow-up wake commands replace the intended earlier dictation more reliably.

### Removed

- All legacy cloud plumbing inherited from FreeFlow is gone — roughly 2,600 lines including API-key handling, cloud endpoints, and cloud model defaults. The only remaining network calls are the GitHub updater and the repo star count. Command mode no longer asks for Screen Recording permission, which only the removed cloud screenshot path needed.

## [1.1.5] - 2026-07-17

### Added

- Hey Megaphone can use a recent dictation from the same app and window, so follow-ups such as “make that formal” or “format that as a list” work without repeating the text.
- Smart Cleanup, Edit Mode, and Hey Megaphone now adapt their writing style for email, work chat, casual chat, documents, and technical apps using local app and window context.
- The new Megaphone website is available at [megaphone.kuber.studio](https://megaphone.kuber.studio), with release-aware downloads, installation help, and automatic updates when a new version ships.

### Improved

- Wake phrase recognition now handles “mega phone” as separate words and additional common SpeechAnalyzer variations while keeping the shorter plain “Megaphone” trigger optional.
- App-aware writing recognizes Mail, Outlook, Gmail, Slack, Teams, Discord, Messages, document editors, terminals, and code editors, including Slack and Discord in a browser.
- Recent-text follow-ups no longer borrow text from another window in the same application.

### Fixed

- Hey Megaphone results no longer paste stray `<response>` tags.
- App-specific context now reaches Edit Mode as well as Smart Cleanup and Inline AI.
- Update checks now use Megaphone’s release manifest instead of GitHub’s shared unauthenticated API quota, preventing false “GitHub returned status 403” failures on rate-limited networks.
- The GitHub API remains available as a fallback and reports a clear rate-limit message with the local reset time when GitHub rejects a request.
- Hey Megaphone and Edit Mode no longer fail with an unsupported-language error when app-aware context contains a macOS bundle identifier.

## [1.1.4] - 2026-07-15

### Fixed

- Opening Megaphone on macOS 15 or earlier now shows a clear message that macOS 26 (Tahoe) is required, with a button that opens Software Update, instead of Launch Services rejecting the app with the opaque error -10825. The app now starts through a small launcher that hands off to the real Megaphone binary on macOS 26 and later. (#1)

## [1.1.3] - 2026-07-15

### Added

- Inline AI (Alpha): hold the normal dictation shortcut and begin with “Hey Megaphone” to ask a question or generate text directly in the active app, powered entirely by Apple's on-device Foundation Models framework.
- Inline AI can now use a recent dictation in the same app as context, so follow-ups such as “Hey Megaphone, make that formal” rewrite the sentence you just entered.
- An optional shorter “Megaphone” trigger and a master switch to turn Inline AI off completely.

### Improved

- SpeechAnalyzer is biased toward the Megaphone wake phrases and safely recognizes common leading variations such as “mega phone,” “made a phone,” and “he made a phone.” These aliases never rewrite ordinary words in the middle of dictation.

### Fixed

- Wake-prefixed requests now strip the trigger and enter the command pipeline instead of being pasted as literal dictation.

## [1.1.2] - 2026-07-14

### Added

- A personal Dictionary for names, products, acronyms, and technical terms, with manual entry, search, enable/disable controls, and exact heard-to-written corrections.
- Conservative on-device learning that suggests unusual terms from successful dictations and activates them after three observations. Suggestions can be accepted, dismissed, disabled, or removed at any time.
- Existing Custom Vocabulary entries migrate automatically into the Dictionary and continue steering both SpeechAnalyzer and Smart Cleanup.

### Changed

- The README demo now uses a real high-resolution recording across Claude Code, Codex, Cursor CLI, and Google Docs, with production cuts and a focused Megaphone overlay animation.

### Fixed

- In-app updates now work with macOS App Management, validate the downloaded publisher and version, retain a verified rollback copy, and write durable recovery logs.
- Dictionary learning ignores failed cleanup, commands, macros, Exact mode, common prose, standalone numbers, and dismissed suggestions so recognition does not reinforce one-off mistakes.

## [1.1.1] - 2026-07-14

### Added

- Smart Cleanup powered by Apple's on-device Foundation Models framework. Megaphone prewarms a fresh private session while recording, then removes fillers, resolves self-corrections, and improves punctuation before pasting.
- Basic Cleanup, an instant deterministic fallback that removes conservative filler and stutter patterns without a language model.
- Explicit heard-to-written corrections such as `mega phone -> Megaphone`, applied to Basic Cleanup and supplied as required spellings to Smart Cleanup.
- Restored on-device cleanup instructions and app-context hints, including user-defined trigger phrases and formatting preferences.
- Restored Output Language and Edit Mode using the on-device model, with safe fallbacks when Apple Intelligence is unavailable.
- Added a non-blocking Apple Intelligence readiness step for new installs and a one-time upgrade prompt when Smart Cleanup is selected but Apple Intelligence is disabled. Users can open System Settings or continue with Basic Cleanup.

### Changed

- Cleanup now has Smart, Basic, and Exact modes. Smart is the default; model errors, unsupported languages, timeouts, and unavailable Apple Intelligence fall back to Basic without blocking dictation.
- Custom Vocabulary now steers SpeechAnalyzer recognition and smart cleanup spelling.
- Local cleanup context uses active-app metadata without capturing screenshots or requesting Screen Recording permission.
- Fresh setup no longer asks for obsolete Screen Recording permission.
- Run Log reports which cleanup path ran and records Smart Cleanup latency or fallback reasons.
- The Smart Cleanup prompt now preserves hedging and complete technical clauses while strictly resolving explicit self-corrections and refusing to execute dictated instructions.

### Fixed

- Smart sessions are isolated per dictation and discarded on cancellation, preventing context from leaking between recordings.
- Model output is rejected when it is empty, assistant-like, or unexpectedly expands the dictated text.
- In-app updates now replace the installed bundle safely under macOS App Management, verify the expected publisher and version, preserve a validated rollback copy, and keep a durable updater log when recovery is needed.

## [1.1.0] - 2026-07-14

### Changed

- New app icon.
- The menu bar icon is now hidden by default. Re-open the app (e.g. from Spotlight) to reach Settings, where it can be turned back on.
- **Fully local:** the Prompts tab, Cleanup, Output Language, and Edit Mode settings are gone, along with the Edit Mode setup step and the "API key required to test" prompt harnesses. Edit Mode is disabled since it depended on the retired LLM layer. Dictation, voice macros, custom vocabulary, and everything else run entirely on-device.

## [1.0.3] - 2026-07-14

### Removed

- The API key and provider configuration UI is gone from Settings — Megaphone is now fully on-device end to end, with no cloud option surfaced anywhere. (The LLM cleanup layer remains dormant in the codebase for a possible on-device Apple Foundation Models port.)

## [1.0.2] - 2026-07-14

### Removed

- The API key step is gone from setup entirely — Megaphone works out of the box with on-device transcription. An LLM key for optional AI cleanup can still be added in Settings.

### Fixed

- The Accessibility setup step no longer hard-blocks: it explains that macOS can pin a permission grant to a previous version of the app (remove Megaphone from the Accessibility list and re-add it), and adds a "Continue anyway" escape hatch. Same for Screen Recording.
- Releases are now signed with a persistent signing identity instead of ad-hoc, so macOS permission grants (Accessibility, Microphone, Screen Recording) survive app updates. One final re-grant is needed when updating to this version.

## [1.0.1] - 2026-07-14

### Fixed

- The DMG installer window now uses Megaphone's dark liquid-glass background instead of the broken FreeFlow artwork with clipped text.
- The setup welcome card now shows the Megaphone maintainer's GitHub avatar instead of a hardcoded upstream avatar.
- The API key step in setup is now clearly optional and skippable — transcription is fully on-device, and the key only powers AI cleanup and app context. Megaphone dictates fine without one.

## [1.0.0] - 2026-07-14

First Megaphone release, forked from FreeFlow 1.1.0.

### Changed

- **Renamed to Megaphone**, with a new liquid-glass monochrome megaphone icon.
- **Transcription now runs entirely on-device** via Apple's SpeechAnalyzer (requires macOS 26). Audio is analyzed while you speak, so the transcript is ready almost instantly when you stop — and recordings never leave your Mac. The cloud transcription stack (transcription provider/model settings, transcription API URL and key, realtime WebSocket streaming, and background HTTP pre-transcription) has been removed; the configured API key is now used only for LLM cleanup and app context.
- The transcription language picker now lists the languages supported by the on-device speech model, and Settings shows the model's install status with a download button.
- Custom vocabulary now also biases the on-device speech model directly (via analyzer contextual strings), in addition to guiding LLM cleanup.

### Added

- The recording start, stop, and error feedback sounds are now configurable in Settings, with a picker and preview button for each event across the full set of built-in macOS alert sounds.

## [1.1.0] - 2026-06-03

### Added

- Model pickers in Settings for post-processing, fallback, context, and transcription models, including Qwen 3 32B and custom model entries.
- A recording overlay display picker for choosing the active window, primary display, or a specific connected monitor.
- In-pill error notifications so transient failures such as network or provider errors are visible without opening logs.
- Advanced timeout overrides for local model and slow network setups.

### Improved

- Retried dictations now place the successful transcript on the clipboard and update Paste Again.
- Paste Again now preserves the latest raw transcript earlier in the dictation flow, so it remains useful if later cleanup or pasting fails.
- Post-processing handles reasoning-oriented model output more cleanly, including Qwen thinking tags and providerless model aliases.

### Fixed

- Fixed cases where transcription could hang indefinitely when a provider accepted a connection but never returned a response.
- Fixed false screen-recording permission alerts from unrelated permission messages.
- Fixed duplicate in-pill error notifications being dismissed by an older timer.

## [1.0.0] - 2026-05-20

FreeFlow is now considered feature-complete and stable enough for a 1.0 release.

### Added

- Paste Again shortcut for re-pasting the most recent dictation.
- Recent transcript history in the menu bar, with copy actions for quickly reusing previous dictations.
- Run Log copy controls for both literal and cleaned transcript output.
- Menu bar actions for opening the Run Log and checking for updates.
- Debug settings for troubleshooting overlays and update prompts.
- A polished drag-to-Applications DMG background for installer builds.

### Improved

- Recording feedback now uses a cleaner minimalist menu-bar overlay, with clearer command-mode state.
- Transcribing and processing feedback appears sooner and more consistently after recording stops.
- Shortcut labels now use friendlier modifier names alongside symbols.
- Setup and recovery flows are more resilient when restoring app state.
- Sentence-ending dictations now paste with trailing spacing that better matches normal writing.
- Development builds and main-branch release automation are easier to identify and validate.

### Fixed

- Fixed shortcut collision checks for edit mode and manual modifier bindings.
- Fixed cases where dictation could terminate automatically while still in progress.
- Fixed clipboard restoration after dictation when the original clipboard content is unchanged.
- Marked transient dictation clipboard contents so clipboard managers can avoid saving them.
- Preserved spoken instructions verbatim during post-processing.
- Simplified transcription submission errors into clearer one-line messages.

## [0.3.3] - 2026-04-25

### Added

- Output Language setting for automatically translating dictated text before it is pasted.
- Transcription Language setting for choosing the language FreeFlow listens for during dictation.
- Recording state flag file for external tools that need to know when FreeFlow is actively recording.
- Distinct FreeFlow Dev app and menu bar icons so development builds are easier to tell apart from release builds.

### Improved

- Permission prompts and setup screens now use the correct app name for the installed build.
- Release notes in update prompts now render changelog formatting more clearly.
- Development builds now have clearer bundle naming and icon handling.

### Fixed

- Fixed audio recording crashes caused by unexpected input formats, resampling, and upload-path conversion.
- Fixed cases where FreeFlow could silently fall back when the selected microphone was unavailable.
- Fixed paste shortcuts on Colemak-DH and other non-QWERTY keyboard layouts.
- Fixed output language handling when custom system prompts are enabled.

## [0.3.2] - 2026-04-23

### Fixed

- Removed the pause-based audio interruption mode that could misfire and resume playback unexpectedly; dictation now only mutes audio.

## [0.3.1] - 2026-04-23

### Added

- Faster live dictation with realtime transcription support.
- A setting for choosing the realtime transcription model.
- Run log exports, so you can save a full dictation run for debugging or sharing.
- A Copy Transcript action in the run log.
- A voice command for submitting text: say "press enter" at the end of a dictation.
- Audio controls that can mute or pause other audio while you dictate, then restore it when recording stops.
- Build details in Settings for easier troubleshooting.
- Direct shortcuts from FreeFlow to the right macOS permission settings.
- A What’s New popup when an update is available.

### Improved

- Recording feedback now feels more responsive.
- The run log is easier to scan and use.
- Exported run logs include more useful context for reproducing issues.
- Realtime transcription is more reliable when recordings are cancelled, retried, or finish with no text.
- Provider settings are easier to edit without accidental whitespace or half-saved values.
- FreeFlow now warns you if alert sounds may be hard to hear because system audio is muted or very low.
- Update prompts now show the version, release date, and release notes more clearly.
- FreeFlow now uses proper version numbers for updates instead of internal build names.

### Fixed

- Fixed cases where arrow or navigation keys could be mistaken for Fn shortcut input.
- Fixed a clipboard timing issue that could paste the wrong content.
- Fixed empty realtime transcriptions getting stuck instead of finishing cleanly.
- Fixed waveform glitches caused by invalid audio levels.
- Filtered out more common transcription artifacts.
- Fixed alert sound hints staying visible after alert sounds are turned off.
- Fixed update checks so users only see real app releases, not internal builds.
- Fixed update checks so the app does not offer an older or already-installed version.
