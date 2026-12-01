<p align="center">
  <img src="Resources/AppIcon-Source.png" width="128" height="128" alt="Megaphone icon">
</p>

<h1 align="center">Megaphone</h1>

<p align="center">
  A free, open-source dictation app for macOS that runs <b>entirely on your Mac</b>,<br>
  powered by Apple's SpeechAnalyzer and Foundation Models frameworks.
</p>

<p align="center">
  <a href="https://github.com/Kuberwastaken/megaphone/releases/latest/download/Megaphone.dmg"><b>⬇ Download Megaphone.dmg</b></a><br>
  <sub>Requires macOS 26 (Tahoe) on Apple silicon</sub>
</p>

---

<p align="center">
  <img src="Resources/demo.gif" alt="Megaphone demo" width="600">
</p>

<p align="center">
  Hold <code>Fn</code>, speak, and let go. Megaphone types the result into whatever app you're using.
</p>

---

## One-line install

Downloads the latest release, clears the [quarantine flag](#manual-installation), installs to `/Applications`, and launches in one go:

```bash
curl -L -o /tmp/Megaphone.dmg https://github.com/Kuberwastaken/megaphone/releases/latest/download/Megaphone.dmg && xattr -c /tmp/Megaphone.dmg && hdiutil attach /tmp/Megaphone.dmg -nobrowse -mountpoint /tmp/megaphone-dmg -quiet && rm -rf /Applications/Megaphone.app && ditto /tmp/megaphone-dmg/Megaphone.app /Applications/Megaphone.app && hdiutil detach /tmp/megaphone-dmg -quiet && rm /tmp/Megaphone.dmg && open /Applications/Megaphone.app
```

> [!NOTE]
> *Recent updates (v1.3.2, see the [changelog](CHANGELOG.md)):*
> - **Meeting notes now start off** — it's still being refined for long, multi-person calls; turn it on from Settings → Meetings.
> - **Mic + naming fixes** — your side keeps recording across a headset switch, and one-on-ones show the other person's name.
> - **Meeting notes (beta)** — Megaphone notices your Zoom, Meet, Teams, and FaceTime calls and takes notes on its own, on your Mac: summary, decisions, action items, and the full transcript, filed as Markdown your agents can read.
> - **Liquid Glass redesign** — a Control Center–style menu bar panel and a rounder, translucent Settings window for macOS 26.
> - **Fix a misheard word once** — correct it in a meeting transcript and Megaphone remembers it for dictation and future meetings.

## Why I built this

I came across [Inscribe's benchmark of Apple's new Speech APIs](https://get-inscribe.com/blog/apple-speech-api-benchmark.html) on Hacker News, and the numbers caught me off guard.

Across 5,559 LibriSpeech utterances, Apple's **SpeechAnalyzer** hit a **2.12% word error rate** -- beating Whisper Small (3.74%), Whisper Base (5.42%), and Apple's older `SFSpeechRecognizer` (9.02%), while running roughly **3× faster than Whisper Small**, completely on-device.

Apple had quietly shipped a genuinely great speech model inside macOS, yet almost no apps were using it. Meanwhile, dictation apps were still charging monthly subscriptions to send your voice to cloud-hosted Whisper APIs.

That felt a little silly, so I built Megaphone.

Megaphone started as a fork of [FreeFlow](https://github.com/zachlatta/freeflow) at [our final shared PR (#250)](https://github.com/zachlatta/freeflow/pull/250) and has since evolved into a fully featured local dictation app of its own.

## Manual installation

1. [Download the latest `Megaphone.dmg`](https://github.com/Kuberwastaken/megaphone/releases/latest/download/Megaphone.dmg).
2. Check the Gatekeeper note below — macOS is about to treat this app like malware.
3. Open the DMG and drag **Megaphone** into your `Applications` folder.
4. Launch the app, walk through setup, and grant **Microphone** and **Accessibility** permissions.
5. Hold `Fn` and start talking. Apple's speech model for your language downloads automatically on first use.

> **macOS 15 or earlier:** Megaphone will open with a compatibility notice. Because `SpeechAnalyzer` was introduced in macOS 26 (Tahoe), older versions of macOS cannot be supported.

### Bypassing the macOS warning

Preventing macOS from flagging an app requires notarization, which costs $99/year for an Apple Developer membership. Until that's in place, you have three ways past the warning:

- **Option 1 — Terminal (fastest):** Clear the quarantine flag before opening the DMG:
  ```bash
  xattr -d com.apple.quarantine ~/Downloads/Megaphone.dmg
  ```
- **Option 2 — System Settings:** Open the app once, dismiss the warning, then go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.
- **Option 3 — Build it yourself:** [Build from source](#building-from-source). Locally compiled apps bypass Gatekeeper entirely.

Releases *are* signed with a persistent certificate, so the permissions you grant survive future updates.

## Features

- **Fully on-device transcription** — Apple's speech model processes audio directly on your Mac. No API keys, accounts, or internet connection required.
- **Near-instant results** — Audio streams into `SpeechAnalyzer` while you speak, so most of the transcription is already finished when you let go.
- **Hold-to-talk or toggle mode** — Hold `Fn` to dictate, or press `Command` + `Fn` to toggle recording. Both shortcuts are customizable.
- **Smart on-device cleanup** — Apple's Foundation Models framework strips fillers, resolves self-corrections, and fixes punctuation locally. Setup verifies whether Apple Intelligence is ready (with a shortcut to System Settings), and a fast deterministic **Basic Cleanup** mode is always available as a fallback.
- **Inline AI (Alpha)** — Hold your shortcut and start with *"Hey Megaphone"* to ask a question, draft text, or transform what you just dictated (for example, *"make that formal"*). It reads recent text and active-app context entirely on-device, with an optional shorter *"Megaphone"* trigger and automatic recovery for common misrecognitions.
- **Personal dictionary** — Add names and technical jargon manually, or let Megaphone learn words you use often. Exact replacements and trigger phrases handle stubborn edge cases.
- **Multi-language support** — Pick any language supported by Apple's on-device model. Megaphone manages model downloads directly from Settings.
- **Meeting notes (beta, off by default)** — Turn it on in Settings → Meetings. Join a call and Megaphone takes notes by itself: no bot in the meeting and no audio saved. It transcribes you and the other side separately, writes the notes while the meeting happens so they're ready seconds after you hang up, and files every meeting as Markdown with an `AGENTS.md` index so Claude Code, Codex, or any agent can answer questions about your meetings. Search, ask questions, fix misheard words, or send action items to Reminders.
- **Deep customization** — Configure shortcuts, per-app exclusions, pause punctuation, sound effects, the recording overlay, clipboard behavior, voice macros, and more.

## Why it feels fast

Megaphone keeps two Apple models in the loop without making you wait around for either of them.

**SpeechAnalyzer** transcribes live as you speak rather than waiting until you release `Fn`. At the same time, Megaphone prewarms Apple's on-device **Foundation Models** session. By the time you finish a sentence, transcription is nearly complete and the cleanup model is already awake.

**Smart Cleanup** takes the raw transcript and handles the parts that need judgment - cutting abandoned starts, resolving *"Thursday, no, Wednesday,"* preserving technical syntax, and leaving your meaning intact. Short dictations run on a strict 2.5-second budget; longer ones get up to 4 seconds.

Underneath that sits a deliberately simple, deterministic cleanup engine. It strips obvious *"um"*s, stutters, repeated words, and awkward spacing without touching an LLM. It powers **Basic Cleanup** and acts as a safety net whenever Apple Intelligence is disabled, downloading, or slow to respond. Smart Cleanup steps in when it helps, while the deterministic pass makes sure your dictation is never held hostage by an LLM.

## The transcription engine

`SpeechAnalyzer` is Apple's speech-to-text API introduced in macOS 26 and iOS 26. Built on the same underlying stack as Apple's system dictation, it delivers standout accuracy on-device:

| Engine                            | WER (clean) | WER (noisy) |
| --------------------------------- | ----------: | ----------: |
| **Apple SpeechAnalyzer**          |   **2.12%** |   **4.56%** |
| Whisper Small                     |       3.74% |       7.95% |
| Whisper Base                      |       5.42% |      12.51% |
| Apple SFSpeechRecognizer (legacy) |       9.02% |      16.25% |

<sub>Word error rate on LibriSpeech, benchmarked by [Inscribe](https://get-inscribe.com/blog/apple-speech-api-benchmark.html) on an M2 Pro. Lower is better.</sub>

Accuracy is only half the story:

- **Fast** — Runs roughly 3× faster than Whisper Small on Apple silicon. Combined with live streaming, there's barely any latency left once you stop speaking.
- **Private by default** — Everything stays on your Mac; no audio ever touches a remote server.
- **Free to use** — No per-minute API fees. Apple ships the framework with macOS, and each language model is a one-time download.
- **Native Swift API** — `SpeechAnalyzer` and `SpeechTranscriber` expose a clean async Swift interface with streaming audio, partial and final results, contextual vocabulary hints, and automatic asset management.

As far as I know, Megaphone is one of the first general-purpose dictation apps built entirely around it.

## Privacy

Megaphone has no server.

Audio is transcribed locally via `SpeechAnalyzer`, and **Smart Cleanup** runs on-device through Apple's Foundation Models framework. When Apple Intelligence isn't available, Megaphone falls back to deterministic code — not a third model or remote API.

Meeting notes work the same way: call audio is transcribed as it plays and never saved, and the notes are written by the same on-device model. They live as plain Markdown files in a folder you choose.

There are no cloud endpoints, accounts, or API keys to configure. Neither your audio nor your transcripts can be sent to Megaphone, because there is nowhere to send them.

## Building from source

```bash
git clone https://github.com/Kuberwastaken/megaphone
cd megaphone
make        # requires Xcode 26 and the macOS 26 SDK
make run
```

## Credits

Huge thanks to [**Zach Latta**](https://github.com/zachlatta), [@marcbodea](https://github.com/marcbodea), and everyone who contributed to FreeFlow. If you need a cloud-backed dictation app that supports older macOS versions or Intel Macs, use FreeFlow, it's excellent.

Meeting notes build on ideas and code from [meeting-transcriber](https://github.com/pasrom/meeting-transcriber), [Muesli](https://github.com/Muesli-HQ/muesli), and [AudioCap](https://github.com/insidegui/AudioCap), and the menu bar glass ports the lens from [AndroidLiquidGlass](https://github.com/Kyant0/AndroidLiquidGlass) — see [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES.md).

Thanks as well to [Inscribe](https://get-inscribe.com/blog/apple-speech-api-benchmark.html) for publishing the benchmark that highlighted how capable Apple's new speech model is.

## License

MIT - see [LICENSE](LICENSE).

---

<p align="center">
  Made with &lt;3 and an irresponsible amount of lost sleep by <a href="https://kuber.studio"><b>Kuber Mehta</b></a>
</p>
