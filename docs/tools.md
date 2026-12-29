# Direct tool lane

`ToolLane` (`Sources/Openfall/ToolLane.swift`) executes `JobWork.tool(ToolCall)` directly through macOS APIs without reading the screen, clicking, or calling a model. `ChainRun` gives it the jobs of a request; see [chains.md](chains.md).

## Supported calls

- **Reminders** (`.reminder`): EventKit (`requestFullAccessToReminders`) into the user's default list. `dueDateComponents` are always Gregorian (required by `EKReminder.h`) with `.calendar` set; timed reminders carry the user's time zone and an `EKAlarm(absoluteDate:)`, while date-only reminders stay floating (`timeZone = nil`). Proof verifies the title, due date, and the alarm's effective firing date within 1 s. Past due dates are refused before save and re-checked after approval/permission waits. Any error thrown by `save(commit: true)` checks the identifier: found and right → `.done`, otherwise `.unsure` (never `.failed`).
- **Calendar** (`.event`): EventKit (`requestFullAccessToEvents`) into the user's default calendar. All-day events normalize exact midnight end dates on a later day to inclusive `23:59:59` across DST transitions. Full access is required because write-only access cannot read events back to verify title and dates. Any error thrown by `save(commit: true)` checks the identifier and falls back to `.unsure`, never `.failed`.
- **Notes** (`.note`): Three steps: launch Notes hidden (`activates = false`, `hides = true`, `addsToRecentItems = false`) if not running; check/ask `AEDeterminePermissionToAutomateTarget` off the main thread (announced once, 60 s wait limit; timeout or cancel creates nothing later); then run fixed parameterized AppleScript (`make_note` / `read_note`) on one dedicated serial queue so a second note waits instead of failing with "busy". Passes only `body` HTML (`<h1>` title + escaped lines, links kept readable plain text) and verifies exact normalized lines (NFC, NBSP, whitespace runs, trailing blank lines; first line = title). Once dispatched, a timeout returns `.unsure`, keeps the late outcome, and never creates the same note twice in one request. Resources: `.app("com.apple.Notes")`.
- **Open app / web address** (`.openApp`, `.openAddress`): Reuses `Desktop`, `InstalledApps`, `AppNames`, and `DesktopWorld.bringForward`. Checks blocked apps/bundle IDs (including the URL's resolved handler app) and only allows http(s) without credentials (plain `http` limited to private hosts). Reports observed running/frontmost state (never claims a page loaded). `show(_:)` reactivates the opened app or browser without opening it again and does nothing for reminders, events, or notes. Resources: `.screen` (plus `.app(name)` for `.openApp`).

## Shared rules

- **Placeholders**: `{{n}}` substitution and result cleaning live solely in `JobWords.swift`. `ToolLane` expects filled arguments and returns `.failed` if any `{{n}}` remains.
- **Lazy EventKit store**: Reminders and Calendar share one `EventKitHost` actor that allocates `EKEventStore` on first use and drops it after 60 s idle.
- **Approvals & permissions**: Waits cancel immediately (`.stopped`) and time out at 60 s (`.declined`, with a notice since `JobResult.declined` has no payload). After a "no" or timeout for a kind in a request, neither Windwake's prompt nor the system prompt is asked again.

## Packaging & future notarization

`scripts/build-app.sh` writes `NSRemindersFullAccessUsageDescription`, `NSCalendarsFullAccessUsageDescription`, and `NSAppleEventsUsageDescription` to `Info.plist`; `scripts/build-dmg.sh`, `scripts/check-packaging-offline.sh`, and `scripts/check-privacy.sh` verify them.

The app is signed without the hardened runtime today, so no entitlements are needed yet. For future notarization with `--options runtime`, add `com.apple.security.personal-information.reminders`, `com.apple.security.personal-information.calendars`, and `com.apple.security.automation.apple-events`.
