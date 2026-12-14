# Third-party notices

Megaphone is MIT-licensed. Parts of it are adapted from the projects below, whose licenses require these notices.

## meeting-transcriber (MIT)

Call detection (power assertions, microphone attribution) and system-audio tap sequencing in `Sources/Meetings/MeetingActivityMonitor.swift` and `Sources/Meetings/SystemAudioTap.swift`; the dual-track speaker-label merge/assignment logic and name-acceptance gate in `Sources/Meetings/MeetingDiarization.swift`; and the bounded Accessibility participant-roster read and name filtering in `Sources/Meetings/MeetingAccessibilityRoster.swift`. https://github.com/pasrom/meeting-transcriber

```
MIT License

Copyright (c) 2025 pasrom

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Muesli (MIT)

Tap-only aggregate device design, call-app catalog, and calendar matching in `Sources/Meetings/SystemAudioTap.swift`, `Sources/Meetings/MeetingActivityMonitor.swift`, and `Sources/Meetings/MeetingCalendar.swift`; and the single-speaker gate (a track splits only when more than one voice exceeds a talk-time floor) in `Sources/Meetings/MeetingDiarization.swift`. https://github.com/Muesli-HQ/muesli

```
MIT License

Copyright (c) 2026 Pranav Hari

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## AudioCap (BSD-2-Clause)

Core Audio process-tap setup sequence followed in `Sources/Meetings/SystemAudioTap.swift`. https://github.com/insidegui/AudioCap

```
Copyright (c) 2024 Guilherme Rambo

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

- Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer. 

- Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.```

## FluidAudio (Apache-2.0)

The on-device speaker-diarization pipeline in `Sources/Meetings/MeetingDiarizerEngine.swift` and the cosine-centroid speaker clustering in `Sources/Meetings/MeetingDiarization.swift` are a Swift/CoreML port, with modifications, of FluidAudio's pyannote diarization (segmentation powerset decode, clean-frame WeSpeaker embedding extraction, and `SpeakerManager` clustering thresholds). The fuzzy-match similarity (normalized and length-penalized Levenshtein) and vocabulary candidate-matching/gating in `Sources/Meetings/MeetingPhonetics.swift` are likewise adapted from FluidAudio's `VocabularyRescorer`. Copyright FluidInference, licensed under the Apache License, Version 2.0 (http://www.apache.org/licenses/LICENSE-2.0). https://github.com/FluidInference/FluidAudio

## Speaker-diarization models — pyannote & WeSpeaker

Speaker detection is an optional, user-initiated download. When enabled, Megaphone downloads two CoreML models at a pinned revision from https://huggingface.co/FluidInference/speaker-diarization-coreml and runs them entirely on-device:

- **pyannote segmentation-3.0** — voice-activity/overlap segmentation, derived from pyannote.audio, MIT-licensed. https://github.com/pyannote/pyannote-audio
- **WeSpeaker** speaker-embedding model — Apache License, Version 2.0 (http://www.apache.org/licenses/LICENSE-2.0). https://github.com/wenet-e2e/wespeaker

## Hyprnote (MIT)

Design and pipeline reference (re-implemented, not copied) for the layered diarization strategy, the summarization prompt structure, and greedy on-device generation; and for the bounded Accessibility snapshot in `Sources/WindowContext/WindowContextProvider.swift` (per-message timeouts under one capture deadline, a `complete` flag for partial reads, and falling back to the main/focused window when `AXWindows` is empty). https://github.com/fastrepl/hyprnote

## VoiceInk (GPL-3.0 — behavioral reference only)

The context-pack idea of selecting vocabulary by the frontmost app and browser URL (`Sources/ContextPack.swift`) was informed by VoiceInk's per-app "mode" resolution and trigger-template app/website bundling. No VoiceInk source was copied; the resolver, URL matcher, and pack catalog are a clean-room reimplementation. VoiceInk is licensed under the GNU General Public License v3.0. https://github.com/Beingpax/VoiceInk

## AndroidLiquidGlass (Apache-2.0)

The rounded-rect SDF, its gradient, and the edge profile in `Sources/LiquidGlass.swift` are ported from https://github.com/Kyant0/AndroidLiquidGlass, Copyright 2025 Kyant, licensed under the Apache License, Version 2.0 (http://www.apache.org/licenses/LICENSE-2.0).
