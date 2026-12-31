# Build and test the desktop app

Python 3.11 or newer. The app needs one package, `PySide6-Essentials`; Windows
adds `uiautomation`. The versions are pinned in `requirements*.txt`.

## Linux

```bash
sudo apt install python3-gi gir1.2-atspi-2.0 gir1.2-secret-1 libxtst6 libxcb-cursor0
desktop/scripts/dev-venv.sh                       # a venv that sees the system's PyGObject
PYTHON=desktop/.venv/bin/python desktop/scripts/test.sh
PYTHONPATH=desktop desktop/.venv/bin/python -m windwake_desktop
desktop/scripts/package-linux.sh                  # dist/linux: .tar.gz, .deb, SHA256SUMS.txt
desktop/scripts/verify-linux-package.sh           # starts the packaged app off screen
```

The real-window tests need GTK 4 (`gir1.2-gtk-4.0`) and an accessibility bus.
Without a desktop session: `dbus-run-session -- xvfb-run -a desktop/scripts/test.sh`.

## Windows 11

```powershell
python -m pip install -r desktop\requirements-dev.txt -r desktop\requirements-windows.txt
python -m pytest desktop\tests
$env:PYTHONPATH = "desktop"; python -m windwake_desktop
.\desktop\scripts\package-windows.ps1             # dist\windows: .zip, setup .exe, SHA256SUMS.txt
```

## What works on this computer

`windwake --self-check` starts the app off to the side and prints JSON: the
adapter, each capability and what is missing for it, how many milliseconds the
windows took and how much memory the app holds. It uses no network. On Windows,
`Windwake.exe --self-check report.json` writes a file, since the program has no
console.

## CI

`.github/workflows/desktop.yml` tests and packages both systems when `desktop/`
changes. It is separate from `ci.yml`, so the macOS build never waits for it.
It has read-only access, uses no secrets and publishes nothing: the packages are
unsigned test artifacts of the run, kept for 14 days.

The CI machines set `WINDWAKE_REQUIRE_PLATFORM_TESTS=1`: a test that needs a
real window fails there when it cannot reach one, instead of skipping.
