# v0.0.5 Realtime PR6 — idle CPU, TCC churn, and hot-path cleanup

Date: 2026-12-28
Scope (owned files): `Sources/Openfall/AppModel.swift`,
`Sources/Openfall/ProviderController.swift`, `Sources/Openfall/HomeWindow.swift`,
`FailureDiagnostics` in `Sources/Openfall/StatusPresentation.swift`, and the dedicated
status/UI test sections.

## Investigated signals

The reported macOS profile was **91.6% idle CPU** and **106 TCC log records/sec** while the app
was idle. This Linux host cannot run SwiftUI, TCC, or Instruments, so the investigation used the
render/status/account hot paths plus offline source checks and the existing standalone UI suites.
Evidence in owned code supports four amplifiers:

1. **Per-call regex compilation in `FailureDiagnostics.sanitize`.** Every sanitize call compiled
   nine `NSRegularExpression`s. `sanitize` is reached from rendering/status paths
   (`TaskPhase.from`, `QuickBarHintResolver`, `TaskPhase.classifyStopped`, `AgentCard`,
   `HistoryRow`, `HistoryStatus.from`), so repeated view evaluation turned into continuous regex
   compilation even when the text contained no secrets.
2. **Repeated render-time work in `HomeWindow`.** Each `body` evaluation recomputed `TaskPhase.from`
   through computed helpers (header, hero, footer), recomputed `bar.interaction`, and re-evaluated
   `model.missing` for the `.onChange` modifier and for every setup row. `HistoryRow` also
   recomputed `HistoryStatus.from` (including failure sanitization) for each property read while
   hover/expand state re-rendered. `bar.mic.level` was read directly in `HomeWindow`'s body, so
   live meter updates invalidated the whole window even though only the ribbon/badge needed it.
3. **Permission-check bursts in `AppModel`.** Accessibility notifications and
   `didBecomeActive` could both schedule full scans (Accessibility + microphone + screen-capture
   preflight) back-to-back, with no coalescing between pending checks. The cached
   `canControl`/`microphone` properties already kept view rendering off TCC, but event bursts could
   still multiply TCC records.
4. **Duplicate account/catalog synchronization in `ProviderController`.** `init()` and `start()`
   both synchronized the active account; provider switches, ChatGPT account switches, and sign-in
   completion called `syncActiveAccountState()` immediately followed by `refreshCatalog()`, which
   cancelled the cached task that `syncActiveAccountState()` had just started. No-op observable
   assignments (`catalogError = nil`, `catalog = snapshot`, `isLoadingCatalog = false`, etc.) also
   forced SwiftUI invalidations without a value change.

## Changes

### FailureDiagnostics
- Redaction regexes are compiled once into an immutable `static let redactionRules` table; each
  rule carries a cheap trigger marker so normal messages skip regex work entirely.
- Every original pattern, replacement, and rule order is preserved; trigger guards cover every
  case where a pattern can change text (case-insensitive Bearer, key prefixes/JWT, query/JSON
  markers, URL query/fragment markers, email `@`). Control-character stripping, whitespace collapse,
  secret redaction, and length bounding are unchanged.
- `isFailureMessage` marker array is now static too.

### HomeWindow / HistoryRow
- `body` computes `phase`, `interaction`, and `missing` once per evaluation and passes them down
  to header/hero/footer/action row/setup drawer/`.onChange`.
- `HomeStateBadge` and `HomeAirflowRibbon` are tiny wrapper views that read `bar.mic.level`;
  meter updates now invalidate only those wrappers, not the whole `HomeWindow`.
- `HistoryRow` resolves `status` once per body before reading symbol/color/labels/actions.

### AppModel
- Added a permission-check coalescer (`schedulePermissionCheck`) used by both the distributed
  accessibility notification and `didBecomeActive`. It keeps at most one pending scan and enforces
  a 250 ms minimum interval (in addition to the existing 300 ms accessibility-notification delay).
  Revocation is still observed on live events; no indefinite permission cache was added.
- Cached `canControl`/`microphone` + `microphoneStatus` remain the only values read by UI. The
  initial launch sample counts toward the interval so the first activation does not immediately
  duplicate launch TCC queries.
- Direct `checkPermissions()` calls (Settings appear, post-permission-request) still run
  immediately, canceling a redundant pending notification scan.

### ProviderController
- `syncActiveAccountState(loadCachedCatalog:)` lets callers that immediately refresh the catalog
  skip the duplicate cached-sync task. `start()` no longer repeats `init()`'s account sync.
- `refreshCatalog` resolves the active ChatGPT profile/account once, and both it and
  `syncActiveAccountState`/`apply` guard observable writes so unchanged values do not invalidate UI.
- The no-plan/signed-out ChatGPT early path now still calls `notifySelectionChangeIfNeeded()`,
  preserving live consent expiration when an account is disconnected while selected state clears.
- Keychain cleanup, token invalidation, disconnect callbacks, and selection-change notifications
  (including the visual-consent expiration hook) are preserved. Existing tests requiring selection
  notification call sites still pass.

## Offline verification

```sh
SWIFTC=/home/prakhar-pandey/dev/.tools/swift/usr/bin/swiftc ./scripts/check-v005-ui.sh
# - swiftc -parse on owned SwiftUI/AppKit sources
# - WindwakeStatusTests: 5432 passed, 0 failed
# - WindwakeUITests: 367 passed, 0 failed
# - PASS v005 UI offline checks
```

New tests cover repeated redaction of Bearer tokens, `oc_sk_`/`sk-` keys, JWTs, URL query/fragment
credentials, JSON token fields, emails, control characters, bounds, marker fast paths, and
classification/isFailureMessage regressions. UI contract tests statically guard the single-pass
HomeWindow inputs, isolated mic-level wrappers, coalesced permission checks, and ProviderController
sync deduplication.

## Remaining profiling needs (macOS 26 / Apple silicon)

These cannot be measured on this Linux host and should be confirmed on a real Mac before/after:

1. **Idle CPU + stack attribution.** Build the debug/release app, leave the window visible and idle
   for 60 s with voice/wake listening off, then capture `sample Windwake 10 -file /tmp/windwake-idle.sample`
   (or Instruments Time Profiler). Confirm main-thread samples are no longer dominated by
   `FailureDiagnostics.sanitize`/`NSRegularExpression`, `TaskPhase.from`, or repeated
   `HomeWindow.body` evaluation. Also measure an idle-but-listening window separately because
   `AirflowRibbon`/`AirflowWaveBadge` use `TimelineView` while live.
2. **TCC record rate.** On an isolated test account run
   `log stream --predicate 'subsystem == "com.apple.TCC"' --style compact` while idle, and also
   toggle/revoke Accessibility, Microphone, and Screen Recording to confirm live revocation still
   updates `canControl`/`microphone`/capture status promptly. Confirm idle TCC records drop toward
   event-driven counts rather than a sustained 100+/sec stream.
3. **Unowned call sites still worth profiling/ownership follow-up.**
   - `QuickBar.currentMicPermission` still has an `AVCaptureDevice.authorizationStatus` fallback
     when `microphonePermissionOverride` is missing; `Panel` builds its own local `QuickBar` and
     `VoiceSession.speechStatusSummary` (plus `VoiceBar` rendering) queries microphone
     authorization in a computed property. These are outside this change's owned files.
   - `QuickBar.interaction` calls `QuickBar.phase` internally, so a HomeWindow body still computes
     `TaskPhase.from` twice (explicit `phase` + `bar.interaction`). Consolidating that in
     QuickBar/StatusPresentation would remove one more render-time phase calculation.
   - `ScreenCaptureController.checkPermission()` still performs a screen-capture preflight on each
     `AppModel` permission scan (now coalesced by callers, not inside the controller).
   - `AirflowRibbon`/`AirflowWaveBadge` timeline cadence while live should be profiled on real
     audio input after the meter isolation.
4. **Account/catalog sync.** With saved OpenCode key and ChatGPT profiles, launch, switch
   providers/accounts, and sign in; confirm with Instruments/SwiftUI instrumentation that
   `refreshCatalog` runs once per action, unchanged snapshots do not invalidate views, and no
   duplicate cached/network catalog load appears. Confirm account disconnect still expires visual
   consent and stops in-flight work.
5. **Full macOS validation.** Run `swift build`, `swift run OpenfallChecks`,
   `scripts/check-v005-ui.sh`, `scripts/check-readiness.sh`, `scripts/check-layout.sh`, and manual
   voice/bar/Home smoke checks on macOS 26 with the release-style bundle.
