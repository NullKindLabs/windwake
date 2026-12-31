# What runs where

| | macOS | Windows 11 | Linux |
| --- | --- | --- | --- |
| App | `Windwake.app` (`Sources/`, Swift) | `desktop/` (Python, PySide6) | `desktop/` (Python, PySide6) |
| Chip | Apple silicon | x64 | x64 |
| Built on | `macos-26` | `windows-2025` (a server, not a Windows 11 PC) | `ubuntu-24.04` |
| Workflow | [`ci.yml`](../.github/workflows/ci.yml), [`release.yml`](../.github/workflows/release.yml) | [`desktop.yml`](../.github/workflows/desktop.yml) | [`desktop.yml`](../.github/workflows/desktop.yml) |
| Releases | Every `v*` tag | **Test builds only** | **Test builds only** |

The Mac app is the whole of Windwake; what it does and where its limits are is in the [README](../README.md).
The Windows and Linux app is a smaller one of its own: what works there, and what does not, is in
[desktop/README.md](../desktop/README.md), and how to build it in [desktop/BUILD.md](../desktop/BUILD.md).

## Only on the Mac

- Listening for a name, live words, work that begins while you speak, answers read aloud
- Several apps at once, arranging windows, drawing on the screen, rings that show where to click
- “Show numbers” and clicking by number
- Pictures of the screen for the model, and local recordings
- Saved requests, times, watching a window, teaching by doing, mini apps, background pages
- What you asked it to remember, apps and sites of your own that are off limits, and *Only look*
- Sign in with ChatGPT, the model on this computer, a daily spending limit
- Letting coding agents use the computer

## Not tried by hand yet

The checks for Windows and Linux run without a real desktop. These need a person and a real machine:

- Windows: the microphone, reading and clicking in real apps, apps that run as administrator (they are out of
  reach by design), the installer
- Linux: Wayland's permission for keys, GNOME and KDE differences, apps with a poor accessibility tree
- Both: screen readers and high contrast in Windwake's own windows
