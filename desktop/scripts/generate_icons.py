#!/usr/bin/env python3
"""Render the app icon for packaging (off screen, no display needed): PNGs and a Windows .ico."""

import os
import sys
from pathlib import Path

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
DESKTOP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(DESKTOP))


def main() -> int:
    from PySide6.QtGui import QGuiApplication

    from windwake_desktop.ui.icons import windwake_pixmap

    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    app = QGuiApplication(["generate-icons"])
    targets = {f"windwake-{size}.png": size for size in (48, 128, 256)}
    if sys.platform == "win32":
        targets["windwake.ico"] = 256
    for name, size in targets.items():
        if not windwake_pixmap(size, 1.0).save(str(out / name)):
            print(f"error: could not write {name}", file=sys.stderr)
            return 1
    app.quit()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
