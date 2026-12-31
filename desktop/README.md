# Windwake for Windows 11 and Linux

Say it or type it, and your computer does it. This folder holds the Windows and Linux app (Python and
PySide6); the macOS app lives in `Sources/`. How to build, test and package it: [BUILD.md](BUILD.md).
What each system can and cannot do: [../docs/platform-support.md](../docs/platform-support.md).

These are **test builds**: unsigned, and not yet tried on many real machines.

## Use it

| Do this | Result |
| --- | --- |
| `Ctrl+Alt+Space` | Open or close the bar |
| `Return` | Run the request, or send an answer |
| `Esc` | Stop the task, turn the microphone off, clear the text, or close the bar |
| Click the microphone | Talk; the request runs when you stop talking |
| Say "stop" | Stop the task |

- **At once, without an AI model:** "open Files", "scroll down", "undo", "next tab", "louder",
  "search for ...", "what is 15% of 8,500", and pages of your own browser history ("open my CI dashboard").
  Keys go to the app you were in.
- **Everything else** goes to the model you chose: one on this computer (Ollama, llama.cpp), OpenCode, or any
  HTTPS service that speaks the OpenAI chat format. Windwake never changes the provider or model by itself.

## How a task runs

1. Windwake reads the window in front through the accessibility tree (AT-SPI on Linux, UI Automation on
   Windows). It takes no screenshots.
2. The model answers with up to eight steps and with what the screen will show at the end. The first steps start
   while the reply is still arriving. When the screen shows the end, no second model call is made.
3. Code checks every step before it runs. The screen is read again when it has changed or the step needs it.
4. A step that may or may not have happened is never simply repeated.

Windwake asks before it pays, and before it sends, deletes or runs something you did not ask for. Settings has a
switch for this and one to ask before each new app or site. **You decide** hands a question back to the model. A
spoken "yes" never allows a step. Without an answer a permission counts as no after three minutes.

Off limits, always: password fields, password managers, terminals, system settings, registry editors, addresses
with a password in them, and public addresses without HTTPS. This is a **guard against mistakes, not a sandbox**:
watch what it does.

## Privacy

- **Stays on this computer:** sound (written to a private temporary file, transcribed by `whisper-cli`, deleted),
  the commands above, your history, and everything when you use a local model.
- **Goes to a cloud provider you chose:** the request, the steps so far, and the text and control names of the
  apps the task may use; also up to five titles and addresses of your history that fit, without query strings.
- **Never sent:** password fields, blocked apps, apps the task may not use.
- Keys are kept in the Secret Service (Linux keyring) or the Windows Credential Manager. Without one they stay in
  memory until you quit. They are never written to a settings file.
- Nothing watches in the background: no always-on wake phrase, no polling, no telemetry.

## Limits

- **Speech is not included.** Install `whisper-cli` (whisper.cpp) and a ggml model, then set both in Settings,
  Voice.
- **Apps without accessibility** (games, canvases, some Electron apps) cannot be read. On GNOME turn it on with
  `gsettings set org.gnome.desktop.interface toolkit-accessibility true`.
- **Wayland:** keys and scrolling go through the RemoteDesktop portal, which asks you once per run. A global
  shortcut goes through the GlobalShortcuts portal and is bound in Settings, General. There is no pointer, so a
  control without an accessibility action cannot be pressed.
- **Windows:** windows of programs that run elevated (as administrator) cannot be read or used.
- One browser profile, the default browser, and no proxy settings.

## Where things are

```
windwake_desktop/
  core/      no Qt and no system calls: engine, plan and ahead (steps and early steps), policy, providers and
             http_line (streaming over one kept connection), local_commands, sites, speech, storage
  platform/  linux (AT-SPI, X11, portals), windows (UI Automation), audio, secrets, keys
  ui/        controller and the windows
tests/       run anywhere; the ones that need a real desktop run in CI
scripts/     package-linux.sh, package-windows.ps1, verify-linux-package.sh, generate_icons.py
```
