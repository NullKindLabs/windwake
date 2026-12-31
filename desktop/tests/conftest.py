import os
import sys
from pathlib import Path

import pytest

TESTS_DIR = Path(__file__).resolve().parent
DESKTOP = TESTS_DIR.parent
for entry in (str(DESKTOP), str(TESTS_DIR)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

os.environ.setdefault("WINDWAKE_TESTING", "1")


@pytest.fixture(autouse=True)
def _clean_provider_env(monkeypatch):
    for name in (
        "OPENCODE_API_KEY",
        "OPENCODE_GO_API_KEY",
        "OPENAI_API_KEY",
        "DEEPSEEK_API_KEY",
        "WINDWAKE_CLOUD_API_KEY",
        "WINDWAKE_LOCAL_API_KEY",
    ):
        monkeypatch.delenv(name, raising=False)


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    """On the CI machines a real-window test must run: there a skip is a failure."""
    outcome = yield
    report = outcome.get_result()
    if report.skipped and call.excinfo is not None and call.when in ("setup", "call"):
        marker = item.get_closest_marker("real_window")
        if os.environ.get("WINDWAKE_REQUIRE_PLATFORM_TESTS") and marker and sys.platform.startswith(marker.args[0]):
            report.outcome = "failed"
            report.longrepr = f"{item.nodeid} was skipped: {call.excinfo.value}"


def pytest_runtest_logreport(report):
    if report.failed and os.environ.get("GITHUB_ACTIONS") == "true":
        lines = str(report.longrepr).strip().splitlines()
        path, line, _ = report.location
        message = "%0A".join(text.replace("%", "%25") for text in lines[-6:])
        print(f"\n::error file=desktop/{path.replace(os.sep, '/').removeprefix('desktop/')},line={(line or 0) + 1},title={report.nodeid}::{message}")
