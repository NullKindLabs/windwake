#!/usr/bin/env bash
set -euo pipefail

# Offline static privacy, gated-capture, and upgrade-identity check.
# Safe to run on both Linux and macOS without Swift, network access, or live apps.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"

python3 - "$root" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
failures: list[str] = []
notes: list[str] = []

def fail(msg: str) -> None:
    failures.append(msg)

def read(rel: str) -> str:
    return (root / rel).read_text(encoding="utf-8")

# 1. ScreenCaptureKit must stay isolated behind ScreenCaptureService/Controller,
#    with zero audio capture, zero legacy CGWindowListCreateImage, and strict gating.
prod_files: list[Path] = []
for base in ("Sources/OpenfallCore", "Sources/Openfall"):
    for path in sorted((root / base).glob("*.swift")):
        name = path.name
        if name.endswith("Smoke.swift") or name == "ScreenCheck.swift":
            continue
        prod_files.append(path)

allowed_sck_files = {
    "Sources/Openfall/ScreenCaptureService.swift",
    "Sources/Openfall/ScreenCaptureController.swift",
}
forbidden_capture_everywhere = [
    r"\bCGWindowListCreateImage\b",
    r"\bCGDisplayCreateImage\b",
    r"\bAVCaptureVideoDataOutput\b",
    r"\bAVCaptureAudioDataOutput\b",
]
sck_only_patterns = [
    r"\bimport\s+ScreenCaptureKit\b",
    r"\bSCShareableContent\b",
    r"\bSCScreenshotManager\b",
    r"\bSCRecordingOutput\b",
    r"\bSCContentSharingPicker\b",
    r"\bCGImageDestination\b",
]
def strip_swift_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"//.*", "", text)
    return text

for path in prod_files:
    raw = path.read_text(encoding="utf-8")
    code = strip_swift_comments(raw)
    rel = path.relative_to(root).as_posix()
    for pat in forbidden_capture_everywhere:
        if re.search(pat, code):
            fail(f"{rel}: forbidden capture API matched /{pat}/")
    if rel not in allowed_sck_files:
        for pat in sck_only_patterns:
            if re.search(pat, code):
                fail(f"{rel}: ScreenCaptureKit API /{pat}/ must stay isolated inside ScreenCaptureService.swift / ScreenCaptureController.swift")
    if "CGWindowListCopyWindowInfo" in code and "kCGWindowName" in code:
        fail(f"{rel}: CGWindowListCopyWindowInfo must not read kCGWindowName (triggers Screen Recording / leaks titles)")

capture_service = strip_swift_comments(read("Sources/Openfall/ScreenCaptureService.swift"))
for token in (
    "config.capturesAudio = false",
    "config.captureMicrophone = false",
    "guard outputType == .screen",
    "CGPreflightScreenCaptureAccess()",
):
    if token not in capture_service:
        fail(f"Sources/Openfall/ScreenCaptureService.swift: missing safety guard '{token}'")

capture_core = strip_swift_comments(read("Sources/OpenfallCore/ScreenCapture.swift"))
for token in (
    "mode: ObservationMode = .accessibility",
    "localReplayRecordingEnabled: Bool = false",
    "public var capturesAudio: Bool { false }",
    "public var allowsVideoUpload: Bool { false }",
    "public var allowsUnseenFrameUpload: Bool { false }",
):
    if token not in capture_core:
        fail(f"Sources/OpenfallCore/ScreenCapture.swift: missing safety default '{token}'")

visual_consent = strip_swift_comments(read("Sources/OpenfallCore/VisualConsent.swift"))
if "public enum VisualUploadGate" not in visual_consent or "init(\n    frame: CapturedFrame," not in visual_consent:
    fail("Sources/OpenfallCore/VisualConsent.swift: AuthorizedVisualFrame must remain module-internal behind VisualUploadGate")
if "videoUploadForbidden" not in visual_consent:
    fail("Sources/OpenfallCore/VisualConsent.swift: missing videoUploadForbidden upload gate guard")

# 2. Text-only core prompt/planner builders must not carry image/audio/video payload keys.
#    Authorized multimodal payloads live strictly inside VisualConsent.swift (VisualRequestBuilder).
forbidden_payload_keys = [
    r'"image_url"',
    r'"input_image"',
    r'"data:image/',
    r'"screenshot"',
    r'"audio_url"',
    r'"input_audio"',
    r'"video_url"',
    r'"input_video"',
]
for path in sorted((root / "Sources/OpenfallCore").glob("*.swift")):
    if path.name in ("VisualConsent.swift", "ScreenCapture.swift"):
        continue
    code = strip_swift_comments(path.read_text(encoding="utf-8"))
    rel = path.relative_to(root).as_posix()
    for pat in forbidden_payload_keys:
        if re.search(pat, code):
            fail(f"{rel}: unexpected media payload token matched /{pat}/ outside VisualConsent.swift")

# 3. Preserved upgrade identity & Keychain invariants.
build_app = read("scripts/build-app.sh")
build_dmg = read("scripts/build-dmg.sh")
for label, text in (("scripts/build-app.sh", build_app), ("scripts/build-dmg.sh", build_dmg)):
    if "app.openfall.desktop" not in text:
        fail(f"{label}: missing preserved CFBundleIdentifier app.openfall.desktop")
    if "NSScreenCaptureUsageDescription" not in text:
        fail(f"{label}: must declare/verify NSScreenCaptureUsageDescription for opt-in ScreenCaptureKit modes")
    for usage_key in (
        "NSRemindersFullAccessUsageDescription",
        "NSCalendarsFullAccessUsageDescription",
        "NSAppleEventsUsageDescription",
    ):
        if usage_key not in text:
            fail(f"{label}: must declare/verify {usage_key} for direct macOS tools")

if "Openfall Local Signing" not in build_app:
    fail("scripts/build-app.sh: missing preserved local signing identity 'Openfall Local Signing'")
if "<string>Openfall</string>" not in build_app:
    fail("scripts/build-app.sh: missing preserved CFBundleExecutable 'Openfall'")
if "<string>Windwake</string>" not in build_app:
    fail("scripts/build-app.sh: missing Windwake bundle name")

openfall_swift = "\n".join(p.read_text(encoding="utf-8") for p in sorted((root / "Sources/Openfall").glob("*.swift")))
if '"app.openfall.desktop"' not in openfall_swift:
    fail("Sources/Openfall: missing preserved Keychain/bundle identity 'app.openfall.desktop'")

# 4. Browser history must remain read-only, in place.
browser_history = read("Sources/Openfall/BrowserHistory.swift")
for token in ("SQLITE_OPEN_READONLY", "mode=ro&immutable=1"):
    if token not in browser_history:
        fail(f"Sources/Openfall/BrowserHistory.swift: missing read-only invariant '{token}'")

# 5. Desktop observation must guard Accessibility permission and secure input.
desktop_world = read("Sources/Openfall/DesktopWorld.swift")
for token in ("AXIsProcessTrusted()", "AXSecureTextField", "IsSecureEventInputEnabled()"):
    if token not in desktop_world:
        fail(f"Sources/Openfall/DesktopWorld.swift: missing safety guard '{token}'")
if "insufficient Accessibility context" not in desktop_world:
    fail("Sources/Openfall/DesktopWorld.swift: missing empty AX tree safeguard")

# 6. Truthful privacy disclosures (no false "all processing is local" claim).
readme = read("README.md")
if re.search(r"(?<!not\s)all processing is local|(?<!not\s)everything stays on (this|your) mac", readme, re.I):
    fail("README.md: must not claim all processing is local")
for required_phrase in ("off-screen", "browser history", "without query or fragment", "Accessibility"):
    if required_phrase.lower() not in readme.lower():
        fail(f"README.md: privacy disclosure missing '{required_phrase}'")
if re.search(r"all processing is local|everything stays on (this|your) mac", build_app, re.I):
    fail("scripts/build-app.sh: Info.plist usage string must not claim all processing is local")
if "NullKindLabs/openfall" in readme:
    fail("README.md: still references legacy repository URL NullKindLabs/openfall")
if "https://github.com/NullKindLabs/windwake/releases/latest" not in readme:
    fail("README.md: missing canonical Releases URL for NullKindLabs/windwake")

# 7. Privacy fixture suite presence and main.swift wiring check (note only while split across agents).
privacy_tests = root / "Tests/OpenfallCoreTests/PrivacyTests.swift"
if not privacy_tests.is_file():
    fail("Tests/OpenfallCoreTests/PrivacyTests.swift is missing")
else:
    main_swift = read("Tests/OpenfallCoreTests/main.swift")
    if "PrivacyTests().all()" not in main_swift:
        notes.append("NOTE: Tests/OpenfallCoreTests/main.swift has not yet registered `try await PrivacyTests().all()` (owned by test integrator).")
screen_capture_tests = root / "Tests/OpenfallCoreTests/ScreenCaptureTests.swift"
if not screen_capture_tests.is_file():
    fail("Tests/OpenfallCoreTests/ScreenCaptureTests.swift is missing")
else:
    main_swift = read("Tests/OpenfallCoreTests/main.swift")
    if "ScreenCaptureTests().all()" not in main_swift:
        notes.append("NOTE: Tests/OpenfallCoreTests/main.swift has not yet registered `try await ScreenCaptureTests().all()`.")

# 8. Brand icon/hero SVG sanity (no legacy Openfall label or arrow artwork in updated SVGs).
for svg_rel in ("assets/windwake/icon.svg", "assets/windwake/icon-template.svg", "assets/openfall/icon.svg", "assets/github/hero.svg"):
    svg_path = root / svg_rel
    if not svg_path.is_file():
        fail(f"{svg_rel} is missing")
        continue
    svg_text = svg_path.read_text(encoding="utf-8")
    if "Openfall" in svg_text:
        fail(f"{svg_rel}: still contains 'Openfall' label")

# 9. Updates: Sparkle stays out of the app until the user starts an update, only the official releases
#    are accepted, and the requests say nothing about the user or the Mac.
for path in sorted((root / "Sources").glob("*/*.swift")):
    rel = path.relative_to(root).as_posix()
    code = strip_swift_comments(path.read_text(encoding="utf-8"))
    if rel != "Sources/WindwakeInstaller/Installer.swift" and re.search(r"\bimport\s+Sparkle\b", code):
        fail(f"{rel}: only Sources/WindwakeInstaller may import Sparkle, or it is loaded at every start")
    # What only checks may change is not in a build that people get.
    shipped = re.sub(r"(?ms)^\s*#if DEBUG\b.*?^\s*#endif", "", code)
    if re.search(r"WINDWAKE_CHECK_(RELEASES|UPDATE|NEW|SOCKET)", shipped):
        fail(f"{rel}: a WINDWAKE_CHECK_ override outside #if DEBUG")
    if re.search(r"\bURLSession(Configuration)?\b", code) and rel not in {
        "Sources/OpenfallCore/HTTPTransport.swift",
        "Sources/OpenfallCore/LlamaServer.swift",
        "Sources/Openfall/LocalModel.swift",
        "Sources/Openfall/Updater.swift",
    }:
        fail(f"{rel}: network code outside the files that are known to have it")
if "Sparkle" in read("Package.swift") or "WindwakeInstaller" in read("Package.swift"):
    fail("Package.swift: the app must not be linked to Sparkle or to the library around it")

releases = "https://github.com/NullKindLabs/windwake/releases"
app_update = read("Sources/OpenfallCore/AppUpdate.swift")
for rel, text in (("Sources/OpenfallCore/AppUpdate.swift", app_update), ("scripts/update-feed.mjs", read("scripts/update-feed.mjs"))):
    # The name of Sparkle's words in the list looks like an address, but nobody goes there.
    addresses = set(re.findall(r'(?<!xmlns:sparkle=)"(https?://[^"]*)"', text))
    if addresses != {releases}:
        fail(f"{rel}: updates come from {releases} and nowhere else (found {sorted(addresses)})")
if 'host == "github.com" || host.hasSuffix(".githubusercontent.com")' not in app_update or 'url.scheme == "https"' not in app_update:
    fail("Sources/OpenfallCore/AppUpdate.swift: a request for the list may be passed on only to GitHub, over https")
updater = strip_swift_comments(read("Sources/Openfall/Updater.swift"))
if re.search(r"https?://", read("Sources/Openfall/Updater.swift")):
    fail("Sources/Openfall/Updater.swift: addresses belong into UpdateSource")
if set(re.findall(r'forHTTPHeaderField: "([^"]+)"', updater)) != {"User-Agent", "Accept-Language", "If-None-Match", "ETag"}:
    fail("Sources/Openfall/Updater.swift: the request says more, or less, than what docs/updates.md tells")
for token in (
    "URLSessionConfiguration.ephemeral",
    "settings.httpCookieStorage = nil",
    "settings.urlCache = nil",
    'setValue("Windwake", forHTTPHeaderField: "User-Agent")',
    "UpdateSource.mayFollow(request.url) ? request : nil",
):
    if token not in updater:
        fail(f"Sources/Openfall/Updater.swift: missing '{token}'")
installer = strip_swift_comments(read("Sources/WindwakeInstaller/Installer.swift"))
for token in (
    "cookieAcceptPolicy = .never",
    "httpShouldHandleCookies = false",
    'userAgentString = "Windwake"',
    "allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }",
    "sendSystemProfile: false",
):
    if token not in installer:
        fail(f"Sources/WindwakeInstaller/Installer.swift: missing '{token}'")
for key, value in (
    ("SURequireSignedFeed", "<true/>"),
    ("SURequireFeedBundleIdentifier", "<true/>"),
    ("SUVerifyUpdateBeforeExtraction", "<true/>"),
    ("SUSignedFeedFailureExpirationInterval", "<integer>0</integer>"),
    ("SUAllowsPackageUpdates", "<false/>"),
    ("SUEnableAutomaticChecks", "<false/>"),
):
    if not re.search(rf"<key>{key}</key>\s*{re.escape(value)}", build_app):
        fail(f"scripts/build-app.sh: Info.plist must have {key} {value}")
for key in ("SUFeedURL", "SUEnableSystemProfiling", "NSAllowsArbitraryLoads", "NSExceptionDomains"):
    if f"<key>{key}</key>" in build_app:
        fail(f"scripts/build-app.sh: Info.plist must not have {key}")

# The private key is read in one step of the publish job, and nowhere else.
workflows = {path.name: path.read_text(encoding="utf-8") for path in (root / ".github/workflows").glob("*.y*ml")}
for name, text in workflows.items():
    if name != "release.yml" and "UPDATE_PRIVATE_KEY" in text:
        fail(f".github/workflows/{name}: must not use the private update key")
before, _, publish = workflows["release.yml"].partition("\n  publish:\n")
if "UPDATE_PRIVATE_KEY" in before or publish.count("secrets.WINDWAKE_UPDATE_PRIVATE_KEY") != 1:
    fail(".github/workflows/release.yml: only one step of the publish job may read the private update key")

# 10. Cross-workstream awareness notes (non-failing until sibling agents finish).
agent_policy = read("Sources/OpenfallCore/AgentPolicy.swift")
if '"windwake"' not in agent_policy.lower():
    notes.append("NOTE: Sources/OpenfallCore/AgentPolicy.swift blockedApps does not yet include \"windwake\".")
installed_apps = read("Sources/Openfall/InstalledApps.swift")
if "Windwake" not in installed_apps:
    notes.append("NOTE: Sources/Openfall/InstalledApps.swift isOpenfall() does not yet exclude \"Windwake\".")

for note in notes:
    print(note)

if failures:
    print("FAIL privacy checks:", file=sys.stderr)
    for item in failures:
        print(f"  - {item}", file=sys.stderr)
    sys.exit(1)

print(f"PASS privacy static audit ({len(prod_files)} production Swift files checked, gated ScreenCaptureKit, no audio/video uploads)")
PY
