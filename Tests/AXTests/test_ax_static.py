#!/usr/bin/env python3
"""Static safety checks for the owned macOS accessibility integration."""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


def slice_between(text: str, start: str, end: str) -> str:
    first = text.find(start)
    if first < 0:
        raise AssertionError(f"missing start marker: {start}")
    second = text.find(end, first + len(start))
    if second < 0:
        raise AssertionError(f"missing end marker: {end}")
    return text[first:second]


def main() -> int:
    support = read("Sources/Openfall/AXSupport.swift")
    world = read("Sources/Openfall/DesktopWorld.swift")
    desktop = read("Sources/Openfall/Desktop.swift")

    for token in (
        "MSWebView2.framework",
        "Microsoft Edge Framework.framework",
        "AXEnhancedUserInterface",
        "AXManualAccessibility",
        "AXInitializationPolicy",
        "AXInitializationTracker",
        "AXFocusValidator",
        "AXSearchNavigation",
    ):
        assert token in support, f"AXSupport.swift missing {token}"

    assert "pageEngine(app)?.flag" in world, "pageFlag must use embedded-engine detection"
    assert "activatePageAccessibility" in world, "missing bounded activation"
    assert "recordPageRead" in world, "missing bounded reinspection"
    assert "AXInitializationTracker" in world, "DesktopWorld must use the bounded tracker"
    assert "searchFallbackID" in world, "missing safe search fallback control"
    assert "AXSupport.observationNotice" in world, "missing limitation notice"
    assert "AXSupport.searchFallbackNotice" in world, "missing fallback note"
    assert "AXFocusValidator.validate" in world, "fallback typing must validate focus"
    assert "Desktop.focusedControl" in world, "fallback must read live focused control"

    fallback = slice_between(
        world, "private func typeViaSearchFallback", "private func type("
    )
    for token in (
        "guard !submit else",
        "CharacterSet.newlines",
        "AXSupport.searchFallbackSubmitRefusal",
        "AXSupport.searchFallbackNewlineRefusal",
        "focusedSearchField",
        "CFEqual(current.element, element)",
        "try await type(text, submit: false",
    ):
        assert token in fallback, f"typeViaSearchFallback missing guard: {token}"
    assert "post(36" not in fallback, "fallback must never press Return"
    assert "post(53" not in fallback, "fallback must never send Escape"
    assert "submit: true" not in fallback, "fallback must never submit"

    focus = slice_between(world, "private func focusedSearchField", "private func focusSearchFallback")
    assert "try post(shortcut.keyCode" in focus, "focus fallback must use the known shortcut"
    assert "AXFocusValidator.validate" in focus, "focus fallback must validate focus"
    assert "IsSecureEventInputEnabled" in focus, "focus fallback must refuse secure input"
    assert "post(36" not in focus, "focus navigation must not press Return"

    assert "static func focusedControl" in desktop, "Desktop must expose live focused control helper"
    focused = slice_between(desktop, "static func focusedControl", "static func buttons")
    assert "kAXValueAttribute" not in focused, "focused control helper must not read values"
    assert "AXSecureTextField" in desktop, "secure fields must stay recognized"

    all_sources = support + world + desktop
    for forbidden in (
        "AXIsProcessTrustedWithOptions",
        "tccutil",
        "osascript",
        "System Events",
        "CGWindowListCreateImage",
    ):
        assert forbidden not in all_sources, f"forbidden permission/capture bypass: {forbidden}"

    print("PASS AX static integration safety checks")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError as error:
        print(f"FAIL {error}", file=sys.stderr)
        sys.exit(1)
