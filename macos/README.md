# voiceflow — macOS

Native SwiftUI menu-bar app implementing the roadmap item [#3](https://github.com/AveJaPl/voiceflow/issues/3)
(daemon/transcriber/preview/vocabulary logic reimplemented natively per module,
matching the boundaries in the main README's "How it works" table).

## What works today

Feature parity with Linux, module by module. Anything not listed here is not
implemented on macOS yet.

| | |
|---|---|
| **Hold-to-talk** | Hold the selected shortcut to record and release to paste. F5 uses a registered macOS shortcut with an event tap fallback if registration fails. A quick tap or double tap keeps the same recording open. Tap again to finish. The microphone menu also lets you start, finish or cancel dictation when keyboard shortcuts are unavailable. |
| **Flow on Mac** | The default dictation engine runs Whisper locally, including vocabulary hints, live preview, punctuation and filler cleanup. A larger model finalizes successive sections in the background. The final paste includes all sections in order. |
| **Flow in the cloud** | An optional engine sends audio to OpenAI. Optional Claude cleanup applies to this mode. If an OpenAI request fails, its audio is transcribed on the Mac. |
| **Assistant** | Start a dictation with „voice command …” (or a dedicated hotkey, or the menu). Jev (TypeSafe) routes the request in ~0.3 s; Claude answers by voice (ElevenLabs, OpenAI TTS or system voice), searches the web, opens apps/URLs, controls media and volume, and hands computer tasks to Codex CLI (`codex exec`, your `~/.codex` config: computer use, Chrome, Gmail, CRM). The card stays open for follow-ups; „dzięki” or Esc ends it. With text selected, „voice command, przetłumacz to na angielski” replaces the selection. |
| **Commands** | „…, naciśnij enter” at the end presses Return after pasting; „nowa linia”/„nowy akapit” format the text. |
| **Microphone** | When the default input is a Bluetooth headset (AirPods record in call mode, 24 kHz), the built-in Mac microphone is used instead. Configurable. |
| **Live typing** | In Flow, optional live text appears in the capsule and the final text is pasted once. Other engines can type into the focused window via Accessibility. Applications that break under synthetic keystrokes (Electron, some IDEs) fall back to clipboard paste automatically, and the final pass always goes through the clipboard so the result is deterministic. |
| **Overlay** | A non-activating capsule reveals new letters as the live transcript grows. Reduce Motion shows each update immediately. Long previews scroll without showing a scrollbar. The text stays visible while the waveform changes to a paste animation, followed by „Wklejono” on success or a copy button if pasting fails. The assistant uses a card with the question, the streamed answer, the Codex step and Stop. Draggable, remembers its position, never takes focus. |
| **Cancel** | Escape during dictation drops everything: no text, no history entry. |
| **History** | Every dictation is stored in `history.jsonl`, the same format Linux and Windows use, including whether the text actually reached the target application. |
| **Window** | Przegląd, Historia, Statystyki, Słownik, Ustawienia — the same five pages as the Linux app, same layout and palette. Open with ⌘O from the menu bar. |
| **Statistics** | Totals, words per day, streak, 26-week activity calendar. Computed by `StatsLib`, a port of the shared Python implementation whose tests assert values taken from running that implementation. |
| **Vocabulary** | Proper nouns pushed into the whisper decoder prompt — takes effect immediately, no restart. |
| **Audio ducking** | Other applications are turned down while you dictate, restored afterwards. |
| **Microphone isolation** | Optional: swaps the system default input to a silent device (BlackHole) so a voice chat cannot hear the dictation, and restores it after. Needs BlackHole installed and Discord set to "Default" input. |
| **Discord Rich Presence** | Optional, shows that you are dictating. Local IPC only. |
| **Wspólny pokój** | Dołącz kodem w Ustawieniach. Kiedy ktoś inny w pokoju mówi, Twój skrót nie zaczyna nagrywać, a dźwięk na tym Macu ścisza się sam; Twoje dyktowania liczą się do rankingu sesji. Wysyłane są wyłącznie zdarzenia obecności i liczby — nagranie i tekst nigdy. Wyłączone, dopóki nie dołączysz. |
| **Account** | Optional. Log in with the same account as the iPhone app and the dictation history and vocabulary are shared between devices (`relay/`, self-hostable). Dictation text and vocabulary are synced after sign-in; raw audio is not sent to the account service. |
| **Start at login** | On by default (Ustawienia → Zaawansowane → Uruchamianie), so the shortcut works right after a restart. Only a copy installed in an Applications folder registers itself. |
| **Memory** | The whisper model is freed ten minutes after the last dictation (~530 MB → ~60 MB) and reloaded in the background on the next hotkey press. Configurable under Zaawansowane. |
| **Own transcription server** | Optional. Point the app at any OpenAI-compatible `/v1/audio/transcriptions` endpoint — `../server/` (Docker, whisper.cpp), another Mac sharing its engine on the LAN, or a paid API. Falls back to local whisper when the server does not answer. |
| **Engine sharing** | Optional. The Mac serves its own Metal engine to the iPhone (and other machines) on the same Wi-Fi, announced over Bonjour. |

Not implemented: per-application volume rules (`duck_rules` on Linux) — macOS
exposes no per-app volume API, so ducking is all-or-nothing here.

## Modules (mirrors the main project's `recorder`/`transcriber`/`injector`/`overlay`/`micmute` split)

| module | this port |
|---|---|
| `recorder` | `Core/AudioCapture.swift` — AVFoundation |
| `transcriber` | `Core/Flow/CloudSpeechEngine.swift` (on-device and optional cloud Flow modes), `Core/WhisperSpeechEngine.swift` (local Whisper), `Core/AppleSpeechEngine.swift` (Apple Speech) |
| `injector` | `Injection/TextInjector.swift` — ladder: Accessibility → CGEvent unicode → clipboard+⌘V |
| `overlay` | `UI/PillWindow.swift` — borderless non-activating `NSWindow` |
| `micmute` | not implemented — macOS has no per-app volume API (issue #3 already flags this: "likely ships disabled") |

## On-device recognition

Flow on Mac uses whisper.cpp on Metal for Polish or English. User vocabulary is
passed to the decoder and the formatter. When installed, the base model can
provide quicker interim text while the selected model finalizes each section.
The capsule shows revisable hypotheses. Only the final text is pasted.
The original Whisper streaming engine, Apple Speech, and a remote server remain
selectable in Settings.

## Install

Download **VoiceFlow-mac.dmg** from the
[latest release](https://github.com/AveJaPl/voiceflow/releases/latest), drag
the app to Applications, launch. The app is signed with Developer ID and
notarised; it updates itself from the same release channel. Apple Silicon and
macOS 26 only.

## Build from source

### 0. Check this before anything else

`project.yml` sets `deploymentTarget: macOS "26.0"`. On an older system the
build fails immediately. Lowering that number has not been tried, so treat
macOS 26 as a hard requirement for now.

### 1. Prerequisites

```bash
xcode-select --install                 # or the full Xcode from the App Store
brew install cmake ninja xcodegen
```

### 2. Build whisper.cpp once

The app links whisper.cpp **statically** from the same pinned submodule the
Android app uses, so the finished `.app` has no Homebrew dependency (it used
to link `/opt/homebrew/opt/whisper-cpp/lib/libwhisper.dylib`, which meant a
Mac without Homebrew could not launch it at all):

```bash
tools/build-whisper-macos.sh           # ~2 min, output in third_party/whisper-macos (gitignored)
```

### 3. Generate the Xcode project

The `.xcodeproj` is **not** in git — it is generated, so that project settings
live in a reviewable `project.yml` instead of a binary blob:

```bash
cd macos
xcodegen generate
```

### 4. Signing

`project.yml` carries a hardcoded `DEVELOPMENT_TEAM`, and it is the team of
whoever set the port up. On your Mac it will not resolve. Two ways out:

**In Xcode (simplest):**

```bash
open VoiceFlow.xcodeproj
```

Target *VoiceFlow* → *Signing & Capabilities* → tick *Automatically manage
signing* → pick your own team (a free personal team is enough). Then ⌘R.
Remember that `xcodegen generate` regenerates the project and overwrites this,
so either edit `project.yml` for good or repeat the step.

**From the command line:**

```bash
xcodebuild -project VoiceFlow.xcodeproj -scheme VoiceFlow build \
    DEVELOPMENT_TEAM=YOURTEAMID
xcodebuild -project VoiceFlow.xcodeproj -scheme VoiceFlow test \
    DEVELOPMENT_TEAM=YOURTEAMID
```

Ad-hoc signing (`CODE_SIGN_IDENTITY="-"`) builds, but do not use it: macOS keys
the Accessibility and Input Monitoring grants to the code signature, so every
rebuild changes the hash and the system silently drops the permissions the app
needs to type anywhere.

Intel Macs are not supported: the static library is built for arm64 (Metal).

### Releasing (maintainers)

`tools/release-mac.sh` builds Release with Developer ID, notarises the app and
a DMG, staples both and publishes them as `mac-vX.Y.Z` on GitHub Releases —
`VoiceFlow-mac.dmg` for first installs, `VoiceFlow-mac.zip` for the in-app
updater, which verifies the signature and team before installing.

### Visual check of the pill

`VoiceFlow.app/Contents/MacOS/VoiceFlow --pill-demo --frames <dir>` runs the
overlay through every phase with synthetic audio and writes PNG frames — no
microphone, no screen-recording permission needed.

### 5. First run

The app has no Dock icon by design (`LSUIElement`) — look for the microphone in
the menu bar. macOS will ask for **Microphone** and **Accessibility**
permissions; without Accessibility the app records but cannot type anywhere.
Open the window with **Otwórz voiceflow** (⌘O) from that menu.

Dictation history is written to
`~/Library/Application Support/VoiceFlow/history.jsonl`, in the same format
Linux and Windows use.

## Also included: account server

`../relay/` is the optional account service (Node + SQLite): login, dictation
history and vocabulary shared between this app and the iPhone app. Nothing from
the dictation itself goes through it. `../server/` is the optional
transcription server (Docker, whisper.cpp) for machines too weak to run
whisper locally.
