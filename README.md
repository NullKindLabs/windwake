<div align="center">

<a href="https://github.com/NullKindLabs/windwake/releases/latest">
  <img src="assets/github/hero.svg" alt="Windwake — Say it, and your Mac does it." width="100%">
</a>

<br>

[![Version](https://img.shields.io/badge/version-v0.0.4-5EAAFF?style=flat-square&labelColor=0C1F42)](https://github.com/NullKindLabs/windwake/releases/tag/v0.0.4)
[![Platform](https://img.shields.io/badge/macOS-26%2B%20Apple%20Silicon-E5FAFF?style=flat-square&labelColor=0C1F42)](#install)
[![Speech](https://img.shields.io/badge/speech-on%20device-55D6A0?style=flat-square&labelColor=0C1F42)](#privacy)
[![License](https://img.shields.io/badge/license-MIT-94D9FF?style=flat-square&labelColor=0C1F42)](LICENSE)
[![Swift](https://img.shields.io/badge/SwiftUI-Native-63CBFF?style=flat-square&labelColor=0C1F42)](#architecture)

<p><strong>Press ⌥Space, say or type what you want, and stay in control.</strong><br>
Windwake opens your apps and sites, reads window controls through macOS Accessibility, acts step by step with your guardrails, and reports honest results.</p>

<p>
  <a href="#install"><strong>Install</strong></a> ·
  <a href="#features"><strong>Features</strong></a> ·
  <a href="#provider-setup"><strong>Provider setup</strong></a> ·
  <a href="#permissions"><strong>Permissions</strong></a> ·
  <a href="#privacy"><strong>Privacy</strong></a> ·
  <a href="#keyboard-and-voice"><strong>Keyboard and voice</strong></a> ·
  <a href="#build-from-source"><strong>Build</strong></a>
</p>

</div>

> **Early release.** Windwake operates real apps and can make mistakes. Watch what it does, keep *Ask before something serious* on, and note that Windwake defaults to **Accessibility-only** observation. Optional **Screenshot**, **Live**, and **Adaptive** modes use native macOS ScreenCaptureKit only when you enable them.

## Features

<table>
<tr>
<td width="50%" valign="top">

### Works in the apps you have
- Defaults to **Accessibility-only** observation (no Screen Recording prompt or pixel capture until enabled)
- Optional **Screenshot**, **Live**, and **Adaptive** modes via native **ScreenCaptureKit** with target selection (window, app, or display), exclusions, visible **Stop** status, and immediate **Esc** teardown
- Optional local-only MP4 replay recording (off by default, **no audio**, never uploaded)
- Shows truthful observation status (for example, *“Reading Finder controls”* or *“Live capture · Brave Browser window · Audio off”*)
- Looks through a whole page by itself: long lists, side-scrolling strips and tags that are cut off
- Opens **any** app on your Mac by the name you use for it
- Verifies every target control (owner PID, role, enabled state, label) before acting, and refuses password fields
- Stops cleanly or falls back safely when context is insufficient, permissions are denied, or vision support is unavailable
- Stops after 30 steps, repeated failures, `Esc`, or when you say **“stop”**

</td>
<td width="50%" valign="top">

### Voice, or just type
- **⌥Space** opens a thin strip at the edge of the screen, over any app and in full-screen Spaces. Its line moves with your voice, shows the work, and a small drawer opens only when there is something to read or decide. Drag it to where it suits you
- “Undo”, “copy”, “new tab”, “scroll down”, “volume up”, “play” and the like happen **at once**, without a model
- Simple local commands (apps, known sites, web searches) work **without cloud setup**
- **Voice → Prepare commands locally** is on by default. Windwake matches apps and sites on your Mac as you speak, and can launch a single clearly named app during a pause. Searches and provider requests wait for the completed transcript. If you tend to pause before corrections, turn on **Wait longer before starting**. Stop still works immediately.
- Turning the setting off restores early execution. This can open sites or send unfinished requests and screen context to your provider. Use **Wait longer before starting** for longer pauses.
- **Settings → AI** decides who does the thinking: **This Mac only** (a small model on your Mac does everything and nothing is sent to an AI provider), **Adaptive** (simple requests on your Mac, harder ones with your provider; the default) or **Cloud only**. The local model is Gemma 4 E2B, a 2.8 GB download that you start yourself. It needs 16 GB of memory and uses about 3 GB while in use. Alone it handles short tasks; long or tricky ones may fail
- A second pointer shows where Windwake clicks and types (Settings → General)
- Tasks run with visible status, approvals, and **Stop**; the model plans several steps ahead, so there is less waiting between them
- Touch the mouse or keyboard and the task waits; it goes on by itself when you are done
- Speech transcription runs locally and independently of reasoning and desktop observation
- **“In the background, find the cheapest flight to Lisbon”** works on a page of its own while you go on. It asks before anything serious, and **Show** gives you the page to look or sign in
- **“At 5 remind me to call Sam”**, **“every weekday at 9 open my mail”**, **“tell me when the download is done”**, **“save that as morning setup”** (Settings → Saved)
- **“What is this?”** or **“translate this”** with the pointer on something: Windwake knows what you mean. A short ring shows what it took
- **“Show me how to export this”** draws a ring around each thing to click, one after the other. You do it, and it goes on by itself
- **“Watch me and learn this as weekly report”**: do it once, say “done”, and from then on “weekly report” does it, mostly without a model
- **“Put Notes on the left and Safari on the right”**, **“arrange all windows in a grid”**, **“put my windows back”**: said plainly in English it happens at once, without a model; in any other words the model does it. Terminals and password managers are never moved
- **“Draw a house on the screen”**, **“circle the total”**: draws over whatever is open, line by line while the answer comes in. **“Clear the drawing”** or `Esc` takes it away
- **“Make me a tip calculator”** writes a small app of your own. It runs sealed off: no network, no files, nothing but its own notes
- **“Show numbers”** puts a number on everything you can click, and **“click 12”** clicks it, at once and without a model. The numbers follow the screen until you take the mouse, the keys or say **“hide numbers”**
- **“Remember that my sister is Asha”**, **“what do you know about me?”**, **“forget my sister”**: Settings → Saved shows it all
- **Your own words**: teach it names it mishears and short words for long ones, give it another name to listen for, choose the microphone, and have answers to spoken requests read aloud (Settings → Voice). “Notes kholo” works as fast as “open Notes”
- Optional wake phrase (off by default) responds to `“Hey Windwake”` and the legacy `“Hey Openfall”` name

</td>
</tr>
<tr>
<td width="50%" valign="top">

### Knows your sites
- Matches requests like “open my CI dashboard” **on your Mac** against your browser history
- Reads Brave, Chrome, Edge, Vivaldi, Arc, Firefox and Zen **in place, read-only** (`SQLITE_OPEN_READONLY` + `mode=ro&immutable=1`)
- A clear match opens immediately without calling an AI model
- One switch turns browser history matching off

</td>
<td width="50%" valign="top">

### Firm limits in code
- Paying always asks while *Ask before something serious* is on; sending, deleting and running ask unless your request said so, or you chose **Always allow** for that app (Settings → Permissions lists them)
- A message that Windwake wrote itself is shown in full before it goes out
- Password fields (`AXSecureTextField`), password managers, terminals and System Settings are **off limits**
- **Your own limits** (Settings → Permissions): apps and sites it never reads, pictures or uses, and **Only look**, with which it opens, reads and searches but does not type, send, save or delete
- A limit for each day in dollars (Settings → AI, $5 at first). It is checked before a request is sent, and Windwake asks before it goes on
- Policy rules live in `AgentPolicy`, not in the model prompt
- Untrusted page text is separated inside `SCREEN … (end of SCREEN)`

</td>
</tr>
</table>

### For coding agents

Claude Code, Codex and other MCP programs on your Mac can use your apps through Windwake, when you turn it on in **Settings → Permissions → Coding agents**. The page has the command to copy. Each program asks you first, then before each app, and always before anything serious; you see every step and `Esc` ends it. More in [docs/coding-agents.md](docs/coding-agents.md).

## Screenshots

Real macOS 26 screenshots of **Windwake** (Airflow dark UI and Highwind Ice icon) have not yet been captured on an Apple silicon Mac. No mockups are presented as app screenshots here.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/github/strip-dark.png">
  <img src="assets/github/strip.png" alt="The strip at the edge of the screen: listening, working, asking and done" width="741">
</picture>

<sub>The strip while it listens, works, asks and is done, drawn by the app itself (`Openfall --home-pictures FOLDER`).</sub>

<details>
<summary>Legacy Openfall v0.0.2 screenshots (pre-rename reference only)</summary>

<p>These images show the previous Openfall UI before the Windwake rename, Airflow dark UI, and Highwind Ice icon.</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/github/home-dark.png">
  <img src="assets/github/home.png" alt="Legacy Openfall v0.0.2 window screenshot" width="640">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/github/bar-dark.png">
  <img src="assets/github/bar.png" alt="Legacy Openfall v0.0.2 bar screenshot" width="820">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/github/permissions-dark.png">
  <img src="assets/github/permissions.png" alt="Legacy Openfall v0.0.2 permissions screenshot" width="560">
</picture>

</details>

## Install

> **You need:** an Apple silicon Mac with **macOS 26 or later**. Typing and local app/site commands work without a cloud key. Longer AI tasks need a configured provider key.

1. Download **`Windwake-0.0.4-arm64.dmg`** (or the matching release version) from [Releases](https://github.com/NullKindLabs/windwake/releases/latest).
2. Open it and drag **Windwake** into **Applications**.
3. Open Windwake. Builds are **not notarized by Apple**, so macOS blocks the first launch. Go to **System Settings → Privacy & Security → Open Anyway**.
4. Grant **Accessibility** access for tasks, and **Microphone** access only if you want voice.
5. Configure your AI provider in Settings (see [Provider setup](#provider-setup)).

To verify the download, place `SHA256SUMS.txt` next to the DMG and run:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

> **Upgrading from Openfall.** Windwake intentionally preserves `CFBundleIdentifier` (`app.openfall.desktop`), the executable name (`Openfall`), the local signing identity (`Openfall Local Signing`), Keychain service/account entries, `UserDefaults` preferences, and `~/Library/Application Support/Openfall/workflows.json` so existing permissions, saved keys, and workflows survive upgrades.

## Provider setup

- **OpenCode Go** (default coding plan), **OpenCode Console** (pay-as-you-go), and optional **Sign in with ChatGPT** (`Sources/OpenfallCore/ChatGPTAuth.swift`, `ResponsesClient.swift`) are kept independent. Windwake never switches plans, providers, or models automatically on failure or when a saved model disappears.
- **With a key of your own**: OpenAI, Anthropic, Google Gemini, OpenRouter, Groq, Mistral and DeepSeek (Settings → AI). Each keeps its own key, and all of them stream, so that work begins with the first words of a reply.
- **A server of your own**: any address that speaks the OpenAI format, such as LM Studio or Ollama on this Mac (`http://localhost…`) or an `https` one elsewhere. It is not counted as spending. With **This Mac only**, a server elsewhere is not used.
- OpenCode keys are stored in your macOS Keychain (under the preserved `app.openfall.desktop` service) only when you press **Save**; without Save, keys stay in memory until Windwake quits. ChatGPT uses the browser OAuth PKCE S256 flow with loopback callback only, `store: false` streaming Responses inference, and Keychain token storage per profile — never importing Codex credentials or proxying web sessions.
- Model catalogs are fetched dynamically from OpenCode (`go/v1/models`, `v1/models`) and OpenAI (`/v1/models`) with search, caching, stale indicators, typed errors, and manual exact-ID entry. Keep the AI reasoning model choice separate from local speech transcription.
- Missing provider credentials do **not** disable typing or local commands (`open Calculator`, known sites, web searches).

## Local speech (Afterquill, Parakeet and TinyASR)

- Windwake replaces Hex with a pinned, **transcription-only Afterquill + Parakeet** package bundled by default at `Contents/Resources/speech/` (`hewn`, `whisper-cli`, `hewn-whisper-helper`, `parakeet-cli`, `LICENSES.txt`, `manifest.json`). No `llama-completion`, no `parakeet-server`, and no model weights are bundled in the app.
- **Whisper (default):** powered by pinned `whisper.cpp` `v1.9.6` + `hewn`. Speech models are downloaded or imported only on your explicit action. Curated options: **Whisper Small (q5_1, multilingual)** default (~190 MB download) and **Whisper Large v3 (q5_0, multilingual)** (~1.08 GB download).
- **English on Apple silicon:** choose Afterquill’s Parakeet TDT GGML model under Voice. The bundled helper keeps the model warm between requests. Windwake can reuse the model from Afterquill’s cache.
- **Single-language dictation:** the Voice language picker lists installed Afterquill TinyASR packs verified against the pinned catalog. This overrides your selected model while the pack is available. Keep a working base model selected. Silero runs inside TinyASR during transcription. Windwake still uses its own pause detector to decide when the command ends. Use Whisper for mixed-language requests.
- **Parakeet GGUF (bundled by default):** powered by pinned `mudler/parakeet.cpp` `v0.6.1` (`5c9b0fb`, MIT) built from source with pinned `ggml` (`e705c5f`, MIT) and embedded Metal shaders on Apple silicon. Supports user-supplied **Parakeet GGUF (`.gguf`)** models (e.g. `mudler/parakeet-cpp-gguf` TDT v2/v3, CTC, RNN-T, EOU; model weights keep their upstream licenses such as CC-BY-4.0 or NVIDIA Open Model License). No Parakeet weights are bundled or auto-downloaded.
- **Parakeet limitations:** Parakeet **ONNX** (`sherpa-onnx-offline`) and Parakeet **CoreML** (`.mlmodelc`, `parakeet-coreml-cli`) are detected and validated in Settings, but their runtimes are **not** bundled by default in v0.0.4 (those formats still report `Runtime missing` unless optionally staged at build time). In addition, `parakeet-cli --json` v0.6.1 does not forward `--lang` or emit a detected language field, so `auto` transcripts carry a review-first uncertainty notice.
- Hex-specific Whisper/Parakeet preferences are migrated cleanly with a notice (`usesParakeet` removed; never silently substitutes Parakeet). Typing works without any speech model installed.
- Upstream note: Afterquill's `Cargo.toml` and `THIRD_PARTY_NOTICES.md` declare MIT licensing, though no standalone root `LICENSE` file is currently present in `NullKindLabs/afterquill` at pinned commit `caecd0c`.

## Permissions

| What | Why | When |
| --- | --- | --- |
| **Accessibility** | Read window controls/text, click and type for you | Needed for tasks |
| **Microphone** | Hear your spoken request | Only when voice is used |
| **Screen Recording** | Optional Screenshot, Live, or Adaptive capture and local-only replay | Only when you enable a capture mode (off by default; no audio) |
| *Ask before each new app or site* | Asks before every new app, address and unusual step | Off by default |
| *Ask before something serious* | Asks before paying, and before sending, deleting or running something you did not ask for | On by default |

Screen Recording is never requested in the default **Accessibility** mode.

## Privacy

**Not all processing is local.** Speech transcription and desktop control happen on this Mac, while longer AI tasks send text context to your chosen AI provider:

- **Audio stays on this Mac.** Spoken requests are transcribed locally and raw audio is never sent to your reasoning provider.
- **Task text leaves this Mac for AI tasks.** Your request, step history, and the readable text and control names of apps granted to the task are sent to your configured AI provider. For browser pages, **this includes off-screen page text**: short pages are sent whole, and pages over 18,000 characters pivot to the in-view portion with `(more above, scroll up to see it)` / `(more below, scroll to see it)` markers, plus up to 25 lines from the rest that match your request. If a task asks for an app that is not found, the names of your installed apps are sent so that the right one can be picked.
- **What you asked Windwake to remember about you** stays on this Mac and goes to your AI provider with your own requests, never with those of a coding agent. Passwords and codes are not taken.
- **Browser history is read in place, read-only, and never copied.** For longer tasks, up to five matching page titles and addresses go to your AI provider **without query or fragment**. You can turn this off in Settings.
- **Never sent without explicit authorization:** password field values (`AXSecureTextField`), contents of ungranted apps, contents of blocked apps (terminals, password managers, System Settings, Keychain Access, Windwake itself), raw audio, or recorded replay video. Video files are **never** uploaded.
- **Opt-in screen capture (`Accessibility`, `Screenshot`, `Live`, `Adaptive`):** Accessibility stays the default with zero Screen Recording prompt and zero image payloads. In Screenshot, Live, or Adaptive mode, ScreenCaptureKit captures only your chosen window/app/display with mandatory exclusions, bounded local change detection, **no audio**, and immediate teardown on Stop/Esc/end/error. Still frames leave this Mac **only** after explicit remote visual consent and only when the selected provider model explicitly advertises vision support in its catalog. Optional MP4 replay recording is off by default and stored privately on this Mac (`0700`/`0600`) for local replay only.
- **Background tasks have a browser of their own.** It has its own cookies, separate from Safari and your other browsers, and is signed in only where you signed in through **Show**. The page text goes to your AI provider as in any other task; passwords never do.
- **Facts you ask for** in a longer request ("the weather in Rome") are looked up with your AI provider's own web search, or, when it has none, in a hidden page without cookies that begins on DuckDuckGo. Only that question is sent there; a request that names a PIN or password never gets its number or password searched for.
- **Pointing** reads the one thing under the pointer, and text you have selected, only when your request says “this” or a word like it. That goes to your AI provider with the request; never from a blocked app or a password field.
- **What you teach by doing** stays on this Mac: the names of what you clicked, the menu commands, the pages you went to and the text you left in fields. No single keys, no passwords, codes or card numbers, and nothing at all from blocked apps. A sign shows for as long as you are watched, and you can take out any step in Settings → Saved. When a saved way no longer fits, its steps go to your AI provider to find the new one.
- **Coding agents** you let in get the text of the apps you allow, and send it to their own provider. It is off by default, only programs of your own user account on this Mac can ask, and nothing listens on the network.
- **What was spent** is worked out and kept on this Mac.
- **Watching a window** sends its text to your AI provider when it changed, less and less often (once a minute in the end), for up to eight hours or until you end it.
- **Saved requests and mini apps stay on this Mac**, readable for you alone. A mini app cannot reach the network, your files or other apps.
- **No telemetry or Windwake account.**

Text on a web page or inside an app can contain prompt injections meant to mislead an AI model. `AgentPolicy` enforces hard rules in code to guard against mistakes; it is not a sandbox.

## Keyboard and voice

| Do this | To |
| --- | --- |
| `⌥Space` | Open or close the strip; during a task, open its field |
| `Return` | Run the typed request |
| `Esc` | Stop the running task, drop the request, or close the strip |
| `⌘,` | Open Settings |
| `⌘W` | Close the strip, or hide the window |
| Say “stop” | Stop the running task |
| Say “next” or “done” | Go on, while you are shown how to do something |
| Say “never mind” | Drop the request |
| Say “close” | Close the strip |
| Say “undo”, “new tab”, “scroll down”, “volume up”… | Do just that, at once |

A spoken “yes” never approves a confirmation prompt.

## Architecture

```mermaid
flowchart LR
    You["Voice or typing"] --> Bar["Request bar"]
    Speech["Local speech transcription\n(on device, audio never uploaded)"] --> Bar
    Bar -->|app, site, web search| Open["Runs locally"]
    Bar -->|multi-step task| Loop["Agent loop"]
    Loop --> Read["Read window controls/text\nmacOS Accessibility only"]
    Read --> Model["Configured AI provider\n(text only, no images)"]
    Model --> Policy["AgentPolicy\nallow · ask · refuse"]
    Policy --> Act["Verified AX steps"]
    Act --> Read
```

Internal Swift module names and paths are intentionally preserved for upgrade compatibility:
- `Sources/OpenfallCore`: loop, policy rules, prompt/context builders, site matching, and request intake (no UI).
- `Sources/Openfall`: SwiftUI app, Accessibility world (`DesktopWorld.swift`, `Desktop.swift`, `ScreenChanges.swift`), browser history reader, and local speech bridge.

## Build from source

You need Swift 6.2 or later, Xcode 26 / Command Line Tools, and the macOS 26 SDK on Apple silicon.

```sh
scripts/check-privacy.sh     # offline static privacy & upgrade-identity audit (Linux & macOS)
swift run OpenfallChecks     # offline Swift tests
scripts/setup-signing.sh     # once: creates "Openfall Local Signing" to preserve Accessibility across rebuilds
scripts/build-app.sh         # .build/Windwake.app (executable: Contents/MacOS/Openfall)
scripts/build-dmg.sh         # .build/Windwake-VERSION-arm64.dmg and SHA256SUMS.txt
```

Set `VERSION` for a specific build (for example, `VERSION=0.0.4 scripts/build-app.sh && VERSION=0.0.4 scripts/build-dmg.sh`) and `DIST_DIR=dist` on `build-dmg.sh` to collect the DMG and `SHA256SUMS.txt`. `.github/workflows/ci.yml` runs the static privacy audit on Linux and the offline checks + DMG build on an Apple silicon `macos-26` runner. Pushing a `v*` tag triggers `.github/workflows/release.yml` to build and publish `Windwake-<version>-arm64.dmg` and `SHA256SUMS.txt` (manual `workflow_dispatch` builds `0.0.1-dev` without publishing). Release builds are signed with the project's free self-signed certificate, so permissions and the saved login survive updates; pull-request builds are ad hoc.

See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) for development checks, privacy architecture, upgrade identity details, and the macOS release gate.

## Limits

- Apple silicon and macOS 26 only.
- In **Accessibility** mode (default), apps that expose little or no Accessibility tree (games, custom canvases) cannot be reliably controlled; Windwake asks for guidance or stops instead of guessing coordinates. Enabling **Screenshot**, **Live**, or **Adaptive** mode adds opt-in visual capture subject to Screen Recording permission, exclusions, remote consent, and a vision-capable model.
- Live capture is task-scoped and bounded (local change detection and frame sampling; no audio). Optional local MP4 replay recording is capped by duration/storage and never uploaded.
- Builds are not notarized.
- Speech helper (`scripts/build-speech-helper.sh`) requires Apple silicon build prerequisites (`cmake >= 3.20`, `git`, Rust/cargo, Xcode CLT) and upstream root `LICENSE` follow-up in `NullKindLabs/afterquill`.
- Parakeet support includes Afterquill GGML and **GGUF (`.gguf`)** via pinned `parakeet-cli` (`mudler/parakeet.cpp` `v0.6.1`); Parakeet ONNX (`sherpa-onnx-offline`) and CoreML (`.mlmodelc`, `parakeet-coreml-cli`) are detected but not bundled by default. `parakeet-cli --json` v0.6.1 omits language detection and does not accept `--lang` in JSON file mode, so `auto` transcripts ask for review before running.
- Repository is [`NullKindLabs/windwake`](https://github.com/NullKindLabs/windwake); internal Swift module/bundle identifiers remain preserved for upgrade compatibility.

## License

[MIT](LICENSE) · Copyright © 2026 [NullKindLabs](https://github.com/NullKindLabs)
