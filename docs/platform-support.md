# What works on which system

The macOS app (`Sources/`, SwiftUI) is the full app. The Windows and Linux app (`desktop/`, Python and PySide6) does
the core of it. Install and use: [root README](../README.md), [desktop/README.md](../desktop/README.md), and
[desktop/BUILD.md](../desktop/BUILD.md).

| | macOS | Windows 11 | Linux |
| --- | --- | --- | --- |
| Needs | macOS 26, Apple silicon | x64 | x64, X11 or Wayland |
| Builds | DMG from `release.yml` | test build from `desktop.yml` | test build from `desktop.yml` |
| Tested on | see [DEVELOPMENT.md](DEVELOPMENT.md) | `windows-2025` runner (a server, not a Windows 11 PC) | `ubuntu-24.04` runner, X11 under Xvfb |

Test builds are unsigned, are kept for 14 days with the workflow run, and are never published.

| | macOS | Windows and Linux |
| --- | --- | --- |
| Reads the screen | accessibility, and pictures where it has none | accessibility only |
| Several steps per model reply, early steps, plan proven on screen | yes | yes, a small form |
| Keys, apps, searches, sums and known sites without a model | yes | yes, fewer phrases |
| Local and cloud models, streaming | yes | yes, chat completions only; no sign-in with ChatGPT |
| Speech to text on the computer | built in | with your own `whisper-cli` and model |
| Hands-free wake phrase, spoken answers, clicking by number | yes | no |
| Global shortcut | yes | Windows, X11; Wayland through the portal |
| Rules: off limits, paying always asks, a spoken yes allows nothing | yes | yes |

## System limits

- **Linux, X11:** AT-SPI for reading, pressing and text; XTest for keys, wheel and pointer.
- **Linux, Wayland:** no pointer. Keys need the RemoteDesktop portal, a global shortcut the GlobalShortcuts portal.
- **Linux, apps:** toolkit accessibility has to be on; Settings, Permissions says whether it is.
- **Windows:** elevated windows are closed to a program that is not elevated.
- **Both:** the settings page Permissions shows what was really found on this computer.

## What the tests can and cannot show

The tests in `desktop/tests` run on any system. CI runs them on Linux and Windows, there also against a real GTK
window, a real X server, a stand-in portal and the real key store, and starts the packaged app once. Not covered by
any runner: a real Wayland desktop with its permission dialogs, a real microphone, a Windows 11 PC, and other
languages or screen scales. Try these by hand before calling a build ready.
