"""Qt application bootstrap: Home window, compact bar, tray and settings."""

from __future__ import annotations

import sys
from typing import Optional

from PySide6.QtCore import QEvent, QObject, QTimer, Qt
from PySide6.QtGui import QAction, QKeySequence, QShortcut
from PySide6.QtWidgets import QApplication, QDialog, QMenu, QSystemTrayIcon, QWidget

from .controller import AppController
from .home_window import HomeWindow
from .icons import windwake_icon
from .quick_bar import QuickBarWindow
from .theme import apply_app_theme, theme


def create_application(argv: Optional[list[str]] = None) -> QApplication:
    app = QApplication.instance()
    if app is None:
        app = QApplication(list(argv or sys.argv))
    app.setApplicationName("Windwake")
    app.setApplicationDisplayName("Windwake")
    app.setOrganizationName("NullKindLabs")
    app.setDesktopFileName("windwake")
    app.setWindowIcon(windwake_icon())
    app.setQuitOnLastWindowClosed(False)
    apply_app_theme(app)
    theme()
    return app


class _WindowLifecycle(QObject):
    def __init__(self, app: QApplication, controller: AppController, home: HomeWindow, tray: Optional[QSystemTrayIcon]) -> None:
        super().__init__(home)
        self._app = app
        self._controller = controller
        self._home = home
        self._tray = tray
        self._shutting_down = False
        self._tray_notice_shown = False
        home.installEventFilter(self)

    def shutdown(self) -> None:
        if self._shutting_down:
            return
        self._shutting_down = True
        try:
            self._controller.shutdown()
        except Exception:
            pass
        if self._tray is not None:
            try:
                self._tray.hide()
            except Exception:
                pass
        self._app.quit()

    def eventFilter(self, obj, event) -> bool:  # noqa: N802
        if obj is self._home and event.type() == QEvent.Type.Close:
            if self._tray is not None and self._tray.isVisible() and not self._shutting_down:
                event.ignore()
                self._home.hide()
                if not self._tray_notice_shown:
                    self._tray_notice_shown = True
                    try:
                        self._tray.showMessage("Windwake is still running", "Use the tray icon or Ctrl+Alt+Space to open the bar.", windwake_icon(), 3500)
                    except Exception:
                        pass
                return True
            self.shutdown()
            return True
        return super().eventFilter(obj, event)


def _make_tray(app: QApplication, controller: AppController, home: HomeWindow, bar: QuickBarWindow, open_settings):
    if not QSystemTrayIcon.isSystemTrayAvailable():
        return None
    tray = QSystemTrayIcon(windwake_icon(), home)
    tray.setToolTip("Windwake")
    menu = QMenu(home)
    show_action = QAction("Show Windwake", menu)
    show_action.triggered.connect(lambda: (home.show(), home.raise_(), home.activateWindow()))
    bar_action = QAction("Open the bar", menu)
    bar_action.triggered.connect(bar.toggle)
    settings_action = QAction("Settings…", menu)
    settings_action.triggered.connect(lambda: open_settings(""))
    quit_action = QAction("Quit Windwake", menu)
    menu.addAction(show_action)
    menu.addAction(bar_action)
    menu.addAction(settings_action)
    menu.addSeparator()
    menu.addAction(quit_action)
    tray.setContextMenu(menu)
    tray.activated.connect(lambda reason: (home.show(), home.raise_(), home.activateWindow()) if reason == QSystemTrayIcon.ActivationReason.Trigger else None)
    tray.show()
    return tray, menu, quit_action


class Windows:
    """The app's windows and what keeps them alive."""

    def __init__(self, argv: Optional[list[str]] = None) -> None:
        self.app = create_application(argv)
        self.controller = AppController()
        self.home = HomeWindow(self.controller)
        self.bar = QuickBarWindow(self.controller)
        self._settings: Optional[QDialog] = None
        self.home.openSettingsRequested.connect(self.open_settings)
        self.bar.openSettingsRequested.connect(self.open_settings)
        self.controller.barToggleRequested.connect(self.bar.toggle)

        # Window shortcuts keep Ctrl+Alt+Space working inside Windwake even on Wayland,
        # where a global shortcut has to be allowed first.
        for window in (self.home, self.bar):
            self._shortcut("Ctrl+Alt+Space", window, self.bar.toggle)
        self._shortcut("Ctrl+W", self.home, self.home.close)
        tray = _make_tray(self.app, self.controller, self.home, self.bar, self.open_settings)
        self.tray, self._tray_menu, quit_action = tray if tray is not None else (None, None, None)
        self.lifecycle = _WindowLifecycle(self.app, self.controller, self.home, self.tray)
        self._shortcut("Ctrl+Q", self.home, self.lifecycle.shutdown, Qt.ShortcutContext.ApplicationShortcut)
        if quit_action is not None:
            quit_action.triggered.connect(self.lifecycle.shutdown)
        self.app.aboutToQuit.connect(self.lifecycle.shutdown)

    @staticmethod
    def _shortcut(keys: str, window: QWidget, action, context=Qt.ShortcutContext.WindowShortcut) -> None:
        shortcut = QShortcut(QKeySequence(keys), window)
        shortcut.setContext(context)
        shortcut.activated.connect(action)

    def open_settings(self, page: str = "") -> None:
        if self._settings is None:
            from .settings_dialog import SettingsDialog

            self._settings = SettingsDialog(self.controller, page or "general", self.home)
        elif page:
            self._settings.select_page(page)
        self._settings.show()
        self._settings.raise_()
        self._settings.activateWindow()


def build(argv: Optional[list[str]] = None) -> Windows:
    windows = Windows(argv)
    windows.home.show()
    windows.app.processEvents()
    return windows


def run(argv: Optional[list[str]] = None) -> int:
    return int(build(argv).app.exec())
